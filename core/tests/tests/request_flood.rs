//! The listener of an app that just registered, signed in or was linked, once something came: it tells the hub, and asks
//! once a long poll, never in a run.

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use yo::{HttpResult, HttpTransport, YoClient};
use yo_tests::{random_u64, username, Disk, Http, TestHub};

/// The requests asked, and, once set, the answer every long poll gets at once: a hub or a client at fault.
struct App(Arc<Http>, Mutex<Vec<String>>, Mutex<Option<Vec<u8>>>);

impl HttpTransport for App {
    fn opened(&self, _: String, _: String, _: u16) {}

    fn request(&self, method: String, path: String, headers: Vec<yo::Header>, body: Vec<u8>) -> HttpResult {
        if let Some(body) = self.2.lock().unwrap().clone().filter(|_| path.starts_with("/v1/inbox?wait=1")) {
            self.1.lock().unwrap().push(format!("{method} {path} at once"));
            return HttpResult { status: 200, body, error: None, headers: Vec::new() };
        }
        let headers: Vec<(String, String)> = headers.into_iter().map(|h| (h.name, h.value)).collect();
        let result = yo_core::Transport::request(self.0.as_ref(), &method, &path, &headers, &body);
        let (status, body, error) = match result {
            Ok(r) => (r.status, r.body, None),
            Err(e) => (0, Vec::new(), Some(e)),
        };
        self.1.lock().unwrap().push(format!("{method} {path} {status}"));
        HttpResult { status, body, error, headers: Vec::new() }
    }
}

fn phone(hub: &TestHub, name: &str) -> (Arc<YoClient>, Arc<App>, Arc<Disk>) {
    let app = Arc::new(App(Http::new(hub.url()), Mutex::default(), Mutex::default()));
    let file = Disk::new();
    let client = YoClient::register_username_db(
        app.clone(),
        file.db(),
        vec![7; 32],
        None, // as Android, the only process on its database
        name.into(),
        None,
        None,
        None,
        None,
        0,
        String::new(),
        None,
    )
    .unwrap();
    (client, app, file)
}

/// Android's listener (`Repository.listen`) for `time`, with a poll of a second.
fn listen(client: &YoClient, time: Duration) -> usize {
    let began = Instant::now();
    let mut rounds = 0;
    while began.elapsed() < time {
        let events = client.sync_unsaved(1).unwrap();
        client.save_received().unwrap();
        client.acknowledge(events);
        rounds += 1;
    }
    rounds
}

type Listen = fn(&YoClient, Duration) -> usize;

/// The standalone watches' (`Session.swift`, Wear's `startSyncIfReady`): `sync`, saved before it hands out.
fn watch_listen(client: &YoClient, time: Duration) -> usize {
    let began = Instant::now();
    let mut rounds = 0;
    while began.elapsed() < time {
        client.acknowledge(client.sync(1).unwrap());
        rounds += 1;
    }
    rounds
}

/// `a`'s Yo to `b`, `b` listening on: told to the hub once, and asked no more than once a poll.
fn comes_once(a: &YoClient, to: &str, b: &YoClient, app: &App, listen: Listen, what: &str) {
    listen(b, Duration::from_secs(2));
    app.1.lock().unwrap().clear();
    a.send(yo::send_target(to.into()), yo::MessageKind::Yo).unwrap();
    let rounds = listen(b, Duration::from_secs(5));
    let asked = app.1.lock().unwrap().clone();
    let acks = asked.iter().filter(|r| r.starts_with("POST /v1/inbox/ack")).count();
    assert!(rounds <= 9 && acks >= 1, "{what}: {rounds} rounds, {acks} acks: {:#?}", &asked[..asked.len().min(20)]);
}

#[test]
fn a_new_account_asks_once_after_a_strangers_yo() {
    let hub = TestHub::start();
    let n = random_u64() % 1_000_000_000;
    let (a, _, _a) = phone(&hub, &username(n));
    let (b, app, _b) = phone(&hub, &username(n + 1));
    comes_once(&a, &username(n + 1), &b, &app, listen, "a request");
}

