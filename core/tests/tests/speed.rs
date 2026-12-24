//! How fast a Yo goes: from the sender's tap (the app layer's `send_yo`, with the inbox's long wait running as in the
//! app) to the hub's push request, from the hub to the receiver's events (the app's long wait, the notification
//! service), and what the notification service does for one push (requests, time). Prints its numbers; the bounds
//! are loose (a shared CI machine), the numbers are what the tests/README table shows.

use oy_hub::config::{ApnsConfig, Config};
use oyip::net::api::PUSH_APNS;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use yo::{HttpResult, HttpTransport, YoClient, YoError};
use yo_tests::{random_u64, username, AppClient, Disk, Http, TestHub};

/// The app's HTTP: counts the requests and remembers their routes; with `rtt`, each takes that much longer (half
/// on the way there, half back), as a phone's.
struct App {
    http: Arc<Http>,
    routes: Mutex<Vec<String>>,
    rtt: Duration,
}

impl App {
    fn new(hub: &TestHub) -> Arc<Self> {
        App::with_rtt(hub, Duration::ZERO)
    }

    fn with_rtt(hub: &TestHub, rtt: Duration) -> Arc<Self> {
        Arc::new(App { http: Http::new(hub.url()), routes: Mutex::new(Vec::new()), rtt })
    }

    fn take(&self) -> Vec<String> {
        std::mem::take(&mut *self.routes.lock().unwrap())
    }
}

impl HttpTransport for App {
    fn opened(&self, _: String, _: String, _: u16) {}

    fn request(&self, method: String, path: String, headers: Vec<yo::Header>, body: Vec<u8>) -> HttpResult {
        let route: String = path.split('/').take(3).collect::<Vec<_>>().join("/");
        self.routes.lock().unwrap().push(format!("{method} {}", route.split('?').next().unwrap_or("")));
        let headers: Vec<(String, String)> = headers.into_iter().map(|h| (h.name, h.value)).collect();
        std::thread::sleep(self.rtt / 2);
        let answer = yo_core::Transport::request(self.http.as_ref(), &method, &path, &headers, &body);
        std::thread::sleep(self.rtt / 2);
        match answer {
            Ok(r) => HttpResult { status: r.status, body: r.body, error: None, headers: Vec::new() },
            Err(e) => HttpResult { status: 0, body: Vec::new(), error: Some(e), headers: Vec::new() },
        }
    }
}

/// The app's turn on its database, counting the steps that saved.
struct File {
    disk: Arc<Disk>,
    saves: AtomicUsize,
}

impl File {
    fn new() -> Arc<File> {
        Arc::new(File { disk: Disk::new(), saves: AtomicUsize::new(0) })
    }
}

impl yo::StateLock for File {
    fn front(&self) -> bool {
        true
    }

    fn doing(&self, _: String) {}

    fn lock(&self) -> Result<(), YoError> {
        Ok(())
    }

    fn held(&self) -> bool {
        true
    }

    fn unlock(&self, saved: bool) {
        self.saves.fetch_add(saved as usize, Ordering::Relaxed);
    }
}

fn hub() -> TestHub {
    let mut config = Config::for_tests();
    config.yo_mut().apns = Some(ApnsConfig {
        key_pem: include_str!("../fixtures/test-apns.p8").into(),
        key_id: "KEYID12345".into(),
        team_id: "TEAMID1234".into(),
        topic: "co.justyo.app".into(),
    });
    TestHub::start_with(config, "127.0.0.1:0")
}

fn client(app: Arc<App>, file: Arc<File>, name: &str, token: &str) -> Arc<YoClient> {
    let platform = if token.is_empty() { 0 } else { PUSH_APNS };
    let db = file.disk.db();
    YoClient::register_username_db(
        app,
        db,
        vec![7; 32],
        Some(file),
        name.into(),
        None,
        None,
        None,
        None,
        platform,
        token.into(),
        None,
    )
    .unwrap()
}

/// A client on a shared state database (no other process: no turn), as the iPhone's app keeps it.
fn db_client(app: Arc<App>, disk: &Disk, name: &str, token: &str) -> Arc<YoClient> {
    let platform = if token.is_empty() { 0 } else { PUSH_APNS };
    YoClient::register_username_db(
        app,
        disk.db(),
        vec![7; 32],
        None,
        name.into(),
        None,
        None,
        None,
        None,
        platform,
        token.into(),
        None,
    )
    .unwrap()
}

fn ms(d: Duration) -> f64 {
    d.as_secs_f64() * 1000.0
}

fn percentiles(mut values: Vec<f64>) -> String {
    values.sort_by(f64::total_cmp);
    let at = |p: f64| values[((values.len() - 1) as f64 * p).round() as usize];
    format!("p50 {:.1} ms, p90 {:.1} ms, max {:.1} ms", at(0.5), at(0.9), at(1.0))
}

/// The time from `send_yo` to the push request at the hub, one Yo at a time and ten a second, while the sender's app
/// waits at its inbox as the list does.
#[test]
fn a_yo_is_pushed_within_milliseconds_of_its_send() {
    let hub = hub();
    let n = random_u64() % 1_000_000_000;
    let (name_a, name_b) = (username(n), username(n + 1));
    let file_a = File::new();
    let a = client(App::new(&hub), file_a.clone(), &name_a, "");
    let b = client(App::new(&hub), File::new(), &name_b, "a1b2c3");
    a.send_yo(name_b.clone()).unwrap();
    b.sync(0).unwrap();
    // The list's long wait, as in the app (Inbox.listen): sends need not receive first meanwhile.
    let waiting = a.clone();
    let stop = Arc::new(std::sync::atomic::AtomicBool::new(false));
    let stopped = stop.clone();
    let listener = std::thread::spawn(move || {
        while !stopped.load(Ordering::Relaxed) {
            let _ = waiting.sync(1);
        }
    });
    std::thread::sleep(Duration::from_millis(200));
    let pushed = || hub.push.sent.lock().unwrap().len();
    let mut send = Vec::new();
    let mut push = Vec::new();
    let saves = file_a.saves.load(Ordering::Relaxed);
    for i in 0..60 {
        let before = pushed();
        let start = Instant::now();
        a.send_yo(b.user_id()).unwrap();
        send.push(ms(start.elapsed()));
        while pushed() == before {
            assert!(start.elapsed() < Duration::from_secs(5), "pushed");
            std::thread::sleep(Duration::from_micros(200));
        }
        push.push(ms(start.elapsed()));
        // The first 30 alone, the rest at ten a second.
        std::thread::sleep(Duration::from_millis(if i < 30 { 300 } else { 100 }).saturating_sub(start.elapsed()));
    }
    stop.store(true, Ordering::Relaxed);
    listener.join().unwrap();
    let saves = file_a.saves.load(Ordering::Relaxed) - saves;
    println!("send_yo: {}, {:.1} saves of the state each", percentiles(send.clone()), saves as f64 / 60.0);
    println!("send_yo to push request: {}", percentiles(push.clone()));
    push.sort_by(f64::total_cmp);
    assert!(push[push.len() * 9 / 10] < 250.0, "{push:?}");
}

/// The notification service's work for one push (NotificationService.newest): the state opened as a guest, the
/// inbox read without waiting, the names. Its requests, and how long it took on this machine.
#[test]
fn the_notification_service_reads_a_push_in_few_requests() {
    let hub = hub();
    let n = random_u64() % 1_000_000_000;
    let names: Vec<String> = (0..21).map(|i| username(n + i)).collect();
    let disk = Disk::new();
    let app = App::new(&hub);
    let b = db_client(app.clone(), &disk, &names[0], "a1b2c3");
    // Twenty friends with chats in use, as a phone has after a while.
    let friends: Vec<_> = names[1..].iter().map(|name| client(App::new(&hub), File::new(), name, "")).collect();
    for friend in &friends {
        friend.send_yo(names[0].clone()).unwrap();
    }
    b.sync(0).unwrap();
    for friend in &friends {
        b.send_yo(friend.user_id()).unwrap();
        friend.sync(0).unwrap();
    }
    b.sync(0).unwrap();
    b.acknowledge_events();
    let size: usize = disk.snapshot().iter().map(|(_, bytes)| bytes.len()).sum();
    println!("state: {} KiB", size / 1024);
    let start = Instant::now();
    let word = disk.word();
    for _ in 0..20 {
        let _ = YoClient::open_db(App::new(&hub), disk.db(), vec![7; 32], false, None).unwrap();
    }
    println!("open the state: {:.1} ms", ms(start.elapsed()) / 20.0);
    assert_eq!(disk.word(), word, "opening writes nothing");
    let mut took = Vec::new();
    let mut requests = Vec::new();
    for friend in friends.iter().take(10) {
        friend.send_yo(b.user_id()).unwrap();
        let guest_app = App::new(&hub);
        let start = Instant::now();
        let guest = YoClient::open_db(guest_app.clone(), disk.db(), vec![7; 32], true, None).unwrap();
        let events = guest.sync(0).unwrap();
        let _ = guest.contacts();
        took.push(ms(start.elapsed()));
        assert_eq!(events.len(), 1);
        requests = guest_app.take();
        // The app takes it in as ever.
        drop(guest);
        let again = YoClient::open_db(App::new(&hub), disk.db(), vec![7; 32], false, None).unwrap();
        again.sync(0).unwrap();
        again.acknowledge_events();
    }
    println!("notification service: {}, requests {requests:?}", percentiles(took));
    let _ = app.take();
    assert!(requests.len() <= 3, "{requests:?}");
}