#[test]
fn a_new_account_asks_once_after_a_friends_yo() {
    let hub = TestHub::start();
    let n = random_u64() % 1_000_000_000;
    let (a, _, _a) = phone(&hub, &username(n));
    let (b, app, _b) = phone(&hub, &username(n + 1));
    // Friends before anything came: B asks, A accepts.
    b.send(yo::send_target(username(n)), yo::MessageKind::Yo).unwrap();
    a.acknowledge(a.sync(0).unwrap());
    a.accept(b.user_id()).unwrap();
    comes_once(&a, &username(n + 1), &b, &app, listen, "a friend's Yo");
}

/// A hub with the vault, a stranger, and an account in its vault.
fn vault_hub() -> TestHub {
    let mut config = oy_hub::config::Config::for_tests();
    config.yo_mut().add_devices = true;
    config.yo_mut().vault = true;
    config.yo_mut().vault_enforce = true;
    yo::set_vault_scope("127.0.0.1".into(), "yo".into()).unwrap();
    TestHub::start_with(config, "127.0.0.1:0")
}

/// Linked into the account's vault (spec 2.5).
#[test]
fn a_linked_device_asks_once_after_a_yo() {
    let hub = vault_hub();
    let n = random_u64() % 1_000_000_000;
    let (a, _, _a) = phone(&hub, &username(n));
    let (old, old_app, _old) = phone(&hub, &username(n + 1));
    assert!(matches!(old.migrate_to_vault(None).unwrap(), yo::YoMigrated::Made { .. }));
    let request = yo::link_start(old_app.clone()).unwrap();
    old.link_approve(yo::link_offer(request.text.clone()).unwrap()).unwrap();
    let bundle = yo::link_wait(old_app, request, 5).unwrap().expect("the bundle");
    let (app, file) = (Arc::new(App(Http::new(hub.url()), Mutex::default(), Mutex::default())), Disk::new());
    let linked =
        YoClient::register_linked_db(app.clone(), file.db(), vec![7; 32], None, bundle, 0, String::new()).unwrap();
    comes_once(&a, &username(n + 1), &linked, &app, listen, "linked");
}

/// A new phone through the vault's recovery key (spec 2.6).
#[test]
fn a_restored_device_asks_once_after_a_yo() {
    let hub = vault_hub();
    let n = random_u64() % 1_000_000_000;
    let (a, _, _a) = phone(&hub, &username(n));
    let (old, _, _old) = phone(&hub, &username(n + 1));
    assert!(matches!(old.migrate_to_vault(None).unwrap(), yo::YoMigrated::Made { .. }));
    let door = yo::YoDoorSecret::RecoveryKey { key: old.new_vault_recovery_key().unwrap() };
    let (app, file) = (Arc::new(App(Http::new(hub.url()), Mutex::default(), Mutex::default())), Disk::new());
    let restored =
        YoClient::register_through_door_db(app.clone(), file.db(), vec![7; 32], None, door, 0, String::new()).unwrap();
    comes_once(&a, &username(n + 1), &restored, &app, listen, "restored");
}