/// The time from the hub storing a Yo (the sender's delivery answered, on the same machine) to the receiver's events:
/// in the app (its long wait, as `Inbox.listen`, each batch acknowledged as stored) and in the notification service
/// (the state opened as a guest, the inbox read once), without and with 40 ms of round trip for the receiver.
#[test]
fn a_yo_reaches_the_receiver_within_one_way_of_the_hub() {
    let hub = hub();
    for rtt in [0, 40] {
        let rtt = Duration::from_millis(rtt);
        let n = random_u64() % 1_000_000_000;
        let (name_a, name_b) = (username(n), username(n + 1));
        let a = client(App::new(&hub), File::new(), &name_a, "");
        let disk = Disk::new();
        let b = db_client(App::with_rtt(&hub, rtt), &disk, &name_b, "a1b2c3");
        a.send_yo(name_b.clone()).unwrap();
        b.acknowledge(b.sync(0).unwrap());
        // The app: its long wait, each batch taken in and acknowledged, then the next wait.
        let (arrived, arrivals) = std::sync::mpsc::channel();
        let stop = Arc::new(std::sync::atomic::AtomicBool::new(false));
        let (stopped, waiting) = (stop.clone(), b.clone());
        let listener = std::thread::spawn(move || {
            while !stopped.load(Ordering::Relaxed) {
                let Ok(events) = waiting.sync(1) else { continue };
                for _ in &events {
                    let _ = arrived.send(Instant::now());
                }
                waiting.acknowledge(events);
            }
        });
        std::thread::sleep(Duration::from_millis(300));
        let mut app = Vec::new();
        for _ in 0..20 {
            a.send_yo(b.user_id()).unwrap();
            let stored = Instant::now();
            let at = arrivals.recv_timeout(Duration::from_secs(5)).expect("arrived");
            app.push(ms(at.saturating_duration_since(stored)));
            std::thread::sleep(Duration::from_millis(300));
        }
        stop.store(true, Ordering::Relaxed);
        listener.join().unwrap();
        println!("rtt {} ms, stored to the app's events: {}", rtt.as_millis(), percentiles(app.clone()));
        // The notification service: a guest of the state the app saved.
        let mut guest = Vec::new();
        let mut after = Vec::new();
        for _ in 0..10 {
            a.send_yo(b.user_id()).unwrap();
            let stored = Instant::now();
            let nse = YoClient::open_db(App::with_rtt(&hub, rtt), disk.db(), vec![7; 32], true, None).unwrap();
            let events = nse.sync(0).unwrap();
            guest.push(ms(stored.elapsed()));
            assert_eq!(events.len(), 1);
            nse.after_sync().unwrap();
            after.push(ms(stored.elapsed()));
            drop(nse);
            // The app takes it in as ever.
            let again = YoClient::open_db(App::new(&hub), disk.db(), vec![7; 32], false, None).unwrap();
            again.acknowledge_events();
            again.sync(0).unwrap();
            again.acknowledge_events();
            again.after_sync().unwrap();
        }
        println!("rtt {} ms, stored to the guest's events (opened, read): {}", rtt.as_millis(), percentiles(guest));
        println!("rtt {} ms, and acknowledged (after_sync): {}", rtt.as_millis(), percentiles(after));
        app.sort_by(f64::total_cmp);
        assert!(app[app.len() * 9 / 10] < 250.0 + ms(rtt) * 2.0, "{app:?}");
    }
}