/// A standalone watch, the ways it registers: with the account's secret, linked into its vault, through the keychain's
/// door.
#[test]
fn a_standalone_watch_asks_once_after_a_yo() {
    let new = |hub: &TestHub| (Arc::new(App(Http::new(hub.url()), Mutex::default(), Mutex::default())), Disk::new());
    let n = random_u64() % 1_000_000_000;
    let mut config = oy_hub::config::Config::for_tests();
    config.yo_mut().add_devices = true;
    let hub = TestHub::start_with(config, "127.0.0.1:0");
    let (a, _, _a) = phone(&hub, &username(n));
    let (old, _, _old) = phone(&hub, &username(n + 1));
    let (app, file) = new(&hub);
    let watch = YoClient::register_username_db(
        app.clone(),
        file.db(),
        vec![7; 32],
        None,
        username(n + 1),
        Some(old.account_secret()),
        None,
        None,
        None,
        0,
        String::new(),
        None,
    )
    .unwrap();
    assert_eq!(watch.user_id(), old.user_id());
    comes_once(&a, &username(n + 1), &watch, &app, watch_listen, "a watch by the account's secret");

    let hub = vault_hub();
    let (a, _, _a) = phone(&hub, &username(n));
    let (old, old_app, _old) = phone(&hub, &username(n + 1));
    let yo::YoMigrated::Made { keychain } = old.migrate_to_vault(None).unwrap() else { panic!("no vault") };
    let (app, file) = new(&hub);
    let door = yo::YoDoorSecret::Keychain { secret: keychain };
    let watch =
        YoClient::register_through_door_db(app.clone(), file.db(), vec![7; 32], None, door, 0, String::new()).unwrap();
    comes_once(&a, &username(n + 1), &watch, &app, watch_listen, "a watch through the keychain's door");
    old.vault_sync().unwrap();
    let request = yo::link_start(old_app.clone()).unwrap();
    old.link_approve(yo::link_offer(request.text.clone()).unwrap()).unwrap();
    let bundle = yo::link_wait(old_app, request, 5).unwrap().expect("the bundle");
    let (app, file) = new(&hub);
    let watch =
        YoClient::register_linked_db(app.clone(), file.db(), vec![7; 32], None, bundle, 0, String::new()).unwrap();
    comes_once(&a, &username(n + 1), &watch, &app, watch_listen, "a linked watch");
}

/// Every long poll answered at once with nothing: the listener slows down, and a push, the app opened and a Yo sent
/// each let it ask at once all the same.
#[test]
fn a_faulty_hub_is_not_flooded_and_nothing_a_person_waits_for_is_held_up() {
    let hub = TestHub::start();
    let n = random_u64() % 1_000_000_000;
    let (_a, _, _file) = phone(&hub, &username(n));
    let (b, app, _b) = phone(&hub, &username(n + 1));
    listen(&b, Duration::from_secs(2));
    let empty = oyip::net::api::Inbox { prekeys_left: 100, items: Vec::new() };
    *app.2.lock().unwrap() = Some(oyip::encode(&empty));
    app.1.lock().unwrap().clear();
    let polls = || app.1.lock().unwrap().iter().filter(|r| r.ends_with("at once")).count();
    let stop = AtomicBool::new(false);
    std::thread::scope(|scope| {
        let listener = scope.spawn(|| {
            while !stop.load(Ordering::SeqCst) {
                listen(&b, Duration::from_millis(1));
            }
        });
        std::thread::sleep(Duration::from_secs(4));
        let braked = polls();
        let to = || yo::send_target(username(n));
        let steps: [(&str, &dyn Fn()); 3] = [
            ("a push", &|| b.hurry()),
            ("opened", &|| drop(b.maintenance().unwrap())),
            ("a Yo sent", &|| drop(b.send(to(), yo::MessageKind::Yo).unwrap())),
        ];
        let mut passed = Vec::new();
        for (what, step) in steps {
            let (before, began) = (polls(), Instant::now());
            for _ in 0..8 {
                step();
                std::thread::sleep(Duration::from_millis(50));
            }
            passed.push((what, polls() - before, began.elapsed().as_secs() as usize));
        }
        // Then the next one is no further off than before: those let past did not add up.
        stop.store(true, Ordering::SeqCst);
        let began = Instant::now();
        listener.join().unwrap();
        let left = began.elapsed();
        assert!(left < Duration::from_secs(3), "held up for {left:?}");
        assert!((20..=26).contains(&braked), "{braked} long polls in 4 s");
        // On its own it would have asked once a second.
        for (what, asked, seconds) in passed {
            assert!(asked >= 6 + seconds, "{what}: {asked} long polls for 8 in {seconds} s");
        }
    });
}
