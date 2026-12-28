//! The layer the apps call (UniFFI): the same flow through `YoClient`, with HTTP and the store as callbacks.

use std::sync::atomic::{AtomicBool, AtomicI64, Ordering};
use std::sync::{Arc, Mutex};
use yo::{HttpResult, HttpTransport, MessageKind, YoClient, YoEvent};
use yo_core::SendYo;
use yo_tests::{
    name_number, random_u64, register_on, reopen, username, AppClient, Disk, Http, Inside, Process, TestHub,
};

struct App(Arc<Http>);

impl HttpTransport for App {
    fn opened(&self, _: String, _: String, _: u16) {}

    fn request(&self, method: String, path: String, headers: Vec<yo::Header>, body: Vec<u8>) -> HttpResult {
        let headers: Vec<(String, String)> = headers.into_iter().map(|h| (h.name, h.value)).collect();
        match yo_core::Transport::request_headers(self.0.as_ref(), &method, &path, &headers, &body) {
            Ok((r, said)) => {
                let headers = said.into_iter().map(|(name, value)| yo::Header { name, value }).collect();
                HttpResult { status: r.status, body: r.body, error: None, headers }
            }
            Err(e) => HttpResult { status: 0, body: Vec::new(), error: Some(e), headers: Vec::new() },
        }
    }
}

fn client(hub: &TestHub, username: &str, name: &str, file: Arc<Disk>) -> Arc<YoClient> {
    let app = Arc::new(App(Http::new(hub.url())));
    register_on(app, file, vec![7; 32], username.into(), None, None, Some(name.into()), 0, String::new()).unwrap()
}

#[test]
fn the_app_layer_registers_by_username_and_restores_from_the_backup() {
    let hub = TestHub::start();
    let app = || Arc::new(App(Http::new(hub.url())));
    let name = format!("JOSÉ{}", name_number());
    let register = |secret: Option<Vec<u8>>| {
        register_on(app(), Disk::new(), vec![7; 32], name.clone(), secret, None, None, 0, "".into())
    };
    assert!(yo::username_free(app(), name.clone()).unwrap());
    let old = register(None).unwrap();
    assert!(!yo::username_free(app(), name.clone()).unwrap(), "taken now");
    assert!(!yo::username_free(app(), name.to_lowercase()).unwrap(), "taken in any spelling");
    assert!(matches!(yo::username_free(app(), "x".into()), Err(yo::YoError::Refused { status: 400 })));
    assert_eq!(old.username(), Some(name.clone()));
    let secret = old.account_secret();
    assert_eq!(secret.len(), 32);
    // What the app makes: its JSON under K, K wrapped by the words and the passkey, their auth keys.
    let (prf, words) = (vec![2; 32], yo_tests::backup::recovery_key([3; 16]));
    let passkey = yo::YoDoor::Passkey { prf: prf.clone() };
    let by_words = || yo::YoDoor::RecoveryKey { key: words.clone() };
    old.put_backup(b"{\"account\":1}".to_vec(), words.clone(), yo::YoPasskeyDoor::New { prf: prf.clone() }).unwrap();
    // A new phone: the record by the words alone, or by the passkey's user handle and PRF output; either opens it.
    let user = hex(&old.user_id());
    let found = yo::open_backup(app(), None, by_words()).unwrap().unwrap();
    let k = found.k.clone();
    assert_eq!((k.len(), found.sealed.clone()), (32, b"{\"account\":1}".to_vec()), "K is the core's");
    assert!(found.record.sealed.len() == 1024 && found.record.auth_passkey.len() == 32, "padded, both keys");
    let by_passkey = yo::open_backup(app(), Some(user.clone()), passkey).unwrap().unwrap();
    assert_eq!((by_passkey.k, by_passkey.sealed), (k.clone(), found.sealed.clone()));
    // Another passkey or other words fetch nothing: the hub answers as if there were no record.
    let other = yo::YoDoor::Passkey { prf: vec![9; 32] };
    assert!(yo::open_backup(app(), Some(user.clone()), other).unwrap().is_none());
    let other = yo::YoDoor::RecoveryKey { key: yo_tests::backup::recovery_key([4; 16]) };
    assert!(yo::open_backup(app(), None, other).unwrap().is_none());
    assert!(yo::open_backup(app(), None, yo::YoDoor::Passkey { prf: prf.clone() }).is_err(), "a passkey needs the id");
    // The name registered again with the account key it holds.
    assert!(matches!(register(None), Err(yo::YoError::Refused { status: 409 })));
    let new = register(Some(secret)).unwrap();
    assert_eq!(new.user_id(), old.user_id());
    assert!(matches!(old.sync(0), Err(yo::YoError::Replaced)));
    // The same words, the passkey kept: the same K (a content change), the passkey still opens it.
    let keep = yo::YoPasskeyDoor::Keep { record: found.record.clone() };
    new.put_backup(b"{\"same\":1}".to_vec(), words.clone(), keep).unwrap();
    let same = yo::open_backup(app(), None, by_words()).unwrap().unwrap();
    assert_eq!((same.k.clone(), same.sealed.clone()), (k.clone(), b"{\"same\":1}".to_vec()));
    // New words cannot keep the passkey's door (B1): the passkey is asked again, and K is new.
    let renewed = yo_tests::backup::recovery_key([5; 16]);
    let keep = yo::YoPasskeyDoor::Keep { record: same.record };
    assert!(matches!(new.put_backup(b"{}".to_vec(), renewed.clone(), keep), Err(yo::YoError::State)));
    new.put_backup(b"{}".to_vec(), renewed.clone(), yo::YoPasskeyDoor::New { prf: prf.clone() }).unwrap();
    assert!(yo::open_backup(app(), None, by_words()).unwrap().is_none());
    let found = yo::open_backup(app(), None, yo::YoDoor::RecoveryKey { key: renewed.clone() }).unwrap().unwrap();
    let passkey = yo::YoDoor::Passkey { prf: prf.clone() };
    assert_eq!(yo::open_backup(app(), Some(user.clone()), passkey).unwrap().unwrap().sealed, b"{}");
    assert_ne!(found.k, k, "a new K with the new words");
    // The passkey removed: a new K again, the words alone open it.
    new.put_backup(b"{}".to_vec(), renewed.clone(), yo::YoPasskeyDoor::None).unwrap();
    let alone = yo::open_backup(app(), None, yo::YoDoor::RecoveryKey { key: renewed }).unwrap().unwrap();
    assert!(alone.record.by_passkey.is_empty() && alone.k != found.k);
    assert!(yo::open_backup(app(), Some(user.clone()), yo::YoDoor::Passkey { prf }).unwrap().is_none());
}

/// A first backup replaces none. A hub that does not know the request (`405`) refuses it: nothing is written, and nothing
/// sent in its place. One that does stores it once; another one after it is refused, and the first still opens.
#[test]
fn a_first_backup_replaces_none_and_a_hub_that_does_not_know_it_changes_nothing() {
    let hub = TestHub::start();
    let app = || Arc::new(App(Http::new(hub.url())));
    let http = Http::new(hub.url());
    let name = username(name_number());
    let line = Arc::new(App(http.clone()));
    let client = register_on(line, Disk::new(), vec![7; 32], name, None, None, None, 0, String::new()).unwrap();
    let (one, two) = (yo_tests::backup::recovery_key([3; 16]), yo_tests::backup::recovery_key([4; 16]));
    let opens = |key: &str| {
        let door = yo::YoDoor::RecoveryKey { key: key.to_owned() };
        yo::open_backup(app(), None, door).unwrap().map(|o| o.sealed)
    };
    let first =
        |content: &[u8], key: &str| client.put_first_backup(content.to_vec(), key.to_owned(), yo::YoPasskeyDoor::None);
    http.fault(oyip::net::api::BACKUP, yo_tests::Fault::Answer(405));
    assert!(matches!(first(b"one", &one), Err(yo::YoError::Refused { status: 405 })));
    assert_eq!((client.has_backup().unwrap(), opens(&one)), (Some(false), None), "nothing written");
    first(b"one", &one).unwrap();
    first(b"one", &one).expect("sent again, its answer lost: done");
    assert_eq!((client.has_backup().unwrap(), opens(&one)), (Some(true), Some(b"one".to_vec())));
    assert!(matches!(first(b"two", &two), Err(yo::YoError::Refused { status: 409 })));
    assert_eq!((opens(&one), opens(&two)), (Some(b"one".to_vec()), None), "the first one stays");
}

/// The app's transport to a hub that says this of the account's backup on every answer (none: a hub of before).
struct Saying(App, Mutex<Option<&'static str>>);

impl HttpTransport for Saying {
    fn opened(&self, _: String, _: String, _: u16) {}

    fn request(&self, method: String, path: String, headers: Vec<yo::Header>, body: Vec<u8>) -> HttpResult {
        let mut answer = self.0.request(method, path, headers, body);
        let said = self.1.lock().unwrap().map(|value| yo::Header { name: "yo-backup".into(), value: value.into() });
        answer.headers.retain(|h| !h.name.eq_ignore_ascii_case("yo-backup"));
        answer.headers.extend(said);
        answer
    }
}

#[test]
fn a_backup_is_there_or_not_as_the_hub_says() {
    let hub = TestHub::start();
    let app = Arc::new(Saying(App(Http::new(hub.url())), Mutex::new(None)));
    let name = username(name_number());
    let client = register_on(app.clone(), Disk::new(), vec![7; 32], name, None, None, None, 0, String::new()).unwrap();
    for (says, has) in [(None, None), (Some("1"), Some(true)), (Some("0"), Some(false)), (Some("maybe"), None)] {
        *app.1.lock().unwrap() = says;
        assert_eq!(client.has_backup().unwrap(), has, "{says:?}");
    }
}

fn hex(text: &str) -> Vec<u8> {
    (0..text.len() / 2).map(|i| u8::from_str_radix(&text[2 * i..2 * i + 2], 16).unwrap()).collect()
}

/// The app's transport, holding the long poll (`wait` > 0) until the test lets it go.
struct Held {
    app: App,
    waiting: Mutex<std::sync::mpsc::Sender<()>>,
    release: Mutex<std::sync::mpsc::Receiver<()>>,
}

impl HttpTransport for Held {
    fn opened(&self, _: String, _: String, _: u16) {}

    fn request(&self, method: String, path: String, headers: Vec<yo::Header>, body: Vec<u8>) -> HttpResult {
        // A long poll: a wait above 0 (a short fetch may carry more after its `wait=0`, as `&split=1`).
        if path.split_once("wait=").is_some_and(|(_, wait)| !wait.starts_with('0')) {
            self.waiting.lock().unwrap().send(()).unwrap();
            self.release.lock().unwrap().recv().unwrap();
        }
        self.app.request(method, path, headers, body)
    }
}

#[test]
fn the_app_layer_runs_other_calls_while_sync_waits() {
    use std::sync::mpsc::channel;
    use std::time::Duration;
    let hub = TestHub::start();
    let n = name_number();
    let (pa, pb) = (username(n), username(n + 1));
    let (waiting, waited) = channel();
    let (release, released) = channel();
    let held =
        Arc::new(Held { app: App(Http::new(hub.url())), waiting: Mutex::new(waiting), release: Mutex::new(released) });
    let a = register_on(held, Disk::new(), vec![7; 32], pa.clone(), None, None, Some("ALICE".into()), 0, String::new())
        .unwrap();
    let b = client(&hub, &pb, "BOB", Disk::new());
    let syncing = {
        let a = a.clone();
        std::thread::spawn(move || a.sync(25))
    };
    waited.recv_timeout(Duration::from_secs(30)).expect("the long poll starts");
    // While A's sync waits: A sends, stores its backup, reads its contacts; B writes to A.
    let (done, finished) = channel();
    {
        let (a, pb) = (a.clone(), pb.clone());
        std::thread::spawn(move || {
            a.send_yo(pb).unwrap();
            a.put_backup(b"{}".to_vec(), yo_tests::backup::recovery_key([2; 16]), yo::YoPasskeyDoor::None).unwrap();
            done.send(a.contacts().len()).unwrap();
        });
    }
    assert_eq!(finished.recv_timeout(Duration::from_secs(30)).expect("calls do not wait for the sync"), 1);
    assert!(b.sync(0).unwrap().iter().any(|e| matches!(e, YoEvent::Message { kind: MessageKind::Yo, .. })));
    b.send_yo(pa).unwrap();
    // The answer, signed before the send, is processed against the state after it.
    release.send(()).unwrap();
    let events = syncing.join().unwrap().unwrap();
    assert!(events.iter().any(|e| matches!(e, YoEvent::Message { kind: MessageKind::Yo, .. })));
    assert_eq!(a.contacts().len(), 1);
    a.send_yo(b.user_id()).unwrap();
    assert!(b.sync(0).unwrap().iter().any(|e| matches!(e, YoEvent::Message { kind: MessageKind::Yo, .. })));
}

/// The app's transport, holding blob uploads until the test lets them go.
struct HeldUpload {
    app: App,
    waiting: Mutex<std::sync::mpsc::Sender<()>>,
    release: Mutex<std::sync::mpsc::Receiver<()>>,
}

impl HttpTransport for HeldUpload {
    fn opened(&self, _: String, _: String, _: u16) {}

    fn request(&self, method: String, path: String, headers: Vec<yo::Header>, body: Vec<u8>) -> HttpResult {
        if method == "PUT" && path.starts_with("/v1/blobs/") {
            self.waiting.lock().unwrap().send(()).unwrap();
            self.release.lock().unwrap().recv().unwrap();
        }
        self.app.request(method, path, headers, body)
    }
}

#[test]
fn the_app_layer_sends_a_photo_to_a_new_friend_and_yos_go_while_it_uploads() {
    use std::sync::mpsc::channel;
    use std::time::Duration;
    let hub = TestHub::start();
    let n = name_number();
    let (pa, pb, pc) = (username(n), username(n + 1), username(n + 2));
    let (waiting, waited) = channel();
    let (release, released) = channel();
    let held = Arc::new(HeldUpload {
        app: App(Http::new(hub.url())),
        waiting: Mutex::new(waiting),
        release: Mutex::new(released),
    });
    let a = register_on(held, Disk::new(), vec![7; 32], pa.clone(), None, None, Some("ALICE".into()), 0, String::new())
        .unwrap();
    let b = client(&hub, &pb, "BOB", Disk::new());
    let c = client(&hub, &pc, "CAROL", Disk::new());
    // A photo to B, who has no chat with A yet: the upload opens it, and is held on its way.
    let photo = b"JPEG".repeat(10_000);
    let sealed = yo::seal_media(photo.clone(), 1600, 1200).unwrap();
    let uploading = {
        let (a, media, to) = (a.clone(), sealed.media.clone(), yo::send_target(pb.clone()));
        std::thread::spawn(move || a.upload_media_to(to, media, sealed.ciphertext))
    };
    waited.recv_timeout(Duration::from_secs(30)).expect("the upload starts");
    // Meanwhile Yos go: the upload does not hold the client.
    let (done, finished) = channel();
    {
        let (a, pc) = (a.clone(), pc.clone());
        std::thread::spawn(move || done.send(a.send_yo(pc).is_ok()).unwrap());
    }
    assert!(finished.recv_timeout(Duration::from_secs(30)).expect("a Yo does not wait for the upload"));
    assert!(c.sync(0).unwrap().iter().any(|e| matches!(e, YoEvent::Message { kind: MessageKind::Yo, .. })));
    release.send(()).unwrap();
    uploading.join().unwrap().unwrap();
    a.send_photo(pb.clone(), sealed.media).unwrap();
    // B: a new chat and a Yo with a photo, opened once.
    let events = b.sync(0).unwrap();
    let media = events
        .iter()
        .find_map(|e| match e {
            YoEvent::Message { kind: MessageKind::Photo { media }, .. } => Some(media.clone()),
            _ => None,
        })
        .expect("a photo");
    assert_eq!((media.width, media.height), (1600, 1200));
    assert_eq!(b.fetch_media(media.clone()).unwrap(), Some(photo));
    b.ack_media(media.id.clone()).unwrap();
    assert_eq!(b.fetch_media(media).unwrap(), None, "fetched by its one device: gone");
    assert!(yo::retry_later(&yo::YoError::Refused { status: 507 }));
    assert!(!yo::retry_later(&yo::YoError::NotOnYo));
    // One rule for every path (spec 4.1): the core's, a too old app (426) and a full disk included.
    for status in [426, 429, 500, 503, 507] {
        assert!(yo::retry_later(&yo::YoError::Refused { status }), "{status}");
        assert!(yo_core::retryable(&yo_core::Error::Refused(status)), "{status}");
    }
    for status in [400, 404, 409, 413] {
        assert!(!yo::retry_later(&yo::YoError::Refused { status }), "{status}");
    }
}

#[test]
fn the_app_layer_acknowledges_each_batch_itself_and_sends_a_photo_once() {
    let hub = TestHub::start();
    let n = name_number();
    let (pa, pb) = (username(n), username(n + 1));
    let a = client(&hub, &pa, "ALICE", Disk::new());
    let file_b = Disk::new();
    let b = client(&hub, &pb, "BOB", file_b.clone());
    a.send_yo(pb.clone()).unwrap();
    let first = b.sync(0).unwrap();
    assert_eq!(yos(&first, &a.user_id()), 1);
    // Another call ends before the app stored the first batch: it does not acknowledge it. The app stores the second.
    a.send_yo(pb.clone()).unwrap();
    let second = b.sync(0).unwrap();
    assert_eq!(yos(&second, &a.user_id()), 1);
    b.acknowledge(second);
    // A crash: the first batch comes again, as it was; the second does not.
    let restart = || {
        let app = Arc::new(App(Http::new(hub.url())));
        reopen(app, file_b.clone(), vec![7; 32]).unwrap()
    };
    let b = restart();
    let again = b.sync(0).unwrap();
    assert!(again == first, "the batch not acknowledged, again");
    b.acknowledge(again);
    let b = restart();
    assert!(b.sync(0).unwrap().is_empty(), "both acknowledged now");
    // A photo whose Yo the app sends again (its answer lost before it took it off its queue): it goes once.
    let sealed = yo::seal_media(b"JPEG".repeat(1000), 800, 600).unwrap();
    a.upload_media_to(yo::send_target(pb.clone()), sealed.media.clone(), sealed.ciphertext).unwrap();
    a.send_photo(pb.clone(), sealed.media.clone()).unwrap();
    a.send_photo(pb.clone(), sealed.media).unwrap();
    a.send_yo(pb.clone()).unwrap();
    let events = drain(&b);
    let photos =
        events.iter().filter(|e| matches!(e, YoEvent::Message { kind: MessageKind::Photo { .. }, .. })).count();
    assert_eq!((photos, yos(&events, &a.user_id())), (1, 1), "the photo once, the Yo after it still");
}

/// The app's transport, holding deliveries to one user until the test lets each go.
struct Gate {
    app: App,
    closed: Arc<std::sync::atomic::AtomicBool>,
    path: String,
    held: Mutex<std::sync::mpsc::Sender<()>>,
    release: Mutex<std::sync::mpsc::Receiver<()>>,
}

impl HttpTransport for Gate {
    fn opened(&self, _: String, _: String, _: u16) {}

    fn request(&self, method: String, path: String, headers: Vec<yo::Header>, body: Vec<u8>) -> HttpResult {
        if method == "POST" && path == self.path && self.closed.load(std::sync::atomic::Ordering::Relaxed) {
            self.held.lock().unwrap().send(()).unwrap();
            self.release.lock().unwrap().recv().unwrap();
        }
        self.app.request(method, path, headers, body)
    }
}

fn yos(events: &[YoEvent], from: &str) -> usize {
    events.iter().filter(|e| matches!(e, YoEvent::Message { user, kind: MessageKind::Yo, .. } if user == from)).count()
}

/// Everything waiting for a client, until its inbox is empty.
fn drain(client: &YoClient) -> Vec<YoEvent> {
    let mut events = Vec::new();
    loop {
        let more = client.sync(0).unwrap();
        if more.is_empty() {
            return events;
        }
        events.extend(more);
    }
}

#[test]
fn the_app_layer_sends_to_one_friend_while_a_delivery_to_another_waits() {
    use std::sync::mpsc::channel;
    use std::time::Duration;
    let hub = TestHub::start();
    let n = name_number();
    let (pa, pb, pc) = (username(n), username(n + 1), username(n + 2));
    let b = client(&hub, &pb, "BOB", Disk::new());
    let c = client(&hub, &pc, "CAROL", Disk::new());
    let (held, holding) = channel();
    let (release, released) = channel();
    let b_user: [u8; 16] = hex(&b.user_id()).try_into().unwrap();
    let gate_closed = Arc::new(std::sync::atomic::AtomicBool::new(false));
    let gate = Arc::new(Gate {
        app: App(Http::new(hub.url())),
        closed: gate_closed.clone(),
        path: oyip::net::api::deliver_path(&b_user),
        held: Mutex::new(held),
        release: Mutex::new(released),
    });
    let a = register_on(gate, Disk::new(), vec![7; 32], pa.clone(), None, None, Some("ALICE".into()), 0, String::new())
        .unwrap();
    // The chats, in use; then the door to B closes.
    a.send_yo(pc.clone()).unwrap();
    a.send_yo(pb.clone()).unwrap();
    gate_closed.store(true, std::sync::atomic::Ordering::Relaxed);
    // A Yo to B waits at the hub's door; meanwhile A sends to C, queues a second Yo to B, reads its contacts.
    let waiting = std::thread::spawn({
        let (a, pb) = (a.clone(), pb.clone());
        move || a.send_yo(pb)
    });
    holding.recv_timeout(Duration::from_secs(30)).expect("the delivery to B starts");
    assert_eq!((a.waiting_unheld(), a.outbox_goes()), (0, true), "no banner for one on its way, yet it is not there");
    let (done, finished) = channel();
    std::thread::spawn({
        let (a, pb, pc) = (a.clone(), pb.clone(), pc.clone());
        move || {
            a.send_yo(pc).unwrap();
            a.send_yo(pb).unwrap(); // behind the one on its way, not past it
            done.send(a.contacts().len()).unwrap();
        }
    });
    assert_eq!(finished.recv_timeout(Duration::from_secs(30)).expect("calls do not wait for the delivery"), 2);
    assert_eq!(yos(&drain(&c), &a.user_id()), 2);
    // Let go: the Yo on its way, then the one queued behind it.
    release.send(()).unwrap();
    holding.recv_timeout(Duration::from_secs(30)).expect("the queued Yo follows");
    release.send(()).unwrap();
    waiting.join().unwrap().unwrap();
    assert!(!a.outbox_goes(), "the hub has them all");
    assert_eq!(yos(&drain(&b), &a.user_id()), 3);
}

/// A name that changed hands: the app's Yo to it goes to whoever has it now (asked of the hub, spec 3.1), not to the
/// contact that had it.
#[test]
fn the_app_layer_sends_a_name_to_whoever_has_it_now() {
    let hub = TestHub::start();
    let n = name_number();
    let (pa, pb) = (username(n), username(n + 1));
    let a = client(&hub, &pa, "ALICE", Disk::new());
    let b = client(&hub, &pb, "BOB", Disk::new());
    b.send_yo(pa.clone()).unwrap();
    assert_eq!(yos(&drain(&a), &b.user_id()), 1);
    a.delete_account().unwrap();
    let c = client(&hub, &pa, "CAROL", Disk::new());
    b.send_yo(pa.clone()).unwrap();
    assert_eq!(yos(&drain(&c), &b.user_id()), 1);
    assert!(b.contacts().iter().all(|k| k.user == c.user_id() || k.handles.is_empty()));
}

/// The app's transport over a phone's network: every request takes a round trip.
struct Slow(App);

impl HttpTransport for Slow {
    fn opened(&self, _: String, _: String, _: u16) {}

    fn request(&self, method: String, path: String, headers: Vec<yo::Header>, body: Vec<u8>) -> HttpResult {
        std::thread::sleep(std::time::Duration::from_millis(40));
        self.0.request(method, path, headers, body)
    }
}

/// Like the app under a thumb, over a phone's network: A sends bursts to 20 friends at once, each from its own
/// thread, while those friends send bursts to A and A's inbox waits. Every Yo arrives once, both ways, in bounded time
/// (sends to several friends and the inbox share the network rather than taking turns); the chats still work.
#[test]
fn the_app_layer_sends_and_receives_bursts_with_many_friends_at_once() {
    use std::sync::atomic::{AtomicBool, Ordering};
    use std::time::{Duration, Instant};
    const FRIENDS: u64 = 20;
    const BURST: usize = 5;
    let hub = TestHub::start();
    let n = name_number();
    let pa = username(n);
    let slow = Arc::new(Slow(App(Http::new(hub.url()))));
    let a = register_on(slow, Disk::new(), vec![7; 32], pa.clone(), None, None, None, 0, "".into()).unwrap();
    let friends: Vec<(String, Arc<YoClient>)> = (1..=FRIENDS)
        .map(|i| {
            let p = username(n + i);
            let friend = client(&hub, &p, "FRIEND", Disk::new());
            (p, friend)
        })
        .collect();
    // The chats exist: A's first Yo to each, taken in.
    for (p, friend) in &friends {
        a.send_yo(p.clone()).unwrap();
        assert_eq!(yos(&drain(friend), &a.user_id()), 1);
    }
    let started = Instant::now();
    let stop = Arc::new(AtomicBool::new(false));
    let got = Arc::new(Mutex::new(Vec::<YoEvent>::new()));
    // A's inbox, waiting as the app's does (a short wait, so the test ends soon).
    let listening = std::thread::spawn({
        let (a, got, stop) = (a.clone(), got.clone(), stop.clone());
        move || {
            while !stop.load(Ordering::Relaxed) {
                let events = a.sync(1).unwrap();
                got.lock().unwrap().extend(events);
            }
        }
    });
    let (finished, done) = std::sync::mpsc::channel();
    // What each friend's sends brought (a send may receive first).
    let heard: Vec<Arc<Mutex<Vec<YoEvent>>>> = friends.iter().map(|_| Arc::default()).collect();
    let mut threads = Vec::new();
    for ((p, friend), heard) in friends.iter().zip(&heard) {
        threads.push(std::thread::spawn({
            let (a, p, got, finished) = (a.clone(), p.clone(), got.clone(), finished.clone());
            move || {
                for _ in 0..BURST {
                    let events = a.send_yo(p.clone()).unwrap();
                    got.lock().unwrap().extend(events);
                }
                finished.send(()).unwrap();
            }
        }));
        threads.push(std::thread::spawn({
            let (friend, pa, finished, heard) = (friend.clone(), pa.clone(), finished.clone(), heard.clone());
            move || {
                for _ in 0..BURST {
                    let events = friend.send_yo(pa.clone()).unwrap();
                    heard.lock().unwrap().extend(events);
                }
                finished.send(()).unwrap();
            }
        }));
    }
    // Bounded: a send that hangs fails the test instead of holding it.
    for _ in 0..threads.len() {
        let left = Duration::from_secs(60).saturating_sub(started.elapsed());
        done.recv_timeout(left).expect("the sends end in time");
    }
    for thread in threads {
        thread.join().unwrap();
    }
    let everyone: Vec<String> = friends.iter().map(|(_, f)| f.user_id()).collect();
    while everyone.iter().any(|user| yos(&got.lock().unwrap(), user) < BURST) {
        assert!(started.elapsed() < Duration::from_secs(60), "Yos to A are slow to arrive");
        std::thread::sleep(Duration::from_millis(50));
    }
    stop.store(true, Ordering::Relaxed);
    listening.join().unwrap();
    for user in &everyone {
        assert_eq!(yos(&got.lock().unwrap(), user), BURST, "each Yo to A once");
    }
    for ((_, friend), heard) in friends.iter().zip(&heard) {
        let mut events = std::mem::take(&mut *heard.lock().unwrap());
        events.extend(drain(friend));
        assert_eq!(yos(&events, &a.user_id()), BURST, "each Yo from A once");
    }
    assert!(started.elapsed() < Duration::from_secs(60));
    assert_eq!(a.contacts().len(), FRIENDS as usize);
    // The chats are in order both ways.
    for (p, friend) in &friends {
        a.send_yo(p.clone()).unwrap();
        assert_eq!(yos(&drain(friend), &a.user_id()), 1);
        friend.send_yo(pa.clone()).unwrap();
        assert_eq!(yos(&drain(&a), &friend.user_id()), 1);
    }
}

#[test]
fn the_app_layer_asks_who_a_typed_name_is_before_the_first_yo() {
    let hub = TestHub::start();
    let app = || Arc::new(App(Http::new(hub.url())));
    let named =
        |name: &str| register_on(app(), Disk::new(), vec![7; 32], name.into(), None, None, None, 0, "".into()).unwrap();
    let n = name_number();
    let (bot, me) = (named(&format!("YoBot{n}")), named(&format!("Ann{n}")));
    let found = me.whois(format!("yobot{n}")).unwrap().expect("on Yo");
    assert_eq!((found.user, found.username), (bot.user_id(), Some(format!("YoBot{n}"))));
    assert!(me.whois(format!("nobody{n}")).unwrap().is_none());
    assert!(me.whois("not a name!".into()).unwrap().is_none(), "a malformed invite name is nobody");
    assert!(me.whois(format!("ann{n}")).is_err(), "oneself");
    assert!(me.contacts().is_empty(), "asking makes no contact");
    // The first Yo by the user id it gave: the contact has the owner's spelling.
    me.send_yo(bot.user_id()).unwrap();
    assert_eq!(me.contacts()[0].handles, vec![format!("YoBot{n}")]);
    assert_eq!(yos(&drain(&bot), &me.user_id()), 1);
}

/// A friend by their scanned code: the mark their app shows fits the key the hub names, another's does not; noted once
/// they are a friend.
#[test]
fn the_app_layer_takes_a_friend_by_their_code() {
    let hub = TestHub::start();
    let app = || Arc::new(App(Http::new(hub.url())));
    let named =
        |name: &str| register_on(app(), Disk::new(), vec![7; 32], name.into(), None, None, None, 0, "".into()).unwrap();
    let n = name_number();
    let (friend, me) = (named(&format!("Code{n}")), named(&format!("Scan{n}")));
    let mark = friend.code_mark().unwrap();
    assert_eq!(mark.len(), 22, "as the apps read it out of the link");
    let found = me.whois(format!("code{n}")).unwrap().expect("on Yo");
    let matches = |mark: String| yo::code_matches(found.user.clone(), found.account_key.clone(), mark);
    assert!(matches(mark) && !matches(me.code_mark().unwrap()) && !matches("".into()));
    assert!(me.match_code(found.user.clone(), found.account_key.clone()).is_err(), "no friend yet");
    assert!(me.contacts().is_empty(), "and none made of it");
    me.set_friend(found.user.clone(), Some(format!("Code{n}")), Some(1)).unwrap();
    me.match_code(found.user.clone(), found.account_key.clone()).unwrap();
    assert!(me.match_code(found.user.clone(), vec![1; 3]).is_err(), "no key");
    let contact = me.contact(found.user.clone()).unwrap().unwrap();
    assert!(contact.code && !contact.verified && !contact.unconfirmed);
    me.set_verified(found.user.clone(), true).unwrap();
    let contact = me.contact(found.user).unwrap().unwrap();
    assert!(contact.verified && !contact.code, "the one that says more");
}

/// The hub takes so many deliveries a minute from one sender (spec 4.1); a burst over it waits in the outbox and goes
/// out, in order, as the app sends it again. Nothing is lost.
#[test]
fn the_app_layer_sends_a_burst_over_the_hubs_limit_later_in_order() {
    use std::time::{Duration, Instant};
    // Yos until the hub refuses one (at any machine's pace), then a few more: they wait, and go at a Yo a second.
    let mut config = oy_hub::config::Config::for_tests();
    config.limits.anonymous_per_ip_minute = 60;
    let hub = TestHub::start_with(config, "127.0.0.1:0");
    let n = name_number();
    let (pa, pb) = (username(n), username(n + 1));
    let a = client(&hub, &pa, "ALICE", Disk::new());
    let b = client(&hub, &pb, "BOB", Disk::new());
    a.send_yo(pb.clone()).unwrap();
    assert_eq!(yos(&drain(&b), &a.user_id()), 1);
    a.sync(0).unwrap();
    let mut burst = 0;
    while a.waiting() == 0 {
        assert!(burst < 1000, "never over the limit");
        a.send_yo(pb.clone()).unwrap(); // each one fine: what the hub refuses waits
        burst += 1;
    }
    for _ in 0..4 {
        a.send_yo(pb.clone()).unwrap();
        burst += 1;
    }
    let started = Instant::now();
    while a.waiting() > 0 {
        assert!(started.elapsed() < Duration::from_secs(180), "the outbox empties at the hub's pace");
        std::thread::sleep(Duration::from_secs(1));
        a.deliver().unwrap();
    }
    let events = drain(&b);
    let sent: Vec<u64> = events
        .iter()
        .filter_map(|e| match e {
            YoEvent::Message { sent_at_ms, kind: MessageKind::Yo, .. } => Some(*sent_at_ms),
            _ => None,
        })
        .collect();
    assert_eq!(sent.len(), burst, "each once");
    assert!(sent.windows(2).all(|w| w[0] <= w[1]), "in order");
}

/// A client on `disk` as the app registers it.
fn shared_client(transport: Arc<App>, disk: &Arc<Disk>, username: &str, name: Option<&str>) -> Arc<YoClient> {
    YoClient::register_username_db(
        transport,
        disk.db(),
        vec![7; 32],
        Some(Process::new(disk)),
        username.into(),
        None,
        None,
        None,
        name.map(Into::into),
        0,
        String::new(),
        None,
    )
    .unwrap()
}

/// An extension's client on the app's state: no turn to open it, each step takes its own.
fn guest_client(transport: Arc<App>, disk: &Arc<Disk>) -> Arc<YoClient> {
    YoClient::open_db(transport, disk.db(), vec![7; 32], true, Some(Process::new(disk))).unwrap()
}

#[test]
fn the_app_layer_shares_its_state_with_an_extension_in_turns() {
    let hub = TestHub::start();
    let n = name_number();
    let (pa, pb) = (username(n), username(n + 1));
    let transport = || Arc::new(App(Http::new(hub.url())));
    let disk = Disk::new();
    let a = shared_client(transport(), &disk, &pa, Some("ALICE"));
    let b = client(&hub, &pb, "BOB", Disk::new());
    a.send_yo(pb.clone()).unwrap();
    assert_eq!(yos(&drain(&b), &a.user_id()), 1);
    b.send_yo(pa.clone()).unwrap();

    // A share extension, while the app sleeps: it opens the newest state and sends (receiving B's Yo first); what it
    // receives stays for the app.
    let guest = |send: &dyn Fn(&YoClient) -> Vec<YoEvent>| {
        let g = guest_client(transport(), &disk);
        let events = send(&g);
        g.acknowledge_events();
        events
    };
    let photo = yo::seal_media(b"JPEG".repeat(1000), 160, 120).unwrap();
    let returned = guest(&|g| {
        let to = yo::send_target(b.user_id());
        let mut events = g.upload_media_to(to, photo.media.clone(), photo.ciphertext.clone()).unwrap();
        events.extend(g.send_photo(b.user_id(), photo.media.clone()).unwrap());
        events.extend(g.sync(0).unwrap());
        events
    });
    assert_eq!(yos(&returned, &b.user_id()), 1, "the guest saw B's Yo");
    let at_b = drain(&b);
    assert!(at_b.iter().any(|e| matches!(e, YoEvent::Message { kind: MessageKind::Photo { .. }, .. })));

    // A notification extension: one short sync for B's next Yo, returned once; nothing new on a second sync.
    b.send_yo(pa.clone()).unwrap();
    let returned = guest(&|g| {
        let first = g.sync(0).unwrap();
        assert!(g.sync(0).unwrap().is_empty(), "returned once");
        first
    });
    assert_eq!(yos(&returned, &b.user_id()), 1);

    // The app, awake again: what the extensions saved, B's two Yos among it, handed to it at once from the state
    // (`saved_events`, no request to the hub); then it sends on from the newest state, and B opens all of it.
    let events = a.saved_events().unwrap();
    assert_eq!(yos(&events, &b.user_id()), 2, "what the guests received comes to the app");
    a.acknowledge_events();
    assert!(a.saved_events().unwrap().is_empty(), "handed once");
    assert!(a.sync(0).unwrap().is_empty(), "acknowledged");
    a.send_yo(b.user_id()).unwrap();
    a.send_yo(b.user_id()).unwrap();
    assert_eq!(yos(&drain(&b), &a.user_id()), 2);
    b.send_yo(pa.clone()).unwrap();
    assert_eq!(yos(&a.sync(0).unwrap(), &b.user_id()), 1);
    assert!(!disk.is_held(), "every turn given back");
}

/// The deliveries a transport sees, and whether the turn was held while each went; while `offline`, none goes.
struct Watch {
    app: App,
    disk: Arc<Disk>,
    offline: std::sync::atomic::AtomicBool,
    held: Mutex<Vec<bool>>,
}

impl HttpTransport for Watch {
    fn opened(&self, _: String, _: String, _: u16) {}

    fn request(&self, method: String, path: String, headers: Vec<yo::Header>, body: Vec<u8>) -> HttpResult {
        if method == "POST" && path.starts_with("/v1/inbox/") && path != oyip::net::api::INBOX_ACK {
            if self.offline.load(std::sync::atomic::Ordering::Relaxed) {
                return HttpResult { status: 0, body: Vec::new(), error: Some("offline".into()), headers: Vec::new() };
            }
            self.held.lock().unwrap().push(self.disk.is_held());
        }
        self.app.request(method, path, headers, body)
    }
}

/// What waited in the outbox goes with the app's next sync without the turn held, so the notification service is not
/// kept waiting by envelopes on a slow network; the Yo arrives once.
#[test]
fn the_app_layer_syncs_its_outbox_without_holding_the_turn() {
    use std::sync::atomic::Ordering;
    let hub = TestHub::start();
    let n = name_number();
    let (pa, pb) = (username(n), username(n + 1));
    let disk = Disk::new();
    let watch = Arc::new(Watch {
        app: App(Http::new(hub.url())),
        disk: disk.clone(),
        offline: false.into(),
        held: Mutex::new(Vec::new()),
    });
    let a = YoClient::register_username_db(
        watch.clone(),
        disk.db(),
        vec![7; 32],
        Some(Process::new(&disk)),
        pa.clone(),
        None,
        None,
        None,
        Some("ALICE".into()),
        0,
        String::new(),
        None,
    )
    .unwrap();
    let b = client(&hub, &pb, "BOB", Disk::new());
    a.send_yo(pb.clone()).unwrap();
    assert_eq!(yos(&drain(&b), &a.user_id()), 1);
    drain(&a);
    // Offline: the next Yo waits in the outbox.
    watch.offline.store(true, Ordering::Relaxed);
    _ = a.send_yo(b.user_id());
    assert_eq!(a.waiting(), 1);
    watch.offline.store(false, Ordering::Relaxed);
    watch.held.lock().unwrap().clear();
    a.sync(0).unwrap();
    let held = std::mem::take(&mut *watch.held.lock().unwrap());
    assert!(!held.is_empty(), "the sync sent what waited");
    assert!(held.iter().all(|held| !held), "never under the turn: {held:?}");
    assert_eq!(a.waiting(), 0);
    assert_eq!(yos(&drain(&b), &a.user_id()), 1);
    assert!(!disk.is_held(), "every turn given back");
}

/// The same for the app's foreground maintenance: what waited in the outbox goes without the turn held.
#[test]
fn the_app_layer_maintains_without_holding_the_turn_for_its_outbox() {
    use std::sync::atomic::Ordering;
    let hub = TestHub::start();
    let n = name_number();
    let (pa, pb) = (username(n), username(n + 1));
    let disk = Disk::new();
    let watch = Arc::new(Watch {
        app: App(Http::new(hub.url())),
        disk: disk.clone(),
        offline: false.into(),
        held: Mutex::new(Vec::new()),
    });
    let a = YoClient::register_username_db(
        watch.clone(),
        disk.db(),
        vec![7; 32],
        Some(Process::new(&disk)),
        pa.clone(),
        None,
        None,
        None,
        Some("ALICE".into()),
        0,
        String::new(),
        None,
    )
    .unwrap();
    let b = client(&hub, &pb, "BOB", Disk::new());
    a.send_yo(pb.clone()).unwrap();
    assert_eq!(yos(&drain(&b), &a.user_id()), 1);
    drain(&a);
    watch.offline.store(true, Ordering::Relaxed);
    _ = a.send_yo(b.user_id());
    assert_eq!(a.waiting(), 1);
    watch.offline.store(false, Ordering::Relaxed);
    watch.held.lock().unwrap().clear();
    a.maintenance().unwrap();
    let held = std::mem::take(&mut *watch.held.lock().unwrap());
    assert!(!held.is_empty(), "the maintenance sent what waited");
    assert!(held.iter().all(|held| !held), "never under the turn: {held:?}");
    assert_eq!(a.waiting(), 0);
    assert_eq!(yos(&drain(&b), &a.user_id()), 1);
    assert!(!disk.is_held(), "every turn given back");
}

/// Reads never wait for the turn: while an extension holds it (a long step), the app reads its friends, contacts and
/// groups at once, from the last committed state, and sees what the extension wrote as soon as it is written.
#[test]
fn the_app_layer_reads_while_an_extension_holds_the_turn() {
    use std::time::{Duration, Instant};
    let hub = TestHub::start();
    let n = name_number();
    let (pa, pb) = (username(n), username(n + 1));
    let transport = || Arc::new(App(Http::new(hub.url())));
    let disk = Disk::new();
    let a = shared_client(transport(), &disk, &pa, None);
    let b = client(&hub, &pb, "BOB", Disk::new());
    a.set_friend(b.user_id(), Some("BOB".into()), Some(3)).unwrap();
    a.send_yo(b.user_id()).unwrap();
    let g = guest_client(transport(), &disk);
    g.set_friend(b.user_id(), Some("ROBERT".into()), Some(4)).unwrap();
    // The extension in a long step: the turn held.
    let blocker = Process::new(&disk);
    blocker.hold();
    let started = Instant::now();
    let friends = a.friends();
    assert!(started.elapsed() < Duration::from_secs(2), "no wait for the turn");
    assert_eq!(friends.len(), 1);
    assert_eq!(friends[0].name.as_deref(), Some("ROBERT"), "the extension's write, taken in by a read");
    assert!(a.contacts().iter().any(|c| c.user == b.user_id()));
    assert!(a.groups().unwrap().is_empty());
    assert!(a.storage_saved_at().is_ok());
    // A write waits for the turn, and goes once it is given back.
    let writing = {
        let a = a.clone();
        let user = b.user_id();
        std::thread::spawn(move || a.set_friend(user, Some("BOBBY".into()), None))
    };
    std::thread::sleep(Duration::from_millis(300));
    assert!(!writing.is_finished(), "the write waits for the turn");
    blocker.release();
    writing.join().unwrap().unwrap();
    assert_eq!(g.friends()[0].name.as_deref(), Some("BOBBY"), "and the extension reads it without a turn");
    assert!(!disk.is_held());
}

#[test]
fn the_app_layer_takes_in_what_an_extension_did_while_its_long_poll_waited() {
    use std::sync::mpsc::channel;
    use std::time::Duration;
    let hub = TestHub::start();
    let n = name_number();
    let (pa, pb) = (username(n), username(n + 1));
    let disk = Disk::new();
    let (waiting, waited) = channel();
    let (release, released) = channel();
    let held =
        Arc::new(Held { app: App(Http::new(hub.url())), waiting: Mutex::new(waiting), release: Mutex::new(released) });
    let a = YoClient::register_username_db(
        held,
        disk.db(),
        vec![7; 32],
        Some(Process::new(&disk)),
        pa.clone(),
        None,
        None,
        None,
        Some("ALICE".into()),
        0,
        String::new(),
        None,
    )
    .unwrap();
    let b = client(&hub, &pb, "BOB", Disk::new());
    a.send_yo(pb.clone()).unwrap();
    assert_eq!(yos(&drain(&b), &a.user_id()), 1);
    let syncing = {
        let a = a.clone();
        std::thread::spawn(move || a.sync(25))
    };
    waited.recv_timeout(Duration::from_secs(30)).expect("the long poll starts");
    // While it waits (the turn is free then), B writes and the extension sends and receives.
    b.send_yo(pa.clone()).unwrap();
    let g = guest_client(Arc::new(App(Http::new(hub.url()))), &disk);
    let mut seen = g.send_yo(b.user_id()).unwrap();
    seen.extend(g.sync(0).unwrap());
    assert_eq!(yos(&seen, &b.user_id()), 1, "received before its send, once");
    drop(g);
    // The long poll's answer (B's Yo, received by the extension already) is processed against the newest state.
    release.send(()).unwrap();
    let events = syncing.join().unwrap().unwrap();
    assert_eq!(yos(&events, &b.user_id()), 1, "once, from the extension's events");
    a.acknowledge_events();
    a.send_yo(b.user_id()).unwrap();
    assert_eq!(yos(&drain(&b), &a.user_id()), 2);
    b.send_yo(pa).unwrap();
    assert_eq!(yos(&a.sync(0).unwrap(), &b.user_id()), 1);
}

#[test]
fn the_app_layer_closes_a_client_whose_shared_state_went_away() {
    let hub = TestHub::start();
    let n = name_number();
    let (pa, pb) = (username(n), username(n + 1));
    let transport = || Arc::new(App(Http::new(hub.url())));
    let b = client(&hub, &pb, "BOB", Disk::new());
    let disk = Disk::new();
    let a = shared_client(transport(), &disk, &pa, None);
    a.send_yo(pb.clone()).unwrap();
    // A guest opened on A's state.
    let g = guest_client(transport(), &disk);
    // Signed out, and in again as another account under the same key: the guest neither acts as it nor saves.
    disk.db().clear().unwrap();
    let other = shared_client(transport(), &disk, &username(n + 2), None);
    let saved = disk.word();
    assert!(matches!(g.send_yo(pb.clone()), Err(yo::YoError::Closed)));
    assert!(matches!(g.sync(0), Err(yo::YoError::Closed)), "closed for good");
    assert!(g.is_closed(), "the app can tell a closed client from a state that does not open");
    assert!(g.contacts().is_empty());
    assert!(!a.is_closed(), "closed only at its next step");
    assert!(matches!(a.sync(0), Err(yo::YoError::Closed)), "the app's old client too");
    assert!(a.is_closed());
    // Opened again, the app's client is the account now on the state: the other one, working.
    let reopened = YoClient::open_db(transport(), disk.db(), vec![7; 32], false, Some(Process::new(&disk))).unwrap();
    assert!(!reopened.is_closed());
    assert_eq!(reopened.user_id(), other.user_id());
    reopened.sync(0).unwrap();
    assert_eq!(disk.word(), saved, "nothing saved over the other account's state");
    // A client whose state is gone (signed out): closed too.
    disk.db().clear().unwrap();
    assert!(matches!(other.send_yo(pb.clone()), Err(yo::YoError::Closed)));
    assert!(matches!(other.friends().len(), 0));
    assert_eq!(disk.word(), None, "and nothing made again");
    assert!(drain(&b).iter().all(|e| !matches!(e, YoEvent::Message { user, .. } if *user == other.user_id())));
}

/// Chaos of two processes on one account, many accounts at once: the app's long poll runs all the time, an
/// extension opens the state as a guest again and again (sends Yos, syncs like the notification service), the friend
/// writes meanwhile, and the app reads its contacts without a turn all along. Every Yo arrives exactly once, both
/// ways; every turn is given back; the state stays loadable.
#[test]
fn the_app_layer_and_its_extensions_take_turns_under_load() {
    use std::sync::atomic::{AtomicUsize, Ordering::Relaxed};
    use std::time::{Duration, Instant};
    let hub = Arc::new(TestHub::start());
    let n = name_number();
    let transport = |hub: &TestHub| Arc::new(App(Http::new(hub.url())));
    let accounts: Vec<_> = (0..6u64)
        .map(|i| {
            let disk = Disk::new();
            let a = shared_client(transport(&hub), &disk, &username(n + 2 * i), None);
            let friend = client(&hub, &username(n + 2 * i + 1), "FRIEND", Disk::new());
            a.send_yo(friend.user_id()).unwrap();
            assert_eq!(yos(&drain(&friend), &a.user_id()), 1);
            (disk, a, friend)
        })
        .collect();
    let until = Instant::now() + Duration::from_secs(20);
    let handles: Vec<_> = accounts
        .into_iter()
        .enumerate()
        .map(|(i, (disk, a, friend))| {
            let hub = hub.clone();
            std::thread::spawn(move || {
                let me = a.user_id();
                let (friend_id, sent_by_app, sent_by_guest, sent_by_friend) =
                    (friend.user_id(), AtomicUsize::new(1), AtomicUsize::new(0), AtomicUsize::new(0));
                let got_by_app = AtomicUsize::new(0);
                let got_by_friend = AtomicUsize::new(0);
                let reads = AtomicUsize::new(0);
                let guest_sent_under_load = std::sync::atomic::AtomicBool::new(false);
                std::thread::scope(|s| {
                    // The app: its long poll, and now and then a Yo of its own.
                    s.spawn(|| {
                        let mut k = 0u32;
                        while Instant::now() < until {
                            let events = a.sync(1).unwrap();
                            got_by_app.fetch_add(yos(&events, &friend_id), Relaxed);
                            a.acknowledge_events();
                            k += 1;
                            if k.is_multiple_of(3) {
                                let events = a.send_yo(friend_id.clone()).unwrap();
                                sent_by_app.fetch_add(1, Relaxed);
                                got_by_app.fetch_add(yos(&events, &friend_id), Relaxed);
                                a.acknowledge_events();
                            }
                        }
                    });
                    // The app's list: reads all along, never a turn; the friend is always there.
                    s.spawn(|| {
                        while Instant::now() < until {
                            assert!(a.contacts().iter().any(|c| c.user == friend_id), "account {i}: a read sees all");
                            reads.fetch_add(1, Relaxed);
                            std::thread::sleep(Duration::from_millis(5));
                        }
                    });
                    // The extensions: a share sheet that sends, a notification service that syncs, each a guest.
                    s.spawn(|| {
                        let mut k = 0u64;
                        while Instant::now() < until {
                            let g = guest_client(transport(&hub), &disk);
                            if k.is_multiple_of(2) {
                                g.send_yo(friend_id.clone()).unwrap();
                                sent_by_guest.fetch_add(1, Relaxed);
                                if Instant::now() < until {
                                    guest_sent_under_load.store(true, Relaxed);
                                }
                            } else {
                                g.sync(0).unwrap();
                            }
                            drop(g);
                            k += 1;
                            std::thread::sleep(Duration::from_millis(30 + (k * 7 + i as u64) % 50));
                        }
                    });
                    // The friend writes and reads.
                    s.spawn(|| {
                        while Instant::now() < until {
                            // A send receives first: what came with it counts too.
                            got_by_friend.fetch_add(yos(&friend.send_yo(me.clone()).unwrap(), &me), Relaxed);
                            sent_by_friend.fetch_add(1, Relaxed);
                            got_by_friend.fetch_add(yos(&friend.sync(0).unwrap(), &me), Relaxed);
                            std::thread::sleep(Duration::from_millis(40));
                        }
                    });
                });
                // Quiet: everything still on its way arrives.
                for _ in 0..5 {
                    got_by_app.fetch_add(yos(&a.sync(0).unwrap(), &friend_id), Relaxed);
                    a.acknowledge_events();
                    got_by_friend.fetch_add(yos(&drain(&friend), &me), Relaxed);
                }
                let sent = sent_by_app.load(Relaxed) + sent_by_guest.load(Relaxed);
                // The first Yo was counted before the run.
                assert_eq!(got_by_friend.load(Relaxed) + 1, sent, "account {i}: the friend got every Yo once");
                assert_eq!(
                    got_by_app.load(Relaxed),
                    sent_by_friend.load(Relaxed),
                    "account {i}: the app got every Yo once"
                );
                // Opening a guest is a WAL read. A successful send needs a write turn, but its
                // rate also depends on state restoration, SQLite I/O and the hub.
                // ~80 locally; a slow CI disk (full fsync per write) gives far fewer, but never none.
                assert!(guest_sent_under_load.load(Relaxed), "account {i}: the extension sent before load ended");
                assert!(sent_by_guest.load(Relaxed) >= 3, "account {i}: the extension had turns");
                assert!(reads.load(Relaxed) > 100, "account {i}: the list read all along");
                assert!(!disk.is_held(), "account {i}: every turn given back");
                assert!(YoClient::open_db(transport(&hub), disk.db(), vec![7; 32], true, None).is_ok());
            })
        })
        .collect();
    for handle in handles {
        handle.join().unwrap();
    }
}

/// A full disk made the media outbox's calls throw `Save`, which `media_retry_later` took for a refusal for good: the
/// app dropped the photo or video with its file. Now it is "later", and the photo goes once the state saves again.
#[test]
fn a_photo_whose_state_did_not_save_is_tried_again_later() {
    let hub = TestHub::start();
    let n = name_number();
    let (pa, pb) = (username(n), username(n + 1));
    let disk = Disk::new();
    let app = Arc::new(App(Http::new(hub.url())));
    let a = register_on(app, disk.clone(), vec![7; 32], pa, None, None, None, 0, String::new()).unwrap();
    let _b = client(&hub, &pb, "BOB", Disk::new());
    disk.full.store(true, std::sync::atomic::Ordering::Relaxed);
    let sealed = yo::seal_media(b"JPEG".repeat(1000), 800, 600).unwrap();
    let error = a
        .upload_media_to(yo::send_target(pb.clone()), sealed.media.clone(), sealed.ciphertext.clone())
        .err()
        .expect("not saved");
    assert!(matches!(error, yo::YoError::Save { .. }), "{error:?}");
    assert!(yo::retry_later(&error), "kept for later");
    disk.full.store(false, std::sync::atomic::Ordering::Relaxed);
    a.upload_media_to(yo::send_target(pb), sealed.media, sealed.ciphertext).unwrap();
}

/// The database out of room ("Full", the core's word for SQLITE_FULL) is the phone's storage: the banner says that, not
/// "Something went wrong" or "Not Sent". Any other failed save is not.
#[test]
fn a_full_database_is_a_full_phone() {
    let problem = |kind: &str| yo::product_problem_of(&yo::YoError::Save { message: kind.into() });
    assert_eq!(problem("Full"), yo_ui::Problem::StorageFull);
    assert_eq!(
        problem("Io/4874"),
        yo_ui::Problem::StorageFull,
        "no room for its shared memory file (SQLITE_IOERR_SHMSIZE)"
    );
    for other in ["Busy", "Io/5386", "InvalidDatabase"] {
        assert_eq!(problem(other), yo_ui::Problem::Failed, "{other}");
    }
}

/// A Yo the core did not take, kept by the app with its number: whether it goes by itself later (the bar says that it
/// waits) or its bar asks. Both apps go by this.
#[test]
fn a_kept_yo_goes_later_for_what_passes() {
    use yo::YoError as E;
    let save = |kind: &str| E::Save { message: kind.into() };
    let later = [
        E::Network { message: "no way".into() },
        E::Clock,
        E::Closed,
        E::Refused { status: 429 },
        E::Refused { status: 503 },
        save("Busy"),
        save(yo_core::statedb::TURN_ENDED),
        save("Full"),
        save("Io/4874"),
    ];
    for error in later {
        assert!(yo::yo_goes_later(&error), "{error:?}");
    }
    let asks = [
        E::State,
        E::Refused { status: 400 },
        E::Refused { status: 426 },
        E::Protocol { message: "?".into() },
        E::Blocked,
        E::NotOnYo,
        E::GroupEmpty,
        save("undelivered"),
        save("Io/5386"),
        save("InvalidDatabase"),
        save(yo_core::statedb::STALE),
    ];
    for error in asks {
        assert!(!yo::yo_goes_later(&error), "{error:?}");
    }
}

/// The app's transport with the blob store down: every upload fails.
struct NoBlobs(App);

impl HttpTransport for NoBlobs {
    fn opened(&self, _: String, _: String, _: u16) {}

    fn request(&self, method: String, path: String, headers: Vec<yo::Header>, body: Vec<u8>) -> HttpResult {
        if method == "PUT" && path.starts_with("/v1/blobs/") {
            return HttpResult { status: 0, body: Vec::new(), error: Some("offline".into()), headers: Vec::new() };
        }
        self.0.request(method, path, headers, body)
    }
}

/// A first photo opens the chat and receives the Yo waiting there; its upload fails. The Yo is not lost with it: the
/// next call (`saved_events`) hands it out.
#[test]
fn a_yo_received_while_opening_a_chat_survives_a_failed_upload() {
    let hub = TestHub::start();
    let n = name_number();
    let (pa, pb) = (username(n), username(n + 1));
    let app = Arc::new(NoBlobs(App(Http::new(hub.url()))));
    let a = register_on(app, Disk::new(), vec![7; 32], pa.clone(), None, None, None, 0, String::new()).unwrap();
    let b = client(&hub, &pb, "BOB", Disk::new());
    b.send_yo(pa).unwrap();
    let sealed = yo::seal_media(b"JPEG".repeat(1000), 800, 600).unwrap();
    assert!(a.upload_media_to(yo::send_target(pb), sealed.media, sealed.ciphertext).is_err());
    let saved = a.saved_events().unwrap();
    assert_eq!(yos(&saved, &b.user_id()), 1, "the Yo that waited, handed out again");
}

/// Only a state that does not open (another key) is `State`; the app signs in again only then.
#[test]
fn a_state_that_does_not_open_is_state() {
    let hub = TestHub::start();
    let n = name_number();
    let file = Disk::new();
    let a = client(&hub, &username(n), "ANNA", file.clone());
    let app = || Arc::new(App(Http::new(hub.url())));
    let error = reopen(app(), file.clone(), vec![8; 32]).err().expect("another key");
    assert!(matches!(error, yo::YoError::State), "{error:?}");
    let again = reopen(app(), file, vec![7; 32]).unwrap();
    assert_eq!(again.user_id(), a.user_id());
}

#[test]
fn a_closed_client_saves_nothing_and_does_nothing() {
    let hub = TestHub::start();
    let file = Disk::new();
    let a = client(&hub, &username(name_number()), "A", file.clone());
    let saved = file.word();
    assert!(!a.is_closed());
    a.close();
    assert!(a.is_closed());
    assert!(matches!(a.sync(0), Err(yo::YoError::Closed)), "every step fails");
    assert!(matches!(a.send_yo("yogpt"), Err(yo::YoError::Closed)));
    assert_eq!(file.word(), saved, "and nothing is written over the state");
}

/// Groups through the app's layer (spec 3.4): made, a Yo to it arriving as a group Yo, the group the same everywhere.
#[test]
fn the_app_layer_makes_a_group_and_yos_it() {
    let hub = TestHub::start();
    let n = name_number();
    let (pa, pb, pc) = (username(n), username(n + 1), username(n + 2));
    let a = client(&hub, &pa, "ALICE", Disk::new());
    let b = client(&hub, &pb, "BOB", Disk::new());
    let c = client(&hub, &pc, "CARL", Disk::new());
    let id = a.create_group("FAMILY".into(), vec![b.user_id(), c.user_id()]).unwrap().id;
    for x in [&b, &c] {
        let events = drain(x);
        assert!(events.iter().any(|e| matches!(e, YoEvent::GroupChanged { group } if *group == id)));
        let group = x.groups().unwrap().into_iter().find(|g| g.id == id).unwrap();
        assert_eq!((group.name.as_str(), group.members.len(), group.left), ("FAMILY", 3, false));
    }
    a.send_group_yo(id.clone()).unwrap();
    for x in [&b, &c] {
        let got = drain(x);
        let from_a = got.iter().filter(|e| {
            matches!(e, YoEvent::GroupMessage { group, user, kind: MessageKind::Yo, .. } if *group == id && *user == a.user_id())
        });
        assert_eq!(from_a.count(), 1);
    }
    c.leave_group(id.clone()).unwrap();
    drain(&a);
    assert_eq!(a.groups().unwrap()[0].members.len(), 2);
    assert!(c.groups().unwrap()[0].left);
}

/// Leaving a group: the "left" picture first while someone else is in it, at once when nobody is; what this phone does
/// not know yet (someone added from the account's other device) is read first, and without a connection nothing is
/// taken for empty.
#[test]
fn leaving_asks_who_else_is_in_the_group() {
    use yo::GroupLeaving;
    let mut config = oy_hub::config::Config::for_tests();
    config.yo_mut().add_devices = true;
    let hub = TestHub::start_with(config, "127.0.0.1:0");
    let n = name_number();
    let (name, mia) = (username(n), username(n + 7));
    let a = client(&hub, &name, "LEO", Disk::new());
    let id = a.create_group("FAMILY".into(), Vec::new()).unwrap().id;
    assert!(matches!(a.leaving_group(id.clone()).unwrap().how, GroupLeaving::Alone));

    // The group is in the account's storage before the other device reads it.
    a.write_storage().unwrap();
    let secret = a.account_secret().try_into().unwrap();
    let push = oyip::net::api::Push::none();
    let mut other = yo_core::Client::register_username(Http::new(hub.url()), &name, Some(secret), None, push).unwrap();
    other.maintenance().unwrap();
    other.fetch_stored_group(&id).unwrap();
    let mut mia = yo_tests::register(Http::new(hub.url()), &mia, None);
    other.add_to_group(&id, &[mia.user_id().to_owned()]).unwrap();
    // Her app takes it in and says yes: the members hear of it.
    mia.sync(0).unwrap();
    mia.accept_group(&id).unwrap();
    let members = || a.groups().unwrap().into_iter().find(|g| g.id == id).unwrap().members.len();
    assert_eq!(members(), 1, "this phone does not know yet");
    let leaving = a.leaving_group(id.clone()).unwrap();
    assert!(matches!(leaving.how, GroupLeaving::Others), "she is told, the group is not empty");
    assert!(leaving.events.iter().any(|e| matches!(e, YoEvent::GroupChanged { group } if *group == id)));
    assert_eq!(members(), 2);

    mia.leave_group(&id).unwrap();
    drain(&a);
    a.leave_group(id.clone()).unwrap();
    assert!(matches!(a.leaving_group(id.clone()).unwrap().how, GroupLeaving::Gone), "left already: nothing to do");

    let alone = a.create_group("OFFLINE".into(), Vec::new()).unwrap().id;
    drop(hub);
    assert!(matches!(a.leaving_group(alone), Err(yo::YoError::Network { .. })), "not known: not empty");
}

/// Background time refused: no write and no unlock, but reads go on (they need no turn), and the client can write
/// again when time is available.
#[test]
fn a_refused_shared_turn_can_be_retried() {
    use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};

    struct Retry {
        process: Arc<Process>,
        refused: AtomicBool,
        unlocks: AtomicUsize,
    }
    impl yo::StateLock for Retry {
        fn front(&self) -> bool {
            true
        }

        fn doing(&self, _: String) {}

        fn lock(&self) -> Result<(), yo::YoError> {
            if self.refused.load(Ordering::Relaxed) {
                return Err(yo::YoError::Network { message: "background time ended".into() });
            }
            yo::StateLock::lock(self.process.as_ref())
        }
        fn held(&self) -> bool {
            yo::StateLock::held(self.process.as_ref())
        }
        fn unlock(&self, saved: bool) {
            self.unlocks.fetch_add(1, Ordering::Relaxed);
            yo::StateLock::unlock(self.process.as_ref(), saved);
        }
    }

    let hub = TestHub::start();
    let disk = Disk::new();
    let lock =
        Arc::new(Retry { process: Process::new(&disk), refused: AtomicBool::new(false), unlocks: AtomicUsize::new(0) });
    let a = YoClient::register_username_db(
        Arc::new(App(Http::new(hub.url()))),
        disk.db(),
        vec![7; 32],
        Some(lock.clone()),
        username(name_number()),
        None,
        None,
        None,
        None,
        0,
        String::new(),
        None,
    )
    .unwrap();
    lock.refused.store(true, Ordering::Relaxed);
    let (before, unlocks) = (disk.word(), lock.unlocks.load(Ordering::Relaxed));
    assert!(matches!(a.sync(0), Err(yo::YoError::Network { .. })));
    assert!(a.groups().unwrap().is_empty(), "reads need no turn");
    assert!(a.sessions_with("contact".into()).unwrap().is_empty());
    assert!(a.storage_saved_at().is_ok());
    assert_eq!(disk.word(), before);
    assert_eq!(lock.unlocks.load(Ordering::Relaxed), unlocks);
    lock.refused.store(false, Ordering::Relaxed);
    a.sync(0).unwrap();
    assert!(lock.unlocks.load(Ordering::Relaxed) > unlocks);
    assert!(!disk.is_held());
}

/// A turn taken back in the middle of a step (background time ran out): its write never lands, and the next step
/// starts again from the database, not from what the step did in memory.
#[test]
fn a_turn_taken_back_writes_nothing_and_the_next_step_starts_from_the_database() {
    use std::sync::atomic::{AtomicBool, Ordering};

    struct Revocable {
        process: Arc<Process>,
        revoked: AtomicBool,
    }
    impl yo::StateLock for Revocable {
        fn front(&self) -> bool {
            true
        }

        fn doing(&self, _: String) {}

        fn lock(&self) -> Result<(), yo::YoError> {
            yo::StateLock::lock(self.process.as_ref())
        }
        fn held(&self) -> bool {
            !self.revoked.load(Ordering::Relaxed) && yo::StateLock::held(self.process.as_ref())
        }
        fn unlock(&self, saved: bool) {
            yo::StateLock::unlock(self.process.as_ref(), saved);
        }
    }

    let hub = TestHub::start();
    let n = name_number();
    let disk = Disk::new();
    let lock = Arc::new(Revocable { process: Process::new(&disk), revoked: AtomicBool::new(false) });
    let a = YoClient::register_username_db(
        Arc::new(App(Http::new(hub.url()))),
        disk.db(),
        vec![7; 32],
        Some(lock.clone()),
        username(n),
        None,
        None,
        None,
        None,
        0,
        String::new(),
        None,
    )
    .unwrap();
    let b = client(&hub, &username(n + 1), "BOB", Disk::new());
    let before = disk.word();
    lock.revoked.store(true, Ordering::Relaxed);
    assert!(matches!(a.set_friend(b.user_id(), Some("BOB".into()), None), Err(yo::YoError::Save { .. })));
    assert_eq!(disk.word(), before, "nothing written");
    lock.revoked.store(false, Ordering::Relaxed);
    assert!(a.friends().is_empty(), "what the step did in memory is gone: the database's state again");
    a.set_friend(b.user_id(), Some("BOB".into()), None).unwrap();
    assert_eq!(a.friends().len(), 1);
    assert_ne!(disk.word(), before);
}

#[test]
fn roundtrip_binding_serializes_runs_and_leaves_no_contact_or_app_event() {
    use std::time::{Duration, Instant};
    let hub = TestHub::start();
    let a = client(&hub, "PROBER", "", Disk::new());
    a.set_trust_roots(vec![yo_tests::trust_root().to_vec()]).unwrap();
    a.set_requests_open(false).unwrap();
    let mut ping = yo_tests::register(Http::new(hub.url()), "PING", None);
    let probing = a.clone();
    let worker = std::thread::spawn(move || probing.round_trip_probe("PING".into(), 3000));
    let began = Instant::now();
    let (user, token) = loop {
        ping.sync(0).unwrap();
        if let Some(request) = ping.take_probe_requests().pop() {
            break request;
        }
        assert!(began.elapsed() < Duration::from_secs(3));
        std::thread::sleep(Duration::from_millis(5));
    };
    assert!(matches!(a.round_trip_probe("PING".into(), 3000), Err(yo::YoError::State)));
    ping.echo_probe(&user, token).unwrap();
    assert!(worker.join().unwrap().unwrap().is_some());
    assert!(a.contacts().is_empty());
    assert!(a.friends().is_empty());
    assert!(a.sync(0).unwrap().is_empty());
}

/// Status measures every second while the app's inbox listener long-polls on the same client (Inbox.listen): the
/// answer counts whoever of the two fetches it, so a probe is never "No answer" because the listener took its reply.
#[test]
fn roundtrip_answers_while_the_app_listens() {
    use std::sync::atomic::{AtomicBool, Ordering};
    use std::time::{Duration, Instant};
    let hub = TestHub::start();
    let a = client(&hub, "PROBER", "", Disk::new());
    a.set_trust_roots(vec![yo_tests::trust_root().to_vec()]).unwrap();
    a.set_requests_open(false).unwrap();
    let mut ping = yo_tests::register(Http::new(hub.url()), "PING", None);
    let stop = Arc::new(AtomicBool::new(false));
    let (listening, stopped) = (a.clone(), stop.clone());
    let listener = std::thread::spawn(move || {
        while !stopped.load(Ordering::Relaxed) {
            let events = listening.sync(5).unwrap();
            assert!(events.is_empty(), "a probe's reply is no app event: {} events", events.len());
        }
    });
    let (answering, stopped) = (stop.clone(), stop.clone());
    let responder = std::thread::spawn(move || {
        while !answering.load(Ordering::Relaxed) {
            ping.sync(1).unwrap();
            for (user, token) in ping.take_probe_requests() {
                ping.echo_probe(&user, token).unwrap();
            }
        }
    });
    let mut took = Vec::new();
    for _ in 0..8 {
        std::thread::sleep(Duration::from_millis(300));
        let began = Instant::now();
        let ms = a.round_trip_probe("PING".into(), 10_000).unwrap();
        took.push((ms, began.elapsed()));
    }
    stopped.store(true, Ordering::Relaxed);
    listener.join().unwrap();
    responder.join().unwrap();
    eprintln!("probes while listening: {took:?}");
    assert!(took.iter().all(|(ms, elapsed)| ms.is_some() && *elapsed < Duration::from_secs(3)), "{took:?}");
}

/// The app's transport, on which a probe's own fetch (three seconds) comes back long after the listener's.
struct ListenerFirst(App);

impl HttpTransport for ListenerFirst {
    fn opened(&self, _: String, _: String, _: u16) {}

    fn request(&self, method: String, path: String, headers: Vec<yo::Header>, body: Vec<u8>) -> HttpResult {
        let own = path.contains("wait=3");
        let answer = self.0.request(method, path, headers, body);
        if own {
            std::thread::sleep(std::time::Duration::from_millis(1500));
        }
        answer
    }
}

/// A turn whose step on the listener's thread ends slowly, as a save on a phone's disk does.
struct SlowSave(Arc<Process>);

impl yo::StateLock for SlowSave {
    fn front(&self) -> bool {
        true
    }

    fn doing(&self, _: String) {}

    fn lock(&self) -> Result<(), yo::YoError> {
        yo::StateLock::lock(self.0.as_ref())
    }

    fn held(&self) -> bool {
        yo::StateLock::held(self.0.as_ref())
    }

    fn unlock(&self, saved: bool) {
        if saved && std::thread::current().name() == Some("listening") {
            std::thread::sleep(std::time::Duration::from_millis(600));
        }
        yo::StateLock::unlock(self.0.as_ref(), saved);
    }
}

/// The listener's fetch had the probe's reply and opened it: the round trip is over then, not once that step has
/// saved and given its turn back.
#[test]
fn roundtrip_ends_as_the_reply_is_opened_not_after_the_listener_s_save() {
    use std::time::{Duration, Instant};
    let hub = TestHub::start();
    let disk = Disk::new();
    let a = YoClient::register_username_db(
        Arc::new(ListenerFirst(App(Http::new(hub.url())))),
        disk.db(),
        vec![7; 32],
        Some(Arc::new(SlowSave(Process::new(&disk)))),
        username(name_number()),
        None,
        None,
        None,
        None,
        0,
        String::new(),
        None,
    )
    .unwrap();
    a.set_trust_roots(vec![yo_tests::trust_root().to_vec()]).unwrap();
    let mut ping = yo_tests::register(Http::new(hub.url()), "PING", None);
    let stop = Arc::new(AtomicBool::new(false));
    let (listening, stopped) = (a.clone(), stop.clone());
    let listener = std::thread::Builder::new()
        .name("listening".into())
        .spawn(move || {
            while !stopped.load(Ordering::Relaxed) {
                listening.sync(5).unwrap();
            }
        })
        .unwrap();
    let answering = stop.clone();
    let responder = std::thread::spawn(move || {
        while !answering.load(Ordering::Relaxed) {
            ping.sync(1).unwrap();
            for (user, token) in ping.take_probe_requests() {
                ping.echo_probe(&user, token).unwrap();
            }
        }
    });
    let mut took = Vec::new();
    // The first makes the session; the later ones are a reply each.
    for _ in 0..4 {
        std::thread::sleep(Duration::from_millis(1500));
        let began = Instant::now();
        assert!(a.round_trip_probe("PING".into(), 3000).unwrap().is_some());
        took.push(began.elapsed());
    }
    stop.store(true, Ordering::Relaxed);
    listener.join().unwrap();
    responder.join().unwrap();
    eprintln!("probes beside a slow save: {took:?}");
    assert!(took[1..].iter().all(|took| *took < Duration::from_millis(500)), "{took:?}");
}

/// The app's transport, noting the acknowledgements the probe's own thread waits for.
struct ProbeAcks(App, Arc<std::sync::atomic::AtomicUsize>);

impl HttpTransport for ProbeAcks {
    fn opened(&self, _: String, _: String, _: u16) {}

    fn request(&self, method: String, path: String, headers: Vec<yo::Header>, body: Vec<u8>) -> HttpResult {
        if path == oyip::net::api::INBOX_ACK && std::thread::current().name() == Some("probing") {
            self.1.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        }
        self.0.request(method, path, headers, body)
    }
}

/// A Yo that comes during a round trip wakes the probe's poll too. The probe asks again at once and never waits for the
/// hub's answer to an acknowledgement (~270 ms on the live mesh), which held the client and the turn as well, so that
/// the listener could not open the reply either. The Yo is there once.
#[test]
fn roundtrip_waits_for_no_acknowledgement_when_a_yo_comes_meanwhile() {
    use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
    let hub = TestHub::start();
    let (disk, acks, n) = (Disk::new(), Arc::new(AtomicUsize::new(0)), name_number());
    let a = YoClient::register_username_db(
        Arc::new(ProbeAcks(App(Http::new(hub.url())), acks.clone())),
        disk.db(),
        vec![7; 32],
        Some(Process::new(&disk)),
        username(n),
        None,
        None,
        None,
        None,
        0,
        String::new(),
        None,
    )
    .unwrap();
    a.set_trust_roots(vec![yo_tests::trust_root().to_vec()]).unwrap();
    let bob = client(&hub, &username(n + 1), "BOB", Disk::new());
    let mut ping = yo_tests::register(Http::new(hub.url()), "PING", None);
    let (stop, got) = (Arc::new(AtomicBool::new(false)), Arc::new(Mutex::new(Vec::new())));
    let (listening, stopped, heard) = (a.clone(), stop.clone(), got.clone());
    let listener = std::thread::spawn(move || {
        while !stopped.load(Ordering::Relaxed) {
            let events = listening.sync(1).unwrap();
            heard.lock().unwrap().extend(events);
        }
    });
    const PROBES: usize = 4;
    let (bobs, to) = (bob.clone(), username(n));
    let responder = std::thread::spawn(move || {
        let mut answered = 0;
        while answered < PROBES {
            ping.sync(1).unwrap();
            for (user, token) in ping.take_probe_requests() {
                bobs.send_yo(to.clone()).unwrap();
                std::thread::sleep(std::time::Duration::from_millis(150)); // the Yo wakes the polls first
                ping.echo_probe(&user, token).unwrap();
                answered += 1;
            }
        }
    });
    let probing = std::thread::Builder::new().name("probing".into()).spawn({
        let (a, acks) = (a.clone(), acks.clone());
        move || {
            (0..PROBES)
                .map(|_| {
                    // Before the clock starts it may.
                    std::thread::sleep(std::time::Duration::from_millis(500));
                    let before = acks.load(Ordering::Relaxed);
                    assert!(a.round_trip_probe("PING".into(), 5000).unwrap().is_some());
                    acks.load(Ordering::Relaxed) - before
                })
                .sum::<usize>()
        }
    });
    let waited = probing.unwrap().join().unwrap();
    responder.join().unwrap();
    stop.store(true, Ordering::Relaxed);
    listener.join().unwrap();
    let mut events = std::mem::take(&mut *got.lock().unwrap());
    events.extend(drain(&a));
    assert_eq!(yos(&events, &bob.user_id()), PROBES, "each Yo once");
    assert_eq!(waited, 0, "the probe waited for an acknowledgement");
}

#[test]
fn the_app_layer_reads_and_marks_support_replies() {
    let config =
        oy_hub::config::Config { admin_token: Some("test-token".into()), ..oy_hub::config::Config::for_tests() };
    let hub = TestHub::start_with(config, "127.0.0.1:0");
    // Help goes by the install id, without an account (spec 4).
    // Only once the hub is named, as the apps do; the test's `Http` wraps it (no key of this hub is pinned).
    yo::use_hub(hub.url().to_owned(), false);
    let app = Arc::new(App(Http::new(hub.url())));
    let install = yo_core::help::new_install_id();
    assert!(yo::help_thread(app.clone(), install.clone()).unwrap().messages.is_empty());
    yo::help_send(app.clone(), install.clone(), "hello 🎨".into(), "1".into()).unwrap();
    let http = reqwest::blocking::Client::new();
    let threads: serde_json::Value = http
        .get(format!("{}/v1/admin/messages", hub.url()))
        .header("yo-admin-token", "test-token")
        .send()
        .unwrap()
        .json()
        .unwrap();
    assert_eq!(threads[0]["install"], install.as_str());
    assert_eq!(
        http.post(format!("{}/v1/admin/messages/{install}", hub.url()))
            .header("yo-admin-token", "test-token")
            .body("Hello from the team")
            .send()
            .unwrap()
            .status(),
        204
    );
    let thread = yo::help_thread(app.clone(), install.clone()).unwrap();
    assert_eq!(thread.unread, 1);
    assert_eq!(thread.messages.len(), 2);
    assert!(!thread.messages[0].from_team);
    assert!(thread.messages[1].from_team);
    assert_eq!(thread.messages[0].text, "hello 🎨");
    yo::help_read(app.clone(), install.clone(), thread.messages[1].id).unwrap();
    assert_eq!(yo::help_thread(app, install).unwrap().unread, 0);
}

#[test]
fn warm_app_send_is_one_request_without_an_active_inbox_poll() {
    let hub = TestHub::start();
    let http = Http::new(hub.url());
    let a = register_on(
        Arc::new(App(http.clone())),
        Disk::new(),
        vec![7; 32],
        "ALICE".into(),
        None,
        None,
        None,
        0,
        String::new(),
    )
    .unwrap();
    let mut b = yo_tests::register(Http::new(hub.url()), "BOB", None);
    a.send_yo("BOB").unwrap();
    b.sync(0).unwrap();
    b.send_yo(&a.user_id()).unwrap();
    a.sync(0).unwrap(); // leave acknowledgements and housekeeping pending
    http.sent.lock().unwrap().clear();
    a.send_yo(b.user_id().to_owned()).unwrap();
    let sent = http.sent.lock().unwrap();
    assert_eq!(sent.len(), 1, "no catch-up, lookup, ack or prekey refill on send");
    assert_eq!(sent[0].0, "POST");
    assert_eq!(sent[0].1, oyip::net::api::deliver_path(&yo_tests::user_id(b.user_id())));
}

/// The app's transport losing the hub's answer to a registration (the hub took it) and every request after it, until
/// the network is back.
struct LostAnswer {
    app: App,
    down: std::sync::atomic::AtomicBool,
}

impl HttpTransport for LostAnswer {
    fn opened(&self, _: String, _: String, _: u16) {}

    fn request(&self, method: String, path: String, headers: Vec<yo::Header>, body: Vec<u8>) -> HttpResult {
        let lost = || HttpResult { status: 0, body: Vec::new(), error: Some("offline".into()), headers: Vec::new() };
        if !self.down.load(std::sync::atomic::Ordering::Relaxed) {
            return self.app.request(method, path, headers, body);
        }
        if path == oyip::net::api::REGISTER {
            self.app.request(method, path, headers, body);
        }
        lost()
    }
}

/// Yos made without a network, and another device takes the account: the first one can say how many nobody has. One to a
/// group is one, whatever its members, and one that reached a member is none.
#[test]
fn a_replaced_device_knows_how_many_of_its_yos_nobody_has() {
    let hub = TestHub::start();
    let n = name_number();
    let name = username(n);
    let way = Arc::new(LostAnswer { app: App(Http::new(hub.url())), down: false.into() });
    let disk = Disk::new();
    let register = |to: Arc<dyn HttpTransport>, account: Option<Vec<u8>>| {
        let disk = if account.is_none() { disk.clone() } else { Disk::new() };
        register_on(to, disk, vec![7; 32], name.clone(), account, None, None, 0, String::new()).unwrap()
    };
    let a = register(way.clone(), None);
    let others: Vec<_> = (1..=2).map(|i| client(&hub, &username(n + i), "MEMBER", Disk::new())).collect();
    for one in &others {
        a.send_yo(one.user_id()).unwrap();
        one.sync(0).unwrap();
        one.accept(a.user_id()).unwrap();
    }
    let group = a.create_group("Crowd".into(), others.iter().map(|c| c.user_id()).collect()).unwrap().id;
    a.sync(0).unwrap();
    a.maintenance().unwrap();
    assert_eq!((a.waiting_unheld(), a.unsent_yos()), (0, 0));

    way.down.store(true, std::sync::atomic::Ordering::Relaxed);
    for _ in 0..2 {
        a.send_yo(others[0].user_id()).unwrap();
    }
    assert_eq!(a.unsent_yos(), 2);
    a.send(yo::SendTarget::Group { id: group }, yo::MessageKind::Yo).unwrap();
    assert_eq!((a.waiting_unheld(), a.unsent_yos()), (4, 3), "an envelope for each member, one Yo");
    register(Arc::new(App(Http::new(hub.url()))), Some(a.account_secret()));
    way.down.store(false, std::sync::atomic::Ordering::Relaxed);
    // Started anew: when the hub last answered, nobody knows.
    let a = reopen(way, disk, vec![7; 32]).unwrap();
    a.wait_for_hub(std::time::Duration::from_secs(30));
    assert!(matches!(a.sync(0), Err(yo::YoError::Replaced)));
    assert_eq!(a.unsent_yos(), 3, "none of them went meanwhile");
    assert!(others.iter().all(|one| yos(&drain(one), &a.user_id()) == 0));
}

/// The hub as a phone back from a gap finds it: what it says to the first inbox request, how far away it is, and what
/// was asked of it since `back`.
struct Return {
    app: App,
    down: AtomicBool,
    first: Mutex<Option<&'static str>>,
    trip_ms: AtomicI64,
    lines: [Mutex<bool>; 2],
    back: Mutex<std::time::Instant>,
    inbox: AtomicI64,
    went: Mutex<Vec<std::time::Duration>>,
    /// When the hub first told an inbox request that another device has the account.
    gone: Mutex<Option<std::time::Instant>>,
    /// What this device asks and says of its own keys fails.
    fails_keys: AtomicBool,
    /// A delivery stands still as long as this is set, and then breaks off; how many did.
    holds: AtomicBool,
    held: AtomicI64,
}

impl Return {
    fn new(hub: &TestHub) -> Arc<Return> {
        Arc::new(Return {
            app: App(Http::new(hub.url())),
            down: false.into(),
            first: Mutex::new(None),
            trip_ms: 0.into(),
            lines: Default::default(),
            back: Mutex::new(std::time::Instant::now()),
            inbox: 0.into(),
            went: Mutex::default(),
            gone: Mutex::new(None),
            fails_keys: false.into(),
            holds: false.into(),
            held: 0.into(),
        })
    }

    fn back(&self, first: Option<&'static str>, trip_ms: i64) {
        *self.first.lock().unwrap() = first;
        self.trip_ms.store(trip_ms, Ordering::Relaxed);
        self.lines.iter().for_each(|line| *line.lock().unwrap() = false);
        self.went.lock().unwrap().clear();
        self.inbox.store(0, Ordering::Relaxed);
        *self.back.lock().unwrap() = std::time::Instant::now();
        self.down.store(false, Ordering::Relaxed);
    }
}

impl HttpTransport for Return {
    fn opened(&self, _: String, _: String, _: u16) {}

    fn request(&self, method: String, path: String, headers: Vec<yo::Header>, body: Vec<u8>) -> HttpResult {
        use std::time::Duration;
        let says = |status, error: Option<&str>| HttpResult {
            status,
            body: Vec::new(),
            error: error.map(str::to_owned),
            headers: Vec::new(),
        };
        if self.down.load(Ordering::Relaxed) {
            return says(0, Some("offline"));
        }
        if self.fails_keys.load(Ordering::SeqCst) && !path.starts_with(oyip::net::api::INBOX) {
            return says(503, None);
        }
        let inbox = method == "GET" && path.starts_with(oyip::net::api::INBOX);
        if inbox {
            self.inbox.fetch_add(1, Ordering::Relaxed);
            let first = self.first.lock().unwrap().take();
            match first {
                Some("silent") => {
                    std::thread::sleep(Duration::from_secs(20));
                    return says(0, Some("timeout"));
                }
                Some("broken") => return says(0, Some("reset")),
                // Answered now, and here only after a later one said "replaced".
                Some("late") => {
                    let answer = self.app.request(method, path, headers, body);
                    self.gone.lock().unwrap().take();
                    // Later than a step tries to note it.
                    while self.gone.lock().unwrap().is_none_or(|at| at.elapsed().as_millis() < 1400) {
                        std::thread::sleep(Duration::from_millis(1));
                    }
                    return answer;
                }
                Some(status) => {
                    if status == "410" {
                        self.gone.lock().unwrap().get_or_insert_with(std::time::Instant::now);
                    }
                    return says(status.parse().unwrap(), None);
                }
                None => {}
            }
        }
        // A line of its own for what is signed and what is not, each opened first (TCP, TLS 1.3).
        let sends = method == "POST" && path.starts_with(oyip::net::api::INBOX) && path != oyip::net::api::INBOX_ACK;
        if sends && self.holds.load(Ordering::SeqCst) {
            self.held.fetch_add(1, Ordering::SeqCst);
            let began = std::time::Instant::now();
            while self.holds.load(Ordering::SeqCst) && began.elapsed().as_secs() < 10 {
                std::thread::sleep(Duration::from_millis(1));
            }
            return says(0, Some("reset"));
        }
        let trip = Duration::from_millis(self.trip_ms.load(Ordering::Relaxed) as u64);
        {
            let mut open = self.lines[usize::from(sends)].lock().unwrap();
            if !std::mem::replace(&mut *open, true) {
                std::thread::sleep(2 * trip);
            }
        }
        std::thread::sleep(trip);
        let answer = self.app.request(method, path, headers, body);
        if inbox && answer.status == 410 {
            self.gone.lock().unwrap().get_or_insert_with(std::time::Instant::now);
        }
        if sends && answer.status < 300 {
            self.went.lock().unwrap().push(self.back.lock().unwrap().elapsed());
        }
        answer
    }
}

/// `friends` new friends of an account whose way to the hub is a `Return`, then one Yo to each without a network.
fn back_with_yos(hub: &TestHub, friends: u64, anew: bool) -> (Arc<YoClient>, Arc<Return>, Vec<Arc<YoClient>>) {
    let (a, way, friends, _) = back_with_yos_on(hub, friends, anew);
    (a, way, friends)
}

type Back = (Arc<YoClient>, Arc<Return>, Vec<Arc<YoClient>>, Arc<Disk>);

/// `back_with_yos`, and what the account's phone saves to.
fn back_with_yos_on(hub: &TestHub, friends: u64, anew: bool) -> Back {
    let n = name_number();
    let (way, disk) = (Return::new(hub), Disk::new());
    let register = |to| register_on(to, disk.clone(), vec![7; 32], username(n), None, None, None, 0, String::new());
    let mut a = register(way.clone()).unwrap();
    let friends: Vec<_> = (1..=friends).map(|i| client(hub, &username(n + i), "FRIEND", Disk::new())).collect();
    for one in &friends {
        a.send_yo(one.user_id()).unwrap();
        one.sync(0).unwrap();
        one.accept(a.user_id()).unwrap();
        one.maintenance().unwrap();
        drain(one);
    }
    drain(&a);
    a.maintenance().unwrap();
    way.down.store(true, Ordering::Relaxed);
    for one in &friends {
        a.send_yo(one.user_id()).unwrap();
    }
    if anew {
        a = reopen(way.clone(), disk.clone(), vec![7; 32]).unwrap();
    }
    (a, way, friends, disk)
}

/// Asked before what waited goes, a hub that says nothing, breaks off or has no time holds no Yo back: each goes with
/// that very step, once, whichever step it is.
#[test]
fn only_a_clear_replaced_holds_back_what_waited() {
    let hub = TestHub::start();
    for first in ["silent", "broken", "429", "500", "503", "401"] {
        for step in ["deliver", "sync", "maintenance"] {
            let (a, way, friends) = back_with_yos(&hub, 2, true);
            way.back(Some(first), 0);
            let began = std::time::Instant::now();
            // What the inbox said may be told; the Yos went all the same.
            _ = match step {
                "deliver" => a.deliver(),
                "sync" => a.sync(0),
                _ => a.maintenance(),
            };
            let took = began.elapsed();
            assert_eq!(a.waiting_unheld(), 0, "{first}, {step}: some wait on");
            assert_eq!(a.unsent_yos(), 0, "{first}, {step}");
            assert!(took.as_secs() < 3, "{first}, {step}: held for {took:?}");
            _ = a.sync(0);
            for one in &friends {
                assert_eq!(yos(&drain(one), &a.user_id()), 1, "{first}, {step}: once");
            }
        }
    }
}

/// A Yo no other process sends.
struct Always;

impl yo::OneSend for Always {
    fn take(&self) -> bool {
        true
    }
    fn put_back(&self) {}
    fn queued(&self) {}
}

/// Whatever is done first after a long time away, what waited stays with a device that was replaced: a new Yo, a photo, an
/// accepted request, a block taken back or a chat looked at would each have taken it along.
#[test]
fn no_first_step_takes_along_what_waited_on_a_replaced_device() {
    let hub = TestHub::start();
    for step in ["yo", "once", "photo", "accept", "unblock", "seen", "deliver", "sync", "maintenance"] {
        let (a, way, friends) = back_with_yos(&hub, 2, true);
        way.back(None, 0);
        a.wait_for_hub(std::time::Duration::from_secs(30));
        let name = a.username().unwrap();
        let new: Arc<dyn HttpTransport> = Arc::new(App(Http::new(hub.url())));
        register_on(new, Disk::new(), vec![7; 32], name, Some(a.account_secret()), None, None, 0, String::new())
            .unwrap();
        let friend = friends[0].user_id();
        let to = yo::SendTarget::Contact { id: friend.clone() };
        // Refused or not: what counts is what went.
        match step {
            "yo" => _ = a.send_yo(friend),
            "once" => _ = a.send_once(to, yo::MessageKind::Yo, Arc::new(Always)),
            "photo" => {
                let sealed = yo::seal_media(vec![1; 100], 1, 1).unwrap();
                _ = a.upload_media_to(to, sealed.media, sealed.ciphertext);
            }
            "accept" => _ = a.accept(friend),
            "unblock" => _ = a.set_blocked(friend, false),
            "seen" => _ = a.mark_seen(vec![friend]),
            "deliver" => _ = a.deliver(),
            "sync" => _ = a.sync(0),
            _ => _ = a.maintenance(),
        }
        assert_eq!(a.unsent_yos(), 2, "{step}: some went");
        assert!(friends.iter().all(|one| yos(&drain(one), &a.user_id()) == 0), "{step}");
    }
}

/// The turn on a `Disk` that another process has as the hub says "replaced", for longer than a step tries again.
struct TakenAtGone {
    process: Arc<Process>,
    way: Arc<Return>,
    refused: AtomicBool,
}

impl yo::StateLock for TakenAtGone {
    fn front(&self) -> bool {
        true
    }

    fn doing(&self, _: String) {}

    fn lock(&self) -> Result<(), yo::YoError> {
        if self.way.gone.lock().unwrap().is_some_and(|at| at.elapsed().as_millis() < 1500) {
            self.refused.store(true, Ordering::SeqCst);
            return Err(yo::YoError::State);
        }
        yo::StateLock::lock(self.process.as_ref())
    }

    fn held(&self) -> bool {
        yo::StateLock::held(self.process.as_ref())
    }

    fn unlock(&self, saved: bool) {
        yo::StateLock::unlock(self.process.as_ref(), saved);
    }
}

fn reopen_with(way: Arc<Return>, disk: &Arc<Disk>, lock: Arc<dyn yo::StateLock>) -> Arc<YoClient> {
    YoClient::open_db(way, disk.db(), vec![7; 32], false, Some(lock)).unwrap()
}

/// "Replaced" that could not be noted, and then the hub gives out the inbox all the same: sending goes on at once, also
/// what waited.
#[test]
fn replaced_not_noted_ends_with_the_next_inbox() {
    let hub = TestHub::start();
    for step in ["deliver", "sync"] {
        let (a, way, friends, disk) = back_with_yos_on(&hub, 2, true);
        drop(a);
        let lock = Arc::new(TakenAtGone { process: Process::new(&disk), way: way.clone(), refused: false.into() });
        let a = reopen_with(way.clone(), &disk, lock.clone());
        way.back(Some("410"), 0);
        a.wait_for_hub(std::time::Duration::from_secs(30));
        assert!(matches!(a.send_yo(friends[0].user_id()), Err(yo::YoError::Replaced)), "{step}");
        assert!(lock.refused.load(Ordering::SeqCst), "{step}: it was noted");
        _ = if step == "deliver" { a.deliver().unwrap() } else { a.sync(0).unwrap() };
        assert_eq!(a.unsent_yos(), 0, "{step}");
        a.send_yo(friends[0].user_id()).unwrap();
        assert_eq!(yos(&drain(&friends[0]), &a.user_id()), 2, "{step}");
        assert_eq!(yos(&drain(&friends[1]), &a.user_id()), 1, "{step}");
    }
}

/// The answer to a look at the inbox from before "replaced" comes after it: it takes nothing back.
#[test]
fn an_older_inbox_takes_no_replaced_back() {
    let hub = TestHub::start();
    let (a, way, friends, disk) = back_with_yos_on(&hub, 1, true);
    way.back(None, 0);
    a.sync(0).unwrap();
    drain(&friends[0]);
    let (name, secret, friend) = (a.username().unwrap(), a.account_secret(), friends[0].user_id());
    drop(a);
    let lock = Arc::new(TakenAtGone { process: Process::new(&disk), way: way.clone(), refused: false.into() });
    let a = reopen_with(way.clone(), &disk, lock.clone());
    a.wait_for_hub(std::time::Duration::from_secs(30));
    way.back(Some("late"), 0);
    std::thread::scope(|scope| {
        let look = scope.spawn(|| a.sync(0));
        Between::until(|| way.inbox.load(Ordering::SeqCst) == 1);
        std::thread::sleep(std::time::Duration::from_millis(300));
        way.down.store(true, Ordering::SeqCst);
        a.send_yo(friend.clone()).unwrap();
        assert_eq!(a.unsent_yos(), 1);
        let new: Arc<dyn HttpTransport> = Arc::new(App(Http::new(hub.url())));
        register_on(new, Disk::new(), vec![7; 32], name, Some(secret), None, None, 0, String::new()).unwrap();
        way.down.store(false, Ordering::SeqCst);
        assert!(matches!(a.send_yo(friend.clone()), Err(yo::YoError::Replaced)));
        assert!(lock.refused.load(Ordering::SeqCst), "it was noted");
        _ = look.join().unwrap();
    });
    assert!(matches!(a.send_yo(friend), Err(yo::YoError::Replaced)), "taken back");
    assert_eq!(a.unsent_yos(), 1);
    assert_eq!(yos(&drain(&friends[0]), &a.user_id()), 0);
}

/// The hub's "replaced" holds with the call that heard it, also where the state could not take it in: nothing goes,
/// nothing is said to have gone, and the next look at the inbox takes it in.
#[test]
fn replaced_holds_also_where_it_could_not_be_noted() {
    let hub = TestHub::start();
    for step in ["yo", "once", "photo", "group", "accept", "unblock", "seen", "deliver", "sync", "maintenance"] {
        let (a, way, friends, disk) = back_with_yos_on(&hub, 2, true);
        let (name, secret) = (a.username().unwrap(), a.account_secret());
        drop(a);
        let lock = Arc::new(TakenAtGone { process: Process::new(&disk), way: way.clone(), refused: false.into() });
        let a = reopen_with(way.clone(), &disk, lock.clone());
        way.back(None, 0);
        a.wait_for_hub(std::time::Duration::from_secs(30));
        let new: Arc<dyn HttpTransport> = Arc::new(App(Http::new(hub.url())));
        register_on(new, Disk::new(), vec![7; 32], name, Some(secret), None, None, 0, String::new()).unwrap();
        let friend = friends[0].user_id();
        let to = yo::SendTarget::Contact { id: friend.clone() };
        let said = match step {
            "yo" => a.send_yo(friend).map(|_| ()),
            "once" => a.send_once(to, yo::MessageKind::Yo, Arc::new(Always)).map(|_| ()),
            "photo" => {
                let sealed = yo::seal_media(vec![1; 100], 1, 1).unwrap();
                a.upload_media_to(to, sealed.media, sealed.ciphertext).map(|_| ())
            }
            "group" => a.create_group("Crowd".into(), friends.iter().map(|f| f.user_id()).collect()).map(|_| ()),
            "accept" => a.accept(friend).map(|_| ()),
            "unblock" => a.set_blocked(friend, false),
            "seen" => a.mark_seen(vec![friend]),
            "deliver" => a.deliver().map(|_| ()),
            "sync" => a.sync(0).map(|_| ()),
            _ => a.maintenance().map(|_| ()),
        };
        assert!(friends.iter().all(|one| yos(&drain(one), &a.user_id()) == 0), "{step}: some went");
        assert_eq!(a.unsent_yos(), 2, "{step}");
        // The hub starts anew, or there is none: neither takes it back, and nobody is told that it went.
        for first in ["503", "broken"] {
            *way.first.lock().unwrap() = Some(first);
            assert!(
                step == "seen" || matches!(a.send_yo(friends[1].user_id()), Err(yo::YoError::Replaced)),
                "{step}, {first}"
            );
            assert_eq!(a.unsent_yos(), 2, "{step}, {first}");
        }
        // Nor does making a group take it along, its first question unanswered.
        *way.first.lock().unwrap() = Some("503");
        way.fails_keys.store(true, Ordering::SeqCst);
        if step != "seen" {
            _ = a.create_group("Crowd".into(), friends.iter().map(|f| f.user_id()).collect());
        }
        way.fails_keys.store(false, Ordering::SeqCst);
        *way.first.lock().unwrap() = None;
        assert_eq!(a.unsent_yos(), 2, "{step}, a group");
        assert!(step == "seen" || lock.refused.load(Ordering::SeqCst), "{step}: it was noted");
        if !matches!(step, "accept" | "seen" | "maintenance") {
            assert!(matches!(said, Err(yo::YoError::Replaced)), "{step}: {said:?}");
        }
        assert!(matches!(a.sync(0), Err(yo::YoError::Replaced)), "{step}");
        assert!(matches!(a.send_yo(friends[1].user_id()), Err(yo::YoError::Replaced)), "{step}: noted by now");
        assert_eq!(a.unsent_yos(), 2, "{step}: afterwards");
        assert!(friends.iter().all(|one| yos(&drain(one), &a.user_id()) == 0), "{step}: went afterwards");
    }
}

/// The turn on a `Disk`, one step taking what waits (thread "takes") as another looks whether something does (thread
/// "looks"): each pauses until the other is where it would slip through, or for two seconds.
struct Between {
    process: Arc<Process>,
    way: Arc<Return>,
    taken: AtomicBool,
    looked: AtomicBool,
    /// "takes" stops before its so many-th turn from now until another one's delivery has failed (`Return::holds`).
    stops: AtomicI64,
    failed: AtomicBool,
}

impl Between {
    fn new(disk: &Arc<Disk>, way: &Arc<Return>) -> Arc<Self> {
        Arc::new(Between {
            process: Process::new(disk),
            way: way.clone(),
            taken: false.into(),
            looked: false.into(),
            stops: 0.into(),
            failed: false.into(),
        })
    }

    fn is(thread: &str) -> bool {
        std::thread::current().name() == Some(thread)
    }

    fn until(so: impl Fn() -> bool) {
        let began = std::time::Instant::now();
        while !so() && began.elapsed().as_secs() < 2 {
            std::thread::sleep(std::time::Duration::from_millis(1));
        }
    }
}

impl yo::StateLock for Between {
    fn front(&self) -> bool {
        true
    }

    fn doing(&self, _: String) {}

    fn lock(&self) -> Result<(), yo::YoError> {
        if Self::is("takes") && self.stops.fetch_sub(1, Ordering::SeqCst) == 1 {
            self.way.holds.store(false, Ordering::SeqCst);
            Self::until(|| self.failed.load(Ordering::SeqCst));
        }
        // It looked, and goes on to send once the first has put back what it took and asks the hub.
        if Self::is("looks") && !self.looked.swap(true, Ordering::SeqCst) {
            Self::until(|| self.way.inbox.load(Ordering::SeqCst) > 0);
        }
        yo::StateLock::lock(self.process.as_ref())
    }

    fn held(&self) -> bool {
        yo::StateLock::held(self.process.as_ref())
    }

    fn unlock(&self, saved: bool) {
        yo::StateLock::unlock(self.process.as_ref(), saved);
        // Taken, not asked about yet: saved, or in the turn it stopped before.
        let took = saved || self.stops.load(Ordering::SeqCst) == 0;
        if took && Self::is("takes") && !self.taken.swap(true, Ordering::SeqCst) {
            Self::until(|| self.looked.load(Ordering::SeqCst));
        }
    }
}

/// What one step just took to send still counts as waiting for another that looks right then: it asks too, and nothing
/// goes from a device that was replaced.
#[test]
fn what_another_step_just_took_still_waits() {
    let hub = TestHub::start();
    for step in ["deliver", "maintenance", "sync", "yo"] {
        let (a, way, friends, disk) = back_with_yos_on(&hub, 2, true);
        let (name, secret) = (a.username().unwrap(), a.account_secret());
        drop(a);
        let lock = Between::new(&disk, &way);
        let a = reopen_with(way.clone(), &disk, lock.clone());
        // The hub far enough away that the second goes on while the first still waits for its answer.
        way.back(None, 300);
        a.wait_for_hub(std::time::Duration::from_secs(30));
        let new: Arc<dyn HttpTransport> = Arc::new(App(Http::new(hub.url())));
        register_on(new, Disk::new(), vec![7; 32], name, Some(secret), None, None, 0, String::new()).unwrap();
        std::thread::scope(|scope| {
            let named = |name: &str| std::thread::Builder::new().name(name.into());
            named("takes").spawn_scoped(scope, || _ = a.sync(0)).unwrap();
            Between::until(|| lock.taken.load(Ordering::SeqCst));
            let looks = || match step {
                "deliver" => _ = a.deliver(),
                "maintenance" => _ = a.maintenance(),
                "sync" => _ = a.sync(0),
                _ => _ = a.send_yo(friends[0].user_id()),
            };
            named("looks").spawn_scoped(scope, looks).unwrap();
        });
        assert!(friends.iter().all(|one| yos(&drain(one), &a.user_id()) == 0), "{step}: some went");
        assert_eq!(a.unsent_yos(), 2, "{step}");
        assert!(matches!(a.sync(0), Err(yo::YoError::Replaced)), "{step}");
    }
}

/// The same where the Yo was on its way as the step that takes it looked: after a long time away one sends it (its
/// question had no answer) and fails, and the other, wherever it was by then, takes it.
#[test]
fn what_was_on_its_way_as_a_step_looked_still_waits() {
    let hub = TestHub::start();
    for stops in 1..=4 {
        let (a, way, friends, disk) = back_with_yos_on(&hub, 1, true);
        let (name, secret) = (a.username().unwrap(), a.account_secret());
        drop(a);
        let lock = Between::new(&disk, &way);
        let a = reopen_with(way.clone(), &disk, lock.clone());
        way.back(Some("broken"), 300);
        way.holds.store(true, Ordering::SeqCst);
        a.wait_for_hub(std::time::Duration::from_secs(30));
        let new: Arc<dyn HttpTransport> = Arc::new(App(Http::new(hub.url())));
        register_on(new, Disk::new(), vec![7; 32], name, Some(secret), None, None, 0, String::new()).unwrap();
        std::thread::scope(|scope| {
            let named = |name: &str| std::thread::Builder::new().name(name.into());
            scope.spawn(|| {
                _ = a.deliver();
                lock.failed.store(true, Ordering::SeqCst);
            });
            Between::until(|| way.held.load(Ordering::SeqCst) == 1);
            way.inbox.store(0, Ordering::SeqCst);
            lock.stops.store(stops, Ordering::SeqCst);
            named("takes").spawn_scoped(scope, || _ = a.sync(0)).unwrap();
            Between::until(|| lock.taken.load(Ordering::SeqCst));
            named("looks").spawn_scoped(scope, || _ = a.deliver()).unwrap();
            Between::until(|| lock.looked.load(Ordering::SeqCst));
            way.holds.store(false, Ordering::SeqCst);
        });
        assert_eq!(yos(&drain(&friends[0]), &a.user_id()), 0, "{stops}: it went");
        assert_eq!(a.unsent_yos(), 1, "{stops}");
        assert!(matches!(a.sync(0), Err(yo::YoError::Replaced)), "{stops}");
    }
}

/// The same for one nobody got that is put into the outbox again: taken and put back, it waits all the while.
#[test]
fn what_is_queued_again_waits_for_another_that_looks() {
    let hub = TestHub::start();
    let (a, way, friends, disk) = back_with_yos_on(&hub, 1, true);
    way.back(None, 0);
    a.sync(0).unwrap();
    let friend = friends[0].user_id();
    assert_eq!((a.unsent_yos(), yos(&drain(&friends[0]), &a.user_id())), (0, 1));
    let (name, secret) = (a.username().unwrap(), a.account_secret());
    drop(a);
    let lock = Between::new(&disk, &way);
    let a = reopen_with(way.clone(), &disk, lock.clone());
    let kept = yo::YoUndelivered::new(None, a.user_id(), Paper::new(), 0);
    let lost = YoEvent::NotSent { user: friend.clone(), group: None, sent_at_ms: 1, kind: a_photo(1) };
    kept.took(vec![lost], a.clone(), 1);
    way.back(None, 0);
    a.wait_for_hub(std::time::Duration::from_secs(30));
    let new: Arc<dyn HttpTransport> = Arc::new(App(Http::new(hub.url())));
    register_on(new, Disk::new(), vec![7; 32], name, Some(secret), None, None, 0, String::new()).unwrap();
    std::thread::scope(|scope| {
        let named = |name: &str| std::thread::Builder::new().name(name.into());
        let takes = || assert!(kept.queue_again(friend.clone(), a.clone()).unwrap().queued);
        named("takes").spawn_scoped(scope, takes).unwrap();
        Between::until(|| lock.taken.load(Ordering::SeqCst));
        named("looks").spawn_scoped(scope, || _ = a.deliver()).unwrap();
    });
    assert_eq!(a.unsent_yos(), 1, "it went");
    assert!(matches!(a.sync(0), Err(yo::YoError::Replaced)));
    assert_eq!(a.unsent_yos(), 1);
}

/// One question for all that waits, also when several steps go at once (the app and a job for it); none after a short
/// gap. Each Yo arrives once.
#[test]
fn what_waited_is_asked_about_once_for_all() {
    let hub = TestHub::start();
    for (anew, asked) in [(true, 1), (false, 0)] {
        let (a, way, friends) = back_with_yos(&hub, 8, anew);
        way.back(None, 50);
        std::thread::scope(|scope| {
            for _ in 0..4 {
                scope.spawn(|| a.deliver().unwrap());
            }
        });
        assert_eq!(way.inbox.load(Ordering::Relaxed), asked, "started anew: {anew}");
        assert_eq!(a.waiting_unheld(), 0);
        a.sync(0).unwrap();
        for one in &friends {
            assert_eq!(yos(&drain(one), &a.user_id()), 1);
        }
    }
}

/// How long after the network came back the first and the last of 8 Yos were at the hub.
/// `cargo test -p yo-tests --test e2e -- --ignored --nocapture how_soon_what_waited_goes`
#[test]
#[ignore = "a measurement"]
fn how_soon_what_waited_goes() {
    let hub = TestHub::start();
    for trip_ms in [80, 1000] {
        for (anew, gap) in [(false, "short gap"), (true, "long gap")] {
            for step in ["deliver", "sync"] {
                let mut times = Vec::new();
                for _ in 0..3 {
                    let (a, way, _friends) = back_with_yos(&hub, 8, anew);
                    way.back(None, trip_ms);
                    _ = if step == "deliver" { a.deliver() } else { a.sync(0) };
                    let went = way.went.lock().unwrap().clone();
                    assert_eq!(went.len(), 8);
                    times.push((went.iter().min().unwrap().as_millis(), went.iter().max().unwrap().as_millis()));
                }
                println!("{trip_ms} ms, {gap}, {step}: first and last after (ms) {times:?}");
            }
        }
    }
}

/// A sign-in again whose answer was lost, and its lookup too: tried again, it finishes the device the hub took (the
/// Yo that came for it meanwhile arrives) instead of registering yet another one.
#[test]
fn a_registration_tried_again_after_a_lost_answer_keeps_its_device() {
    let hub = TestHub::start();
    let n = name_number();
    let (pa, pb) = (username(n), username(n + 1));
    let old = client(&hub, &pa, "ALICE", Disk::new());
    let b = client(&hub, &pb, "BOB", Disk::new());
    let secret = old.account_secret();
    let transport =
        Arc::new(LostAnswer { app: App(Http::new(hub.url())), down: std::sync::atomic::AtomicBool::new(true) });
    let disk = Disk::new();
    let register = || {
        register_on(
            transport.clone(),
            disk.clone(),
            vec![7; 32],
            pa.clone(),
            Some(secret.clone()),
            None,
            None,
            0,
            "".into(),
        )
    };
    assert!(matches!(register(), Err(yo::YoError::Network { .. })), "no answer, no lookup");
    assert!(disk.db().has_state().unwrap() && !disk.db().registered().unwrap(), "saved, not signed in yet");
    assert!(matches!(old.sync(0), Err(yo::YoError::Replaced)), "the hub took the new device");
    b.send_yo(pa.clone()).unwrap();
    transport.down.store(false, std::sync::atomic::Ordering::Relaxed);
    let new = register().unwrap();
    assert_eq!(new.user_id(), old.user_id());
    assert!(disk.db().registered().unwrap());
    assert_eq!(yos(&drain(&new), &b.user_id()), 1, "the Yo for the device the hub took arrives");
}

/// A Yo to a group with more strangers than the hub takes requests to at once: the group's bar (`group:ID`, as the apps
/// ask) says it still waits for some, not the banner; no more once they answered.
#[test]
fn a_groups_bar_says_that_strangers_in_it_still_wait() {
    let mut config = oy_hub::config::Config::for_tests();
    config.limits.request_recipients_per_sender = 2;
    let hub = TestHub::start_with(config, "127.0.0.1:0");
    let n = name_number();
    let a = client(&hub, &username(n), "ALICE", Disk::new());
    let others: Vec<_> = (1..=4).map(|i| client(&hub, &username(n + i), "MEMBER", Disk::new())).collect();
    for one in others.iter().chain([&a]) {
        one.sync(0).unwrap();
        one.maintenance().unwrap();
    }
    let group = a.create_group("Crowd".into(), others.iter().map(|c| c.user_id()).collect()).unwrap().id;
    a.send(yo::SendTarget::Group { id: group.clone() }, yo::MessageKind::Yo).unwrap();
    assert!(a.request_held(format!("group:{group}")), "two of four wait");
    assert_eq!(a.waiting_unheld(), 0, "no banner");
    for one in &others {
        one.accept(a.user_id()).unwrap();
    }
    for _ in 0..2 {
        a.sync(0).unwrap();
        a.after_sync().unwrap();
    }
    assert!(!a.request_held(format!("group:{group}")), "everyone has it");
}

/// More Yos to a stranger than a request's bucket holds (spec 4.1, 10 at once a pair): each send is fine, the rest
/// waits quietly. The stranger says yes: their key comes, and all that waited goes at once as a contact's, also when
/// the notification service took the key in while the app slept.
#[test]
fn the_app_layer_holds_yos_past_a_requests_bucket_until_the_yes() {
    let mut config = oy_hub::config::Config::for_tests();
    config.limits.requests_per_pair = 10;
    let hub = TestHub::start_with(config, "127.0.0.1:0");
    let n = name_number();
    let (pa, pb, pc) = (username(n), username(n + 1), username(n + 2));
    let transport = || Arc::new(App(Http::new(hub.url())));
    let disk = Disk::new();
    let a = shared_client(transport(), &disk, &pa, Some("ALICE"));
    let b = client(&hub, &pb, "BOB", Disk::new());
    let c = client(&hub, &pc, "CAROL", Disk::new());
    for other in [&b, &c] {
        other.sync(0).unwrap();
        other.maintenance().unwrap();
    }
    let burst = |to: &YoClient, name: &str| {
        a.send_yo(name.to_owned()).unwrap();
        for i in 1..14 {
            a.send_yo(to.user_id()).unwrap_or_else(|e| panic!("Yo {i}: {e:?}"));
            a.deliver().unwrap_or_else(|e| panic!("deliver {i}: {e:?}"));
        }
        assert!(a.request_held(to.user_id()), "past the bucket they wait");
        let held = a.waiting() as usize;
        assert_eq!(yos(&drain(to), &a.user_id()), 14 - held);
        held
    };
    // B says yes while the app is open: its next read takes the key, and what waited goes with it.
    let held = burst(&b, &pb);
    assert_eq!(a.waiting_unheld(), 0, "no banner: only a request's bucket holds them");
    b.accept(a.user_id()).unwrap();
    for _ in 0..2 {
        a.sync(0).unwrap();
    }
    assert_eq!(a.waiting(), 0);
    assert!(!a.request_held(b.user_id()));
    assert_eq!(yos(&drain(&b), &a.user_id()), held, "what waited, once each");
    // C says yes while the app sleeps: the notification service takes the key in, and the app sends at once.
    let held = burst(&c, &pc);
    c.accept(a.user_id()).unwrap();
    let guest = guest_client(transport(), &disk);
    guest.sync(0).unwrap();
    guest.acknowledge_events();
    drop(guest);
    a.deliver().unwrap();
    assert_eq!(a.waiting(), 0, "the key from the extension lets them go");
    assert_eq!(yos(&drain(&c), &a.user_id()), held);
    a.send_yo(c.user_id()).unwrap();
    assert_eq!(a.waiting(), 0, "a contact's Yo goes at once");
}

/// HTTP with the answer's headers, as the apps' transports pass them.
struct Headed(String);

impl HttpTransport for Headed {
    fn opened(&self, _: String, _: String, _: u16) {}

    fn request(&self, method: String, path: String, headers: Vec<yo::Header>, body: Vec<u8>) -> HttpResult {
        let mut request =
            reqwest::blocking::Client::new().request(method.parse().unwrap(), format!("{}{path}", self.0)).body(body);
        for h in headers {
            request = request.header(h.name, h.value);
        }
        let response = request.inside().unwrap();
        let headers = response
            .headers()
            .iter()
            .map(|(n, v)| yo::Header { name: n.to_string(), value: v.to_str().unwrap_or("").into() })
            .collect();
        HttpResult {
            status: response.status().as_u16(),
            headers,
            body: response.bytes().unwrap().to_vec(),
            error: None,
        }
    }
}

/// Spec 2.2, 4.2: the name field with `YO_NAME_ATTEST` on: attested 4+ (the challenge named), else 12+; a stale
/// check drops; Sign Up while checking waits for the answer.
#[test]
fn the_name_field_takes_the_hubs_minimum_by_attestation() {
    use yo::{YoNameField, YoNamePhase, YoSignUp};
    let mut config = oy_hub::config::Config::for_tests();
    config.yo_mut().name_attest = true;
    config.yo_mut().attest = true;
    // Yo's minimum without attestation (Oy's default is 8).
    config.yo_mut().name_min_unattested = 12;
    let hub = TestHub::start_with(config, "127.0.0.1:0");
    let field = YoNameField::new(Arc::new(Headed(hub.url())));
    assert!(field.start_device_check().is_some(), "an unsigned challenge");
    field.device_done(1, Some(vec![1]));
    let seq = field.typed("Abcde".into(), false).unwrap();
    let state = field.check(seq);
    assert_eq!((state.phase, state.min), (YoNamePhase::Ok, Some(4)));
    assert!(field.attestation().is_some() && field.device_ms().is_some());

    let field = YoNameField::new(Arc::new(Headed(hub.url())));
    field.device_done(0, None);
    let stale = field.typed("Abcd".into(), false).unwrap();
    let seq = field.typed("Abcde".into(), false).unwrap();
    assert_eq!(field.check(stale).phase, YoNamePhase::Checking, "an older text: dropped");
    assert_eq!(field.sign_up(), YoSignUp::Wait);
    let state = field.check(seq);
    assert_eq!((state.phase, state.min, state.decided), (YoNamePhase::TooShort, Some(12), Some(YoSignUp::Shake)));
    assert_eq!(field.typed("An na".into(), false), None);
    assert_eq!(field.state().bad, vec![" ".to_string()]);
}

/// Multi-device (a hub that adds devices): past 16 the registration is `DeviceLimit` with the account's devices; the
/// same registration again by `register_replacing_db` takes the chosen one's place, which gets `Replaced`.
#[test]
fn the_app_layer_registers_past_the_device_limit_in_place_of_a_chosen_device() {
    let hub = TestHub::start_with(
        {
            let mut c = oy_hub::config::Config::for_tests();
            c.yo_mut().add_devices = true;
            c
        },
        "127.0.0.1:0",
    );
    let app = || Arc::new(App(Http::new(hub.url())));
    let name = username(name_number());
    let first = client(&hub, &name, "MANY", Disk::new());
    let secret = first.account_secret();
    for _ in 2..=16 {
        register_on(app(), Disk::new(), vec![7; 32], name.clone(), Some(secret.clone()), None, None, 0, "".into())
            .unwrap();
    }
    let disk = Disk::new();
    let db = disk.db();
    let register = || {
        YoClient::register_username_db(
            app(),
            db.clone(),
            vec![7; 32],
            Some(Process::new(&disk)),
            name.clone(),
            Some(secret.clone()),
            None,
            None,
            None,
            0,
            String::new(),
            None,
        )
    };
    let devices = match register() {
        Err(yo::YoError::DeviceLimit { devices }) => devices,
        other => panic!("{:?}", other.map(|_| ())),
    };
    assert_eq!(devices.len(), 16);
    assert!(!db.has_state().unwrap(), "refused: nothing of it is left for a later start");
    let turn = || Some(Process::new(&disk) as Arc<dyn yo::StateLock>);
    let replacing = |db, n| YoClient::register_replacing_db(app(), db, vec![7; 32], turn(), secret.clone(), n);
    assert!(matches!(replacing(disk.db(), 1), Err(yo::YoError::State)), "not after a restart: the page is gone too");
    let last = replacing(db.clone(), 1).unwrap();
    assert_eq!(last.user_id(), first.user_id());
    assert!(matches!(first.sync(0), Err(yo::YoError::Replaced)));
    assert_eq!(last.own_devices().unwrap().len(), 16);
}

/// A device off for so long that its inbox was full: some Yos are missing there, and its app says so once. The device in
/// use has them all and says nothing; nor does one that only had many.
#[test]
fn a_device_off_for_long_says_once_that_yos_are_missing() {
    let mut config = oy_hub::config::Config::for_tests();
    config.limits.max_pending_per_device = 4;
    config.yo_mut().add_devices = true;
    let hub = TestHub::start_with(config, "127.0.0.1:0");
    let n = name_number();
    let (name, friend) = (username(n), client(&hub, &username(n + 1), "FRIEND", Disk::new()));
    let used = client(&hub, &name, "USED", Disk::new());
    let app = || Arc::new(App(Http::new(hub.url())));
    let request = yo::link_start(app()).unwrap();
    used.link_approve(yo::link_offer(request.text.clone()).unwrap()).unwrap();
    let linked = yo::link_wait(app(), request, 5).unwrap().expect("the bundle");
    let secret = Some(linked.account_secret);
    let off = register_on(app(), Disk::new(), vec![7; 32], linked.username, secret, None, None, 0, "".into()).unwrap();
    // Friends first: a stranger's request is no Yo that is missing.
    friend.send_yo(name.clone()).unwrap();
    drain(&used);
    used.accept(friend.user_id()).unwrap();
    for _ in 0..2 {
        drain(&friend);
        drain(&used);
        drain(&off);
    }
    // What it has, the hub knows: its room is free for the Yos.
    off.maintenance().unwrap();
    let mut came = 0;
    for _ in 0..8 {
        friend.send_yo(name.clone()).unwrap();
        came += yos(&drain(&used), &friend.user_id());
    }
    assert_eq!(came, 8, "each Yo reaches the device in use");
    assert!(!used.take_missed().unwrap());
    assert!(!off.take_missed().unwrap(), "not asked yet");
    let events = off.maintenance_part().unwrap();
    assert!((1..8).contains(&yos(&events, &friend.user_id())), "what had room");
    assert!(off.take_missed().unwrap());
    off.sync_part(0).unwrap();
    assert!(!off.take_missed().unwrap(), "once");
}

/// An app in front shows a long inbox in parts, a push's pass whole: every Yo once either way.
#[test]
fn a_long_inbox_comes_in_parts_only_to_an_app_that_asks_for_them() {
    const MANY: usize = 130;
    let hub = TestHub::start();
    let n = name_number();
    let pb = username(n + 1);
    let a = client(&hub, &username(n), "ALICE", Disk::new());
    let b = client(&hub, &pb, "BOB", Disk::new());
    a.send_yo(pb.clone()).unwrap();
    assert_eq!(yos(&drain(&b), &a.user_id()), 1);
    for way in ["whole", "front", "android"] {
        for _ in 0..MANY {
            a.send_yo(pb.clone()).unwrap();
        }
        while a.waiting() > 0 {
            a.deliver().unwrap();
        }
        let mut parts = Vec::new();
        loop {
            let events = match (way, parts.len()) {
                ("whole", _) => b.sync(0),
                (_, 0) => b.maintenance_part(),
                ("front", _) => b.sync_part(5),
                _ => b.sync_part_unsaved(5),
            };
            parts.push(yos(&events.unwrap(), &a.user_id()));
            b.save_received().unwrap();
            if !b.inbox_more() {
                break;
            }
        }
        assert_eq!(parts.iter().sum::<usize>(), MANY, "{way}: {parts:?}");
        assert_eq!(parts.len(), if way == "whole" { 1 } else { 2 }, "{way}: {parts:?}");
        assert_eq!(yos(&drain(&b), &a.user_id()), 0, "{way}: each once");
    }
}

/// Linking a device (spec 2.5): the new device opens a link and shows its text, the old one approves it, the new one
/// takes the bundle once and registers as an added device of the same account.
#[test]
fn the_app_layer_links_a_new_device_by_its_text() {
    let off = TestHub::start();
    let refused = yo::link_start(Arc::new(App(Http::new(off.url()))));
    assert!(matches!(refused, Err(yo::YoError::Refused { status: 404 })), "only on a hub that adds devices");

    let config = {
        let mut c = oy_hub::config::Config::for_tests();
        c.yo_mut().add_devices = true;
        c
    };
    let hub = TestHub::start_with(config, "127.0.0.1:0");
    let app = || Arc::new(App(Http::new(hub.url())));
    let name = username(name_number());
    let old = client(&hub, &name, "OLD", Disk::new());

    let request = yo::link_start(app()).unwrap();
    assert!(request.text.starts_with("yo-link:"));
    assert!(yo::is_link_code(request.text.clone()) && yo::is_link_code(format!("  {}\n", request.text)));
    assert!(!yo::is_link_code("https://justyo.co/add/LINA".into()) && !yo::is_link_code("yo-link".into()));
    // As link_offer reads it: a prefix in other letters is no link code.
    assert!(!yo::is_link_code(request.text.to_uppercase()) && yo::link_offer(request.text.to_uppercase()).is_err());
    let shown = yo::YoLinkRequest {
        id: request.id.clone(),
        secret: request.secret.clone(),
        text: request.text.clone(),
        pq: request.pq,
    };
    assert!(yo::link_wait(app(), shown, 0).unwrap().is_none(), "nothing before the tap");
    let offer = yo::link_offer(request.text.clone()).unwrap();
    old.link_approve(offer).unwrap();
    let again = yo::link_offer(request.text.clone()).unwrap();
    assert!(matches!(old.link_approve(again), Err(yo::YoError::Refused { status: 409 })));
    let shown = yo::YoLinkRequest {
        id: request.id.clone(),
        secret: request.secret.clone(),
        text: request.text.clone(),
        pq: request.pq,
    };
    let linked = yo::link_wait(app(), shown, 5).unwrap().expect("the bundle");
    assert!(matches!(yo::link_wait(app(), request, 0), Err(yo::YoError::Refused { status: 404 })), "taken once");
    assert_eq!(linked.username, name);
    assert_eq!(linked.account_secret, old.account_secret());
    assert!(linked.legacy_storage_key.is_none(), "the storage key the account secret gives");

    let disk = Disk::new();
    let new =
        register_on(app(), disk, vec![7; 32], linked.username, Some(linked.account_secret), None, None, 0, "".into())
            .unwrap();
    assert_eq!(new.user_id(), old.user_id());
    assert_eq!(old.own_devices().unwrap().len(), 2, "added, not in place of the old one");
}

/// Link v2 (spec 2.5, 2.6) on a hub with the vault: the code is `yo-link2:`, which the apps take as a link code (the
/// scanners asked only for `yo-link:` before), and the new device comes into the account's vault.
#[test]
fn the_app_layer_links_by_a_v2_code_into_the_vault() {
    let config = {
        let mut c = oy_hub::config::Config::for_tests();
        c.yo_mut().add_devices = true;
        c.yo_mut().vault = true;
        // Day X: in the dry run links stay v1 (issue #20).
        c.yo_mut().vault_enforce = true;
        c
    };
    let hub = TestHub::start_with(config, "127.0.0.1:0");
    let app = || Arc::new(App(Http::new(hub.url())));
    // The network and app an identity is bound to, as the apps pin them at start (their hub's host, `yo`).
    yo::set_vault_scope("127.0.0.1".into(), "yo".into()).unwrap();
    assert!(yo::set_vault_scope("Hub.Example".into(), "yo".into()).is_err(), "names of a-z 0-9 . - only");
    let old = client(&hub, &username(name_number()), "OLD", Disk::new());
    assert!(matches!(old.migrate_to_vault(None).unwrap(), yo::YoMigrated::Made { .. }));

    let request = yo::link_start(app()).unwrap();
    assert!(request.text.starts_with("yo-link2:") && request.pq, "{}", request.text);
    assert!(yo::is_link_code(request.text.clone()), "a v2 code is a link code");
    let offer = yo::link_offer(request.text.clone()).unwrap();
    assert!(offer.pq);
    old.link_approve(offer).unwrap();
    let linked = yo::link_wait(app(), request, 5).unwrap().expect("the bundle");
    assert!(linked.vault.is_some(), "the vault key and an admit token came with it");
    let new =
        yo::YoClient::register_linked_db(app(), Disk::new().db(), vec![7; 32], None, linked, 0, String::new()).unwrap();
    assert_eq!(new.user_id(), old.user_id());
    assert!(new.has_vault());
    old.vault_sync().unwrap();
    assert_eq!(old.own_devices().unwrap().len(), 2);
}

/// The app's transport, its connection gone from the first request of `method` to `path` on: with that one's answer
/// lost (`arrives`), or before it left.
struct CutAt {
    app: App,
    at: (&'static str, &'static str),
    arrives: bool,
    gone: std::sync::atomic::AtomicBool,
}

impl HttpTransport for CutAt {
    fn opened(&self, _: String, _: String, _: u16) {}

    fn request(&self, method: String, path: String, headers: Vec<yo::Header>, body: Vec<u8>) -> HttpResult {
        use std::sync::atomic::Ordering::SeqCst;
        let lost =
            HttpResult { status: 0, body: Vec::new(), error: Some("connection gone".into()), headers: Vec::new() };
        if self.gone.load(SeqCst) {
            return lost;
        }
        let here = (method.as_str(), path.split('?').next().unwrap()) == self.at;
        if here {
            self.gone.store(true, SeqCst);
        }
        match (here, self.arrives) {
            (true, false) => lost,
            (true, true) => {
                assert!(matches!(self.app.request(method, path, headers, body).status, 200..300), "the hub took it");
                lost
            }
            _ => self.app.request(method, path, headers, body),
        }
    }
}

/// An account with a vault at its most devices, and its recovery key: sign-ins through that door.
struct Full {
    hub: TestHub,
    old: Arc<YoClient>,
    others: Vec<Arc<YoClient>>,
    /// The others' files, there as long as they are.
    _disks: Vec<Arc<Disk>>,
    key: String,
}

impl Full {
    fn new() -> Full {
        yo::set_vault_scope("127.0.0.1".into(), "yo".into()).unwrap();
        let mut c = oy_hub::config::Config::for_tests();
        c.yo_mut().add_devices = true;
        c.yo_mut().vault = true;
        c.yo_mut().vault_enforce = true;
        let hub = TestHub::start_with(c, "127.0.0.1:0");
        let old = client(&hub, &username(name_number()), "OLD", Disk::new());
        old.set_vault_mode(yo::vault_mode(Arc::new(App(Http::new(hub.url())))).unwrap()).unwrap();
        old.migrate_to_vault(None).unwrap();
        let key = old.new_vault_recovery_key().unwrap();
        let disks: Vec<_> = (2..=16).map(|_| Disk::new()).collect();
        let mut full = Full { hub, old, others: Vec::new(), _disks: disks.clone(), key };
        full.others = disks.iter().map(|disk| full.sign_in(full.app(), disk.db(), None).unwrap()).collect();
        full.old.vault_sync().unwrap();
        assert_eq!(full.numbers().len(), 16);
        full
    }

    fn app(&self) -> Arc<App> {
        Arc::new(App(Http::new(self.hub.url())))
    }

    /// With `replace`: in place of that device, as chosen after `DeviceLimit`.
    fn sign_in(
        &self,
        app: Arc<dyn HttpTransport>,
        db: Arc<yo::StateDb>,
        replace: Option<u8>,
    ) -> Result<Arc<YoClient>, yo::YoError> {
        Self::sign_in_by(&self.key, app, db, replace)
    }

    fn sign_in_by(
        key: &str,
        app: Arc<dyn HttpTransport>,
        db: Arc<yo::StateDb>,
        replace: Option<u8>,
    ) -> Result<Arc<YoClient>, yo::YoError> {
        let door = yo::YoDoorSecret::RecoveryKey { key: key.to_owned() };
        let (state_key, push) = (vec![7; 32], String::new());
        match replace {
            None => YoClient::register_through_door_db(app, db, state_key, None, door, 0, push),
            Some(n) => YoClient::register_through_door_replacing_db(app, db, state_key, None, door, 0, push, n),
        }
    }

    /// The hub's list, by number: a number that went is not given again soon.
    fn numbers(&self) -> std::collections::BTreeSet<u8> {
        self.old.own_devices().unwrap().iter().map(|d| d.number).collect()
    }
}

/// A new phone at the most devices of an account with a vault: the recovery key opens the door, `DeviceLimit` tells the
/// devices, and the chosen one goes for it. A key that opens nothing is told no device and takes no place; with the
/// vault written while the person chooses it is asked anew, nobody gone.
#[test]
fn a_sign_in_through_a_door_takes_the_place_of_a_chosen_device() {
    let full = Full::new();
    let (old, before) = (&full.old, full.numbers());
    let (goes, stays) = (&full.others[3], &full.others[4]);
    let number = goes.device_number();

    let wrong = yo_tests::backup::recovery_key([9; 16]);
    let disk = Disk::new();
    let db = disk.db();
    let refused =
        |replace| matches!(Full::sign_in_by(&wrong, full.app(), db.clone(), replace), Err(yo::YoError::NotOnYo));
    assert!(refused(None) && refused(Some(number)), "no door: no devices told");
    let Err(yo::YoError::DeviceLimit { devices }) = full.sign_in(full.app(), db.clone(), None) else {
        panic!("16 devices")
    };
    assert_eq!(devices.len(), 16);
    assert!(!db.has_state().unwrap(), "refused: nothing of it is left for a later start");
    assert!(refused(Some(number)));
    assert_eq!(full.numbers(), before, "nobody goes without the door");

    // Written by another device meanwhile: what the refused sign-in read is of before.
    old.set_device_name("OLD PHONE".into()).unwrap();
    assert!(matches!(full.sign_in(full.app(), db.clone(), Some(number)), Err(yo::YoError::DeviceLimit { .. })));
    assert_eq!(full.numbers(), before, "nobody went");

    let new = full.sign_in(full.app(), db, Some(number)).unwrap();
    assert_eq!((new.user_id(), new.has_vault(), new.in_vault()), (old.user_id(), true, true));
    assert!(matches!(goes.sync(0), Err(yo::YoError::Replaced)));
    for device in [old, stays, &new] {
        device.vault_sync().unwrap();
        let listed = device.own_devices().unwrap();
        assert_eq!(listed.len(), 16);
        let name = listed.iter().find(|d| d.number == old.device_number()).unwrap().name.clone();
        assert_eq!(name.as_deref(), Some("OLD PHONE"), "the vault opens for those that stay");
    }
    // The key goes on opening the account.
    assert!(matches!(full.sign_in(full.app(), Disk::new().db(), None), Err(yo::YoError::DeviceLimit { .. })));
}

/// The door opens and the chosen device goes, but then the connection does: with the registration's answer, before the
/// vault is written, or with the vault's answer. Tried again, by signing in anew or with another one chosen, also after
/// a restart, it goes on with the device the hub took, and no second one goes.
#[test]
fn a_lost_answer_removes_no_second_chosen_device() {
    use oyip::net::{api::REGISTER, vault::VAULT};
    let full = Full::new();
    let mut goes = full.others.iter();
    for (at, arrives) in [(("POST", REGISTER), true), (("PUT", VAULT), false), (("PUT", VAULT), true)] {
        for (another, restarted) in [(false, false), (true, false), (false, true), (true, true)] {
            let (chosen, disk, what) = (goes.next().unwrap(), Disk::new(), (at, arrives, another, restarted));
            let (mut db, before, number) = (disk.db(), full.numbers(), chosen.device_number());
            assert!(matches!(full.sign_in(full.app(), db.clone(), None), Err(yo::YoError::DeviceLimit { .. })));
            let line = Arc::new(CutAt { app: App(Http::new(full.hub.url())), at, arrives, gone: Default::default() });
            assert!(full.sign_in(line.clone(), db.clone(), Some(number)).is_err(), "{what:?}");
            assert!(line.gone.load(std::sync::atomic::Ordering::SeqCst), "it broke off there: {what:?}");
            assert!(matches!(chosen.sync(0), Err(yo::YoError::Replaced)), "the chosen one went: {what:?}");
            let mut after = full.numbers();
            assert_eq!((after.len(), after.contains(&number)), (16, false), "{what:?}");
            if restarted {
                drop(db);
                db = disk.db();
            }
            let new = full.sign_in(full.app(), db, another.then(|| full.old.device_number())).unwrap();
            assert_eq!(full.numbers(), after, "no second one: {what:?}");
            assert!(new.in_vault() && after.remove(&new.device_number()), "{what:?}");
            assert_eq!(after, before.into_iter().filter(|n| *n != number).collect(), "the others stay: {what:?}");
        }
    }
    full.old.vault_sync().unwrap();
}

/// The chosen device went while the person chose: removed by another device, so there is room, or another phone took its
/// place, so it is asked anew. Nobody else goes for it, least of all that phone.
#[test]
fn a_chosen_device_gone_meanwhile_takes_no_other_with_it() {
    let full = Full::new();
    let limit = |db: &Arc<yo::StateDb>, replace| {
        assert!(matches!(full.sign_in(full.app(), db.clone(), replace), Err(yo::YoError::DeviceLimit { .. })));
    };
    let (disks, mut there) = ([Disk::new(), Disk::new(), Disk::new()], full.numbers());
    let [db, first, second] = [disks[0].db(), disks[1].db(), disks[2].db()];
    let number = full.others[0].device_number();
    limit(&db, None);
    full.old.remove_device(number).unwrap();
    let new = full.sign_in(full.app(), db, Some(number)).unwrap();
    assert!(there.remove(&number) && there.insert(new.device_number()));
    assert_eq!(full.numbers(), there, "into the room it left");

    let number = full.others[1].device_number();
    limit(&first, None);
    limit(&second, None);
    let quicker = full.sign_in(full.app(), first, Some(number)).unwrap();
    assert!(there.remove(&number) && there.insert(quicker.device_number()));
    limit(&second, Some(number));
    assert_eq!(full.numbers(), there, "asked anew, nobody gone");
    quicker.vault_sync().unwrap();
}

/// What the app asks before it writes a recovery key's door: whether this very key is the door already (its save's answer
/// was lost), or another key's, set by another phone meanwhile, is there. Both only once the vault is read anew.
#[test]
fn a_recovery_keys_door_is_known_as_this_keys_or_anothers() {
    let mut config = oy_hub::config::Config::for_tests();
    config.yo_mut().vault = true;
    config.yo_mut().add_devices = true;
    config.yo_mut().vault_enforce = true;
    let hub = TestHub::start_with(config, "127.0.0.1:0");
    yo::set_vault_scope("127.0.0.1".into(), "yo".into()).unwrap();
    let app = || Arc::new(App(Http::new(hub.url())));
    let one = client(&hub, &username(name_number()), "ONE", Disk::new());
    assert!(matches!(one.migrate_to_vault(None).unwrap(), yo::YoMigrated::Made { .. }));
    one.add_passkey_door(vec![4; 32], vec![1; 16], "Passkey 1".into()).unwrap();
    let passkey = yo::YoDoorSecret::Passkey { prf: vec![4; 32] };
    let two =
        YoClient::register_through_door_db(app(), Disk::new().db(), vec![7; 32], None, passkey, 0, "".into()).unwrap();
    let (theirs, mine) = (yo_tests::backup::recovery_key([8; 16]), yo_tests::backup::recovery_key([9; 16]));
    let door = |c: &YoClient| c.vault_doors().iter().any(|d| d.kind == 1);
    two.set_recovery_key_door(theirs.clone()).unwrap();
    assert!(two.recovery_key_door_current(theirs.clone()) && !two.recovery_key_door_current(mine.clone()));
    assert!(!door(&one), "not read yet");
    one.vault_sync().unwrap();
    assert!(door(&one) && one.recovery_key_door_current(theirs) && !one.recovery_key_door_current(mine));
}

/// A passkey of before the vault, in the dry run: the move takes the recovery key alone and leaves the backup of before
/// as it is, so that passkey still opens the account. Asked once, it becomes a door of the vault and opens that too. The
/// recovery key's door comes unconfirmed; the key typed is known as its own, and no other.
#[test]
fn a_passkey_of_before_opens_the_account_after_the_move_and_becomes_a_door() {
    let mut config = oy_hub::config::Config::for_tests();
    config.yo_mut().vault = true;
    config.yo_mut().add_devices = true;
    config.yo_mut().vault_enforce = false;
    let hub = TestHub::start_with(config, "127.0.0.1:0");
    yo::set_vault_scope("127.0.0.1".into(), "yo".into()).unwrap();
    let app = || Arc::new(App(Http::new(hub.url())));
    let name = username(name_number());
    let phone = client(&hub, &name, "OLD", Disk::new());
    let user = hex(&phone.user_id());
    let (prf, key) = (vec![2; 32], yo_tests::backup::recovery_key([3; 16]));
    phone.put_backup(b"{}".to_vec(), key.clone(), yo::YoPasskeyDoor::New { prf: prf.clone() }).unwrap();
    phone.set_vault_mode(yo::vault_mode(app()).unwrap()).unwrap();
    assert!(matches!(phone.migrate_to_vault(Some(key.clone())).unwrap(), yo::YoMigrated::Made { .. }));
    phone.keychain_door_saved().unwrap();
    phone.vault_sync().unwrap();

    let door = |kind: u8| phone.vault_doors().into_iter().find(|d| d.kind == kind);
    assert!(door(2).is_none(), "the vault knows nothing of it");
    assert!(!door(1).unwrap().confirmed, "nobody said that someone has it");
    assert!(phone.recovery_key_door_current(key.clone()));
    assert!(!phone.recovery_key_door_current(yo_tests::backup::recovery_key([4; 16])));
    let through = |prf: &[u8]| {
        let door = yo::YoDoorSecret::Passkey { prf: prf.to_vec() };
        YoClient::register_through_door_db(app(), Disk::new().db(), vec![7; 32], None, door, 0, "".into())
    };
    assert!(matches!(through(&prf), Err(yo::YoError::NotOnYo)), "no door: the app asks the backup of before");
    let old_way = |prf: &[u8]| {
        yo::open_backup(app(), Some(user.clone()), yo::YoDoor::Passkey { prf: prf.to_vec() }).unwrap().is_some()
    };
    assert!(old_way(&prf), "which it still opens");

    // A new recovery key and another passkey touch only the vault.
    phone.confirm_door(1).unwrap();
    assert!(door(1).unwrap().confirmed);
    phone.set_recovery_key_door(yo_tests::backup::recovery_key([4; 16])).unwrap();
    assert!(!door(1).unwrap().confirmed && !phone.recovery_key_door_current(key), "another key");
    phone.add_passkey_door(vec![9; 32], vec![9; 16], "Passkey 1".into()).unwrap();
    assert!(old_way(&prf) && !old_way(&[9; 32]));

    // The account key it opens signs in, and the passkey itself is a door once it was asked.
    phone.add_passkey_door(prf.clone(), vec![1; 16], "Passkey 2".into()).unwrap();
    let new = through(&prf).unwrap();
    assert!(new.has_vault() && new.user_id() == phone.user_id());
}

/// "New Device Linked" is said once it is true (`device_joined`): not at the approving tap, not when the new device is
/// refused past the limit, and once a device, whether the asking or `DeviceAdded` finds it first.
#[test]
fn a_linked_device_is_told_of_once_it_is_one() {
    let config = {
        let mut c = oy_hub::config::Config::for_tests();
        c.yo_mut().add_devices = true;
        c
    };
    let hub = TestHub::start_with(config, "127.0.0.1:0");
    let app = || Arc::new(App(Http::new(hub.url())));
    let name = username(name_number());
    let old = client(&hub, &name, "OLD", Disk::new());
    let secret = old.account_secret();
    let join = |disk: &Arc<Disk>| {
        register_on(app(), disk.clone(), vec![7; 32], name.clone(), Some(secret.clone()), None, None, 0, "".into())
    };
    let approve = || {
        let request = yo::link_start(app()).unwrap();
        old.link_approve(yo::link_offer(request.text.clone()).unwrap()).unwrap();
        yo::link_wait(app(), request, 5).unwrap().expect("the bundle");
    };
    approve();
    assert!(!old.device_joined().unwrap(), "approved, not there yet");
    join(&Disk::new()).unwrap();
    assert!(old.device_joined().unwrap(), "there now");
    assert!(!old.device_joined().unwrap(), "told once: dismissed, it stays away");
    for _ in 3..=16 {
        join(&Disk::new()).unwrap();
    }
    assert!(old.device_joined().unwrap());
    // The account is full: the new device is refused, and the old one says nothing.
    approve();
    let disk = Disk::new();
    let refused = disk.db();
    let full = YoClient::register_username_db(
        app(),
        refused.clone(),
        vec![7; 32],
        None,
        name.clone(),
        Some(secret.clone()),
        None,
        None,
        None,
        0,
        String::new(),
        None,
    );
    assert!(matches!(full, Err(yo::YoError::DeviceLimit { .. })));
    assert!(!old.device_joined().unwrap(), "refused: no device linked");
    // In place of another one it has that one's number, and is a new device all the same.
    std::thread::sleep(std::time::Duration::from_millis(5));
    YoClient::register_replacing_db(app(), refused, vec![7; 32], None, secret.clone(), 2).unwrap();
    assert!(old.device_joined().unwrap(), "\"Remove and Link\"");
}

/// The connection goes with the registration: before it reached the hub, or after (its answer is lost).
struct Cut {
    app: App,
    arrives: bool,
    cut: std::sync::atomic::AtomicBool,
}

impl HttpTransport for Cut {
    fn opened(&self, _: String, _: String, _: u16) {}

    fn request(&self, method: String, path: String, headers: Vec<yo::Header>, body: Vec<u8>) -> HttpResult {
        use std::sync::atomic::Ordering::Relaxed;
        let lost = || HttpResult { status: 0, body: Vec::new(), error: Some("cut".into()), headers: Vec::new() };
        if self.cut.load(Relaxed) {
            return lost();
        }
        if method == "POST" && path.starts_with("/v1/register") {
            self.cut.store(true, Relaxed);
            if self.arrives {
                assert_eq!(self.app.request(method, path, headers, body).status, 200);
            }
            return lost();
        }
        self.app.request(method, path, headers, body)
    }
}

/// What a registration that did not come through leaves, and what the next start and Cancel make of it. A link or a
/// sign-in the hub never took goes at the next start, whoever left it (a build of before too: nothing marks it); one it
/// took is finished; a new account's is finished either way, or its name would be lost. Cancel takes the device out at
/// the hub if it got there, and never one that is signed in.
#[test]
fn a_registration_without_its_answer_is_finished_or_goes() {
    let config = {
        let mut c = oy_hub::config::Config::for_tests();
        c.yo_mut().add_devices = true;
        c
    };
    let hub = TestHub::start_with(config, "127.0.0.1:0");
    let app = || Arc::new(App(Http::new(hub.url())));
    let cut = |arrives, disk: &Arc<Disk>, name: &str, secret: &Option<Vec<u8>>| {
        let line = Arc::new(Cut { app: App(Http::new(hub.url())), arrives, cut: Default::default() });
        let made = register_on(line, disk.clone(), vec![7; 32], name.into(), secret.clone(), None, None, 0, "".into());
        assert!(matches!(made, Err(yo::YoError::Network { .. })), "{:?}", made.map(|_| ()));
        assert!(disk.db().has_state().unwrap(), "saved before it left");
    };
    let n = name_number();
    // A new account, its name kept by the app under a secret of its own (`NewAccountKey`) or not.
    for (i, arrives) in [(0, false), (1, true)] {
        for secret in [None, Some(vec![i as u8 + 1; 32])] {
            let (disk, name) = (Disk::new(), username(n + 2 * i + u64::from(secret.is_some())));
            cut(arrives, &disk, &name, &secret);
            let offline = reopen(Arc::new(App(Http::new("http://127.0.0.1:9".into()))), disk.clone(), vec![7; 32]);
            assert!(matches!(offline, Err(yo::YoError::Network { .. })), "offline nothing is decided");
            let mine = reopen(app(), disk, vec![7; 32]).unwrap();
            assert_eq!(mine.username().as_deref(), Some(name.as_str()), "the name is not lost");
            assert_eq!(mine.own_devices().unwrap().len(), 1);
        }
    }
    let name = username(n + 9);
    let first = Disk::new();
    let old = client(&hub, &name, "OLD", first.clone());
    let secret = Some(old.account_secret());
    let devices = || old.own_devices().unwrap().len();
    // A link the hub never took: it goes.
    let lost = Disk::new();
    cut(false, &lost, &name, &secret);
    assert!(matches!(reopen(app(), lost.clone(), vec![7; 32]), Err(yo::YoError::State)));
    assert!(!lost.db().has_state().unwrap());
    assert_eq!(devices(), 1, "no start links a device by itself");
    // One it took: the device is there and is this one.
    let taken = Disk::new();
    cut(true, &taken, &name, &secret);
    assert_eq!(devices(), 2);
    let second = reopen(app(), taken.clone(), vec![7; 32]).unwrap();
    assert_eq!((second.user_id(), devices()), (old.user_id(), 2));
    // Cancelled instead: gone here at once, and at the hub.
    let given_up = Disk::new();
    cut(true, &given_up, &name, &secret);
    assert_eq!(devices(), 3);
    let give_up = |disk: &Arc<Disk>| disk.db().give_up_registration(app(), vec![7; 32]).unwrap();
    let left = give_up(&given_up).expect("a registration to give up");
    assert!(!given_up.db().has_state().unwrap(), "before the hub is asked");
    assert!(left.leave().unwrap());
    assert_eq!(devices(), 2, "no empty device stays");
    // Cancelled before the hub had it: nothing to take out.
    cut(false, &given_up, &name, &secret);
    assert!(!give_up(&given_up).unwrap().leave().unwrap());
    // Signed in: never touched.
    for disk in [&first, &taken] {
        assert!(give_up(disk).is_none() && disk.db().has_state().unwrap());
    }
    assert_eq!(devices(), 2);
}

/// A registration waits for its answer and is tried again as the storage refuses the read for a moment (another process,
/// no room): said so. It was taken for "none waits", and another device of the account registered over it.
#[test]
fn a_registration_that_cannot_be_read_now_is_not_made_again() {
    use std::sync::atomic::{AtomicBool, Ordering};
    struct Once(AtomicBool);
    impl yo::StateAccess for Once {
        fn begin(&self) -> bool {
            self.0.swap(true, Ordering::Relaxed)
        }
        fn end(&self) {}
    }
    let mut c = oy_hub::config::Config::for_tests();
    c.yo_mut().add_devices = true;
    let hub = TestHub::start_with(c, "127.0.0.1:0");
    let name = username(name_number());
    let old = client(&hub, &name, "OLD", Disk::new());
    let disk = Disk::new();
    let register = |line: Arc<dyn HttpTransport>, db: Arc<yo::StateDb>| {
        let (key, secret) = (vec![7; 32], Some(old.account_secret()));
        YoClient::register_username_db(line, db, key, None, name.clone(), secret, None, None, None, 0, "".into(), None)
    };
    let line = Arc::new(Cut { app: App(Http::new(hub.url())), arrives: true, cut: Default::default() });
    assert!(matches!(register(line, disk.db()), Err(yo::YoError::Network { .. })));
    assert_eq!(old.own_devices().unwrap().len(), 2, "the hub took it, its answer is lost");
    let app = || Arc::new(App(Http::new(hub.url())));
    let db = disk.db();
    db.set_access(Arc::new(Once(AtomicBool::new(false))));
    let refused = register(app(), db.clone()).map(|_| ());
    assert_eq!(old.own_devices().unwrap().len(), 2, "no other device in its place: {refused:?}");
    assert!(matches!(refused, Err(ref error) if yo::storage_in_the_way(error)), "{refused:?}");
    register(app(), db).unwrap();
    assert_eq!(old.own_devices().unwrap().len(), 2, "gone on with");
}

/// The same bundle again after a lost answer, into the vault: the registration goes on. The hub took its admit token
/// already, so another one with it would be refused for good, and leave a device nobody has.
#[test]
fn a_v2_link_goes_on_after_a_lost_answer() {
    let config = {
        let mut c = oy_hub::config::Config::for_tests();
        c.yo_mut().add_devices = true;
        c.yo_mut().vault = true;
        c.yo_mut().vault_enforce = true;
        c
    };
    let hub = TestHub::start_with(config, "127.0.0.1:0");
    let app = || Arc::new(App(Http::new(hub.url())));
    yo::set_vault_scope("127.0.0.1".into(), "yo".into()).unwrap();
    let old = client(&hub, &username(name_number()), "OLD", Disk::new());
    old.migrate_to_vault(None).unwrap();
    for (arrives, devices) in [(true, 2), (false, 3)] {
        let request = yo::link_start(app()).unwrap();
        old.link_approve(yo::link_offer(request.text.clone()).unwrap()).unwrap();
        let linked = yo::link_wait(app(), request, 5).unwrap().expect("the bundle");
        let vault = linked.vault.as_ref().unwrap();
        let bundle = || yo::YoLinked {
            username: linked.username.clone(),
            account_secret: linked.account_secret.clone(),
            legacy_storage_key: linked.legacy_storage_key.clone(),
            vault: Some(yo::YoLinkedVault {
                user_id: vault.user_id.clone(),
                vault_key: vault.vault_key.clone(),
                admit: vault.admit.clone(),
                mailbox_seed: vault.mailbox_seed.clone(),
            }),
        };
        let disk = Disk::new();
        let db = disk.db();
        let link = |line: Arc<dyn HttpTransport>| {
            YoClient::register_linked_db(line, db.clone(), vec![7; 32], None, bundle(), 0, String::new())
        };
        let lost = link(Arc::new(Cut { app: App(Http::new(hub.url())), arrives, cut: Default::default() }));
        assert!(matches!(lost, Err(yo::YoError::Network { .. })), "{:?}", lost.map(|_| ()));
        let new = link(app()).unwrap();
        for _ in 0..2 {
            new.vault_sync().unwrap();
            old.vault_sync().unwrap();
        }
        assert_eq!(new.user_id(), old.user_id());
        assert!(new.has_vault(), "arrives: {arrives}");
        assert_eq!(old.own_devices().unwrap().len(), devices, "one device a link");
    }
}

/// An iPhone's main thread, which never gets the turn.
struct NoTurn;
impl yo::StateLock for NoTurn {
    fn front(&self) -> bool {
        true
    }

    fn doing(&self, _: String) {}

    fn lock(&self) -> Result<(), yo::YoError> {
        Err(yo::YoError::State)
    }
    fn held(&self) -> bool {
        false
    }
    fn unlock(&self, _: bool) {}
}

/// The vault is known also where no turn is to be had, after a restart and on a phone that came through a door: a read
/// that failed was "no vault", and the account key went into the synced item.
#[test]
fn the_vault_is_known_without_the_turn() {
    let mut c = oy_hub::config::Config::for_tests();
    c.yo_mut().add_devices = true;
    c.yo_mut().vault = true;
    c.yo_mut().vault_enforce = true;
    let hub = TestHub::start_with(c, "127.0.0.1:0");
    let app = || Arc::new(App(Http::new(hub.url())));
    yo::set_vault_scope("127.0.0.1".into(), "yo".into()).unwrap();
    let disk = Disk::new();
    let a = client(&hub, &username(name_number()), "A", disk.clone());
    a.set_vault_mode(yo::vault_mode(app()).unwrap()).unwrap();
    let yo::YoMigrated::Made { keychain } = a.migrate_to_vault(None).unwrap() else { panic!("the vault made") };
    a.keychain_door_saved().unwrap();
    a.vault_sync().unwrap();
    drop(a);
    let known = |disk: &Arc<Disk>, door: &[u8]| {
        disk.thaw();
        let main = YoClient::open_db(app(), disk.db(), vec![7; 32], false, Some(Arc::new(NoTurn))).unwrap();
        assert!(main.set_vault_mode(yo::YoVaultMode::Enforced).is_err(), "no turn here");
        assert!(main.in_vault() && main.vault_enforced() && main.has_vault());
        assert!(main.keychain_door_current(door.to_vec()) && !main.vault_doors().is_empty());
        assert!(!matches!(main.backup_status(true), yo::YoBackupStatus::None));
        main.close();
        assert!(main.in_vault(), "nor by a closed client");
    };
    known(&disk, &keychain);
    let phone = Disk::new();
    let door = yo::YoDoorSecret::Keychain { secret: keychain.clone() };
    drop(YoClient::register_through_door_db(app(), phone.db(), vec![7; 32], None, door, 0, String::new()).unwrap());
    known(&phone, &keychain);
}

/// A sign-in through a door that breaks off after the hub took the device (a slow hub: the vault's answer does not come
/// in time). The next try goes on with that device: no place of the account is used up by the tries, and what another
/// device wrote into the vault meanwhile stays. The hub took the device out since: a new one, as for a first try.
#[test]
fn a_sign_in_that_broke_off_goes_on_with_its_device() {
    yo::set_vault_scope("127.0.0.1".into(), "yo".into()).unwrap();
    let mut c = oy_hub::config::Config::for_tests();
    c.yo_mut().add_devices = true;
    c.yo_mut().vault = true;
    c.yo_mut().vault_enforce = true;
    let hub = TestHub::start_with(c, "127.0.0.1:0");
    let old = client(&hub, &username(name_number()), "OLD", Disk::new());
    old.set_vault_mode(yo::vault_mode(Arc::new(App(Http::new(hub.url())))).unwrap()).unwrap();
    old.migrate_to_vault(None).unwrap();
    let key = old.new_vault_recovery_key().unwrap();
    let devices = || old.own_devices().unwrap().len();
    let through = |http: &Arc<Http>, disk: &Arc<Disk>| {
        let door = yo::YoDoorSecret::RecoveryKey { key: key.clone() };
        YoClient::register_through_door_db(
            Arc::new(App(http.clone())),
            disk.db(),
            vec![7; 32],
            None,
            door,
            0,
            String::new(),
        )
    };
    let broken_off = |http: &Arc<Http>, disk: &Arc<Disk>, fault: yo_tests::Fault| {
        http.fault(oyip::net::vault::VAULT, fault);
        assert!(through(http, disk).is_err());
        assert!(http.faults.lock().unwrap().is_empty(), "it broke off at the vault");
    };
    use yo_tests::Fault::{Answer, LoseAnswer};

    let (http, disk) = (Http::new(hub.url()), Disk::new());
    assert_eq!(devices(), 1);
    for _ in 0..3 {
        broken_off(&http, &disk, Answer(503));
        assert_eq!(devices(), 2, "one device, however often it is tried");
    }
    broken_off(&http, &disk, LoseAnswer);
    let new = through(&http, &disk).unwrap();
    assert_eq!((devices(), new.user_id()), (2, old.user_id()));
    assert!(new.has_vault() && new.in_vault() && new.vault_enforced());
    new.vault_sync().unwrap();
    old.vault_sync().unwrap();
    let door = new.keychain_door(vec![]).expect("it has its place in the vault");
    assert_eq!(new.keychain_door(vec![]).unwrap(), door, "the same until the app saved it");
    new.keychain_door_saved().unwrap();
    assert!(new.keychain_door_current(door.clone()));
    let held = vec![vec![], vec![1; 31], vec![1; 32], door.clone()];
    assert_eq!(new.keychain_door(held).unwrap(), door, "the one that opens the vault, beside damaged ones");
    let id = yo::keychain_door_id(door.clone()).unwrap();
    assert!(new.vault_doors().iter().any(|d| d.kind == 3 && d.id == id), "found among the vault's doors");
    assert!(yo::keychain_door_id(vec![1; 31]).is_none());

    // A sibling wrote the vault between the tries: never written over with what this device read before.
    old.vault_sync().unwrap();
    let (http, disk) = (Http::new(hub.url()), Disk::new());
    broken_off(&http, &disk, Answer(503));
    old.add_passkey_door(vec![5; 32], vec![6; 16], "MEANWHILE".into()).unwrap();
    let third = through(&http, &disk).unwrap();
    let named = |c: &YoClient| c.vault_doors().iter().any(|d| d.name.as_deref() == Some("MEANWHILE"));
    assert!(named(&third), "read anew");
    old.vault_sync().unwrap();
    assert!(named(&old), "still there");
    assert_eq!(devices(), 3, "the one that broke off is taken out");

    // Taken out at the hub meanwhile, also after a try that could not even ask for it: what is kept stays a registration
    // the hub answered, which nothing else (a link from another device) takes for one to send again.
    let (http, disk) = (Http::new(hub.url()), Disk::new());
    let before = devices();
    broken_off(&http, &disk, Answer(503));
    http.fault(oyip::net::api::LOOKUP, Answer(503));
    assert!(through(&http, &disk).is_err());
    assert!(http.faults.lock().unwrap().is_empty(), "it broke off as the device was looked for");
    let answered = disk.db().registered().unwrap();
    let number = old.own_devices().unwrap().iter().map(|d| d.number).max().unwrap();
    old.remove_device(number).unwrap();
    assert_eq!(devices(), before);
    let again = through(&http, &disk).map(|_| ()).map_err(|e| e.to_string());
    assert_eq!((answered, again), (true, Ok(())));
    assert_eq!(devices(), before + 1);
}

/// Signing in on a second phone never costs the first one its keychain door (Oy spec 2.6), in the dry run and after:
/// each has its own, kept over a start, and a new phone comes back through either.
#[test]
fn two_phones_each_keep_their_own_keychain_door() {
    yo::set_vault_scope("127.0.0.1".into(), "yo".into()).unwrap();
    for enforce in [false, true] {
        let mut c = oy_hub::config::Config::for_tests();
        c.yo_mut().add_devices = true;
        c.yo_mut().vault = true;
        c.yo_mut().vault_enforce = enforce;
        let hub = TestHub::start_with(c, "127.0.0.1:0");
        let app = || Arc::new(App(Http::new(hub.url())));
        let through = |door: yo::YoDoorSecret, disk: &Arc<Disk>| {
            YoClient::register_through_door_db(app(), disk.db(), vec![7; 32], None, door, 0, String::new()).unwrap()
        };
        let first = client(&hub, &username(name_number()), "FIRST", Disk::new());
        first.set_vault_mode(yo::vault_mode(app()).unwrap()).unwrap();
        let yo::YoMigrated::Made { keychain } = first.migrate_to_vault(None).unwrap() else { panic!("not made") };
        first.keychain_door_saved().unwrap();
        let key = first.new_vault_recovery_key().unwrap();
        let disk = Disk::new();
        let second = through(yo::YoDoorSecret::RecoveryKey { key }, &disk);
        let door = second.keychain_door(vec![]).unwrap();
        // Ended before the app saved it: the same one after a start, not another.
        drop(second);
        let second = reopen(app(), disk, vec![7; 32]).unwrap();
        assert_eq!(second.keychain_door(vec![]).unwrap(), door);
        second.keychain_door_saved().unwrap();
        first.vault_sync().unwrap();
        assert!(first.keychain_door_current(keychain.clone()), "enforced {enforce}: the first phone's still opens");
        assert_eq!(first.keychain_door(vec![keychain.clone()]).unwrap(), keychain);
        for secret in [keychain, door] {
            let phone = through(yo::YoDoorSecret::Keychain { secret }, &Disk::new());
            assert_eq!(phone.user_id(), first.user_id(), "enforced {enforce}");
        }
    }
}

/// The iPhone's turn on the state, and its line, until iOS takes the time back at a request (`left`): that one and all
/// after it fail, nothing is saved any more and no new turn is to be had.
struct UntilTaken {
    app: App,
    left: AtomicI64,
    arrives: bool,
    taken: AtomicBool,
}
impl UntilTaken {
    fn new(hub: &TestHub, left: i64, arrives: bool) -> Arc<Self> {
        let (app, left) = (App(Http::new(hub.url())), left.into());
        Arc::new(UntilTaken { app, left, arrives, taken: AtomicBool::new(false) })
    }
}
impl HttpTransport for UntilTaken {
    fn opened(&self, _: String, _: String, _: u16) {}

    fn request(&self, method: String, path: String, headers: Vec<yo::Header>, body: Vec<u8>) -> HttpResult {
        if !self.taken.load(Ordering::SeqCst) {
            if self.left.fetch_sub(1, Ordering::SeqCst) > 0 {
                return self.app.request(method, path, headers, body);
            }
            if self.arrives {
                self.app.request(method, path, headers, body);
            }
            self.taken.store(true, Ordering::SeqCst);
        }
        HttpResult { status: 0, body: Vec::new(), error: Some("time taken back".into()), headers: Vec::new() }
    }
}
impl yo::StateLock for UntilTaken {
    fn front(&self) -> bool {
        !self.taken.load(Ordering::SeqCst)
    }

    fn doing(&self, _: String) {}

    fn lock(&self) -> Result<(), yo::YoError> {
        match self.taken.load(Ordering::SeqCst) {
            true => Err(yo::YoError::Network { message: "time taken back".into() }),
            false => Ok(()),
        }
    }
    fn held(&self) -> bool {
        !self.taken.load(Ordering::SeqCst)
    }
    fn unlock(&self, _: bool) {}
}

/// iOS takes the time back at any request of a sign-in, by a new name, the account's key, a door of its vault or a link,
/// the request there or not. Tried again, it goes on: one account, one device, however often.
#[test]
fn a_sign_in_cut_off_at_any_request_stays_one_device() {
    yo::set_vault_scope("127.0.0.1".into(), "yo".into()).unwrap();
    let mut wrong = Vec::new();
    for way in ["name", "key", "door", "link"] {
        for arrives in [false, true] {
            let mut c = oy_hub::config::Config::for_tests();
            c.yo_mut().add_devices = true;
            let vault = ["door", "link"].contains(&way);
            (c.yo_mut().vault, c.yo_mut().vault_enforce) = (vault, vault);
            let hub = TestHub::start_with(c, "127.0.0.1:0");
            for cut in 0.. {
                assert!(cut < 80, "{way}: never through");
                let name = username(name_number());
                let old = (way != "name").then(|| client(&hub, &name, "OLD", Disk::new()));
                let app = || Arc::new(App(Http::new(hub.url())));
                let (mut door, mut linked) = (None, None);
                if let Some(old) = old.as_ref().filter(|_| vault) {
                    old.set_vault_mode(yo::vault_mode(app()).unwrap()).unwrap();
                    old.migrate_to_vault(None).unwrap();
                    door = Some(old.new_vault_recovery_key().unwrap());
                    if way == "link" {
                        let request = yo::link_start(app()).unwrap();
                        old.link_approve(yo::link_offer(request.text.clone()).unwrap()).unwrap();
                        linked = yo::link_wait(app(), request, 5).unwrap();
                    }
                }
                // Whole and random: two names with one key would be one account.
                let new = || (0..4).flat_map(|_| random_u64().to_le_bytes()).collect();
                let secret = old.as_ref().map_or_else(new, |old| old.account_secret());
                let disk = Disk::new();
                let sign_in = |phone: Arc<UntilTaken>| match way {
                    "door" => {
                        let door = yo::YoDoorSecret::RecoveryKey { key: door.clone().unwrap() };
                        let lock: Option<Arc<dyn yo::StateLock>> = Some(phone.clone());
                        YoClient::register_through_door_db(phone, disk.db(), vec![7; 32], lock, door, 0, String::new())
                    }
                    "link" => {
                        let (l, v) = (linked.as_ref().unwrap(), linked.as_ref().unwrap().vault.as_ref().unwrap());
                        let linked = yo::YoLinked {
                            username: l.username.clone(),
                            account_secret: l.account_secret.clone(),
                            legacy_storage_key: l.legacy_storage_key.clone(),
                            vault: Some(yo::YoLinkedVault {
                                user_id: v.user_id.clone(),
                                vault_key: v.vault_key.clone(),
                                admit: v.admit.clone(),
                                mailbox_seed: v.mailbox_seed.clone(),
                            }),
                        };
                        let lock: Option<Arc<dyn yo::StateLock>> = Some(phone.clone());
                        YoClient::register_linked_db(phone, disk.db(), vec![7; 32], lock, linked, 0, String::new())
                    }
                    _ => {
                        let (lock, secret): (Option<Arc<dyn yo::StateLock>>, _) = (Some(phone.clone()), secret.clone());
                        let (db, name, push) = (disk.db(), name.clone(), String::new());
                        YoClient::register_username_db(
                            phone,
                            db,
                            vec![7; 32],
                            lock,
                            name,
                            Some(secret),
                            None,
                            None,
                            None,
                            0,
                            push,
                            None,
                        )
                    }
                };
                // Twice at the same request, then to its end.
                let first = UntilTaken::new(&hub, cut, arrives);
                let mut done = sign_in(first.clone());
                let cut_off = first.taken.load(Ordering::SeqCst);
                if done.is_err() {
                    done = sign_in(UntilTaken::new(&hub, cut, arrives));
                }
                if done.is_err() {
                    done = sign_in(UntilTaken::new(&hub, i64::MAX, false));
                }
                let at = format!("{way}, cut at {cut}, arrives {arrives}");
                match done {
                    Err(error) => wrong.push(format!("{at}: {error}")),
                    Ok(new) => {
                        let user = old.as_ref().map_or_else(|| new.user_id(), |old| old.user_id());
                        // Asked by a client of its own line: the first one's may be cut off by now.
                        drop(new);
                        let phone = YoClient::open_db(app(), disk.db(), vec![7; 32], false, None).unwrap();
                        let devices = phone.own_devices().unwrap().len();
                        let expected = if old.is_some() { 2 } else { 1 };
                        if (devices, phone.user_id()) != (expected, user) {
                            wrong.push(format!("{at}: {devices} devices"));
                        }
                        if vault {
                            for client in [&phone, old.as_ref().unwrap(), &phone] {
                                client.vault_sync().unwrap();
                            }
                            if !phone.has_vault() {
                                wrong.push(format!("{at}: not in the vault"));
                            }
                        }
                    }
                }
                if !cut_off {
                    eprintln!("{way}, arrives {arrives}: {cut} requests");
                    break;
                }
            }
        }
    }
    assert!(wrong.is_empty(), "{} wrong:\n{}", wrong.len(), wrong.join("\n"));
}

/// A full account with a vault: the old phone removes a device before it lets the new one in, which then joins at once
/// with its code. Let in without that, it is refused and its code is used up.
#[test]
fn a_device_removed_before_the_link_makes_room_at_once() {
    yo::set_vault_scope("127.0.0.1".into(), "yo".into()).unwrap();
    let mut c = oy_hub::config::Config::for_tests();
    c.yo_mut().add_devices = true;
    (c.yo_mut().vault, c.yo_mut().vault_enforce) = (true, true);
    let hub = TestHub::start_with(c, "127.0.0.1:0");
    let app = || Arc::new(App(Http::new(hub.url())));
    let old = client(&hub, &username(name_number()), "OLD", Disk::new());
    old.set_vault_mode(yo::vault_mode(app()).unwrap()).unwrap();
    old.migrate_to_vault(None).unwrap();
    let link = || {
        let request = yo::link_start(app()).unwrap();
        old.link_approve(yo::link_offer(request.text.clone()).unwrap()).unwrap();
        let linked = yo::link_wait(app(), request, 5).unwrap().expect("the bundle");
        YoClient::register_linked_db(app(), Disk::new().db(), vec![7; 32], None, linked, 0, String::new())
    };
    let others: Vec<_> = (2..=16).map(|_| link().unwrap()).collect();
    assert!(matches!(link(), Err(yo::YoError::DeviceLimit { .. })), "full: refused at the end");
    old.remove_device(others[0].device_number()).unwrap();
    let new = link().unwrap();
    assert_eq!(new.user_id(), old.user_id());
    assert_eq!(old.own_devices().unwrap().len(), 16);
    assert!(matches!(others[0].sync(0), Err(yo::YoError::Replaced)));
}

/// Before a device goes for a new one's place the code is asked about: an open one stays open, one answered, taken or
/// unknown to the hub is told, on a hub with the vault and one without.
#[test]
fn a_code_is_checked_before_a_device_goes_for_it() {
    yo::set_vault_scope("127.0.0.1".into(), "yo".into()).unwrap();
    for vault in [false, true] {
        let mut c = oy_hub::config::Config::for_tests();
        c.yo_mut().add_devices = true;
        (c.yo_mut().vault, c.yo_mut().vault_enforce) = (vault, vault);
        let hub = TestHub::start_with(c, "127.0.0.1:0");
        let app = || Arc::new(App(Http::new(hub.url())));
        let old = client(&hub, &username(name_number()), "OLD", Disk::new());
        if vault {
            old.set_vault_mode(yo::vault_mode(app()).unwrap()).unwrap();
            old.migrate_to_vault(None).unwrap();
        }
        let check = |text: &str| old.link_check(yo::link_offer(text.into()).unwrap());
        let approve = |text: &str| old.link_approve(yo::link_offer(text.into()).unwrap()).unwrap();

        let request = yo::link_start(app()).unwrap();
        let text = request.text.clone();
        assert_eq!(request.pq, vault);
        check(&text).unwrap();
        check(&text).unwrap();
        approve(&text);
        yo::link_wait(app(), request, 5).unwrap().expect("the bundle, the checks took nothing");
        assert!(matches!(check(&text), Err(yo::YoError::Refused { status: 404 })), "taken");

        let answered = yo::link_start(app()).unwrap().text;
        approve(&answered);
        assert!(matches!(check(&answered), Err(yo::YoError::Refused { status: 409 })), "answered");

        let mut unknown = yo::link_offer(text).unwrap();
        unknown.id = "A".repeat(22);
        assert!(matches!(old.link_check(unknown), Err(yo::YoError::Refused { status: 404 })), "none such");
    }
}

/// What a device knows by itself of its account's vault, for the synced keychain item: linked into one, also with the
/// answer lost, the app started again and no hub in reach. An account without a vault, and one in the dry run, never.
#[test]
fn a_device_linked_into_a_vault_knows_it_after_a_lost_answer() {
    yo::set_vault_scope("127.0.0.1".into(), "yo".into()).unwrap();
    for (vault, enforce) in [(false, false), (true, false), (true, true)] {
        let mut c = oy_hub::config::Config::for_tests();
        c.yo_mut().add_devices = true;
        c.yo_mut().vault = vault;
        c.yo_mut().vault_enforce = enforce;
        let hub = TestHub::start_with(c, "127.0.0.1:0");
        let app = || Arc::new(App(Http::new(hub.url())));
        let away = || Arc::new(Cut { app: App(Http::new(hub.url())), arrives: false, cut: true.into() });
        let old_disk = Disk::new();
        let old = client(&hub, &username(name_number()), "OLD", old_disk.clone());
        assert!(!old.in_vault(), "a new account: its key goes in at once");
        old.set_vault_mode(yo::vault_mode(app()).unwrap()).unwrap();
        old.migrate_to_vault(None).unwrap();
        assert_eq!((old.has_vault(), old.in_vault()), (vault, enforce));
        drop(old);
        let old = reopen(app(), old_disk, vec![7; 32]).unwrap();
        assert_eq!(old.in_vault(), enforce, "off once, off for good");
        let request = yo::link_start(app()).unwrap();
        old.link_approve(yo::link_offer(request.text.clone()).unwrap()).unwrap();
        let linked = yo::link_wait(app(), request, 5).unwrap().expect("the bundle");
        assert_eq!(linked.vault.is_some(), enforce, "the hub hands out the vault's links only then");
        if !enforce {
            // As before: the item of before stays the account's, whoever writes it, and opens it.
            let name = linked.username.clone();
            let secret = Some(linked.account_secret.clone());
            let new = register_on(app(), Disk::new(), vec![7; 32], name, secret, None, None, 0, String::new()).unwrap();
            new.set_vault_mode(yo::vault_mode(app()).unwrap()).unwrap();
            new.vault_sync().unwrap();
            assert!(!new.in_vault(), "it writes its key, the account's");
            assert_eq!((new.user_id(), new.account_secret()), (old.user_id(), old.account_secret()));
            continue;
        }
        let disk = Disk::new();
        let line = Arc::new(Cut { app: App(Http::new(hub.url())), arrives: true, cut: Default::default() });
        assert!(YoClient::register_linked_db(line, disk.db(), vec![7; 32], None, linked, 0, String::new()).is_err());
        let new = reopen(app(), disk.clone(), vec![7; 32]).unwrap();
        assert!(!new.has_vault() && !new.vault_enforced(), "it holds nothing of the vault yet");
        assert!(new.in_vault());
        drop(new);
        assert!(reopen(away(), disk, vec![7; 32]).unwrap().in_vault(), "started again without the hub");
    }
}

/// The app killed after the lost answer (a watch): its next start finishes the link without the bundle's vault key. It
/// comes into the vault by the `vault_sync` of each start, which must not ask first whether it has one.
#[test]
fn a_v2_link_finished_at_a_start_comes_into_the_vault_later() {
    let config = {
        let mut c = oy_hub::config::Config::for_tests();
        c.yo_mut().add_devices = true;
        c.yo_mut().vault = true;
        c.yo_mut().vault_enforce = true;
        c
    };
    let hub = TestHub::start_with(config, "127.0.0.1:0");
    let app = || Arc::new(App(Http::new(hub.url())));
    yo::set_vault_scope("127.0.0.1".into(), "yo".into()).unwrap();
    let old = client(&hub, &username(name_number()), "OLD", Disk::new());
    old.migrate_to_vault(None).unwrap();
    let request = yo::link_start(app()).unwrap();
    old.link_approve(yo::link_offer(request.text.clone()).unwrap()).unwrap();
    let linked = yo::link_wait(app(), request, 5).unwrap().expect("the bundle");
    let disk = Disk::new();
    let line = Arc::new(Cut { app: App(Http::new(hub.url())), arrives: true, cut: Default::default() });
    assert!(YoClient::register_linked_db(line, disk.db(), vec![7; 32], None, linked, 0, String::new()).is_err());
    let start = || reopen(app(), disk.clone(), vec![7; 32]).unwrap();
    let watch = start();
    assert!(!watch.has_vault(), "the bundle is gone, the vault key with it");
    watch.vault_sync().unwrap();
    assert!(!watch.has_vault(), "offered, nobody let it in yet");
    drop(watch);
    old.vault_sync().unwrap();
    let watch = start();
    watch.vault_sync().unwrap();
    assert!(watch.has_vault());
}

/// An opening that cannot ask decides nothing: offline, or a hub that answers `429` or `5xx` to either question, leaves
/// a link and a new account alike as they are, sends no registration, and says so; the next one goes on.
#[test]
fn an_opening_without_the_hubs_answer_leaves_a_registration_as_it_is() {
    let config = {
        let mut c = oy_hub::config::Config::for_tests();
        c.yo_mut().add_devices = true;
        c
    };
    let hub = TestHub::start_with(config, "127.0.0.1:0");
    let n = name_number();
    let (name, fresh) = (username(n), username(n + 1));
    let old = client(&hub, &name, "OLD", Disk::new());
    for (name, secret) in [(&name, Some(old.account_secret())), (&fresh, None)] {
        let disk = Disk::new();
        let line = Arc::new(Cut { app: App(Http::new(hub.url())), arrives: false, cut: Default::default() });
        let made = register_on(line, disk.clone(), vec![7; 32], name.clone(), secret, None, None, 0, "".into());
        assert!(matches!(made, Err(yo::YoError::Network { .. })));
        let offline = reopen(Arc::new(App(Http::new("http://127.0.0.1:9".into()))), disk.clone(), vec![7; 32]);
        let offline = offline.map(|_| ()).unwrap_err();
        assert!(matches!(offline, yo::YoError::Network { .. }) && yo::retry_later(&offline), "{offline:?}");
        for question in ["/v1/devices", "/v1/username"] {
            for status in [429, 500, 503] {
                let http = Http::new(hub.url());
                http.fault(question, yo_tests::Fault::Answer(status));
                let error = reopen(Arc::new(App(http.clone())), disk.clone(), vec![7; 32]).map(|_| ()).unwrap_err();
                assert!(matches!(error, yo::YoError::Refused { status: s } if s == status), "{question}: {error:?}");
                assert!(yo::retry_later(&error));
                let sent = http.sent.lock().unwrap();
                assert!(!sent.iter().any(|(_, path, _)| path.starts_with("/v1/register")), "{question} {status}");
                assert!(disk.db().has_state().unwrap(), "{question} {status}: nothing is discarded");
            }
        }
        let later = reopen(Arc::new(App(Http::new(hub.url()))), disk.clone(), vec![7; 32]);
        match name == &fresh {
            true => assert_eq!(later.unwrap().username().as_deref(), Some(fresh.as_str())),
            false => assert!(matches!(later, Err(yo::YoError::State)) && !disk.db().has_state().unwrap()),
        }
    }
    assert_eq!(old.own_devices().unwrap().len(), 1);
}

/// A full account (`DeviceLimit`) leaves nothing a later start could finish, however the device came: the page that can
/// choose a device to go has it in memory (`register_replacing_db`).
#[test]
fn a_refused_link_is_not_finished_by_the_next_start() {
    let config = {
        let mut c = oy_hub::config::Config::for_tests();
        c.yo_mut().add_devices = true;
        c
    };
    let hub = TestHub::start_with(config, "127.0.0.1:0");
    let app = || Arc::new(App(Http::new(hub.url())));
    let name = username(name_number());
    let old = client(&hub, &name, "OLD", Disk::new());
    let secret = old.account_secret();
    let join = |disk: &Arc<Disk>| {
        register_on(app(), disk.clone(), vec![7; 32], name.clone(), Some(secret.clone()), None, None, 0, "".into())
    };
    // Its request lost, and by the next start the account is full.
    let late = Disk::new();
    let line = Arc::new(Cut { app: App(Http::new(hub.url())), arrives: false, cut: Default::default() });
    let made =
        register_on(line, late.clone(), vec![7; 32], name.clone(), Some(secret.clone()), None, None, 0, "".into());
    assert!(matches!(made, Err(yo::YoError::Network { .. })));
    for _ in 2..=16 {
        join(&Disk::new()).unwrap();
    }
    let refused = Disk::new();
    assert!(matches!(join(&refused), Err(yo::YoError::DeviceLimit { .. })));
    assert!(matches!(join(&late), Err(yo::YoError::DeviceLimit { .. })), "tried again by the person");
    for disk in [&refused, &late] {
        assert!(!disk.db().has_state().unwrap(), "nothing for the next start to finish");
        assert!(matches!(reopen(app(), disk.clone(), vec![7; 32]), Err(yo::YoError::State)));
    }
    assert_eq!(old.own_devices().unwrap().len(), 16, "nothing of them at the hub");
}

/// The approving app was killed before the new device was there: `DeviceAdded` tells it all the same, also of a watch
/// or a CLI, which only sync (no `maintenance` of theirs).
#[test]
fn a_device_that_only_syncs_is_told_of_after_a_restart() {
    let config = {
        let mut c = oy_hub::config::Config::for_tests();
        c.yo_mut().add_devices = true;
        c
    };
    let hub = TestHub::start_with(config, "127.0.0.1:0");
    let app = || Arc::new(App(Http::new(hub.url())));
    let name = username(name_number());
    let disk = Disk::new();
    let old = client(&hub, &name, "OLD", disk.clone());
    old.maintenance().unwrap();
    let secret = Some(old.account_secret());
    old.close();
    let watch = register_on(app(), Disk::new(), vec![7; 32], name, secret, None, None, 0, "".into()).unwrap();
    watch.sync(0).unwrap();
    let old = reopen(app(), disk, vec![7; 32]).unwrap();
    let mut events = old.sync(0).unwrap();
    events.extend(old.maintenance().unwrap());
    assert!(events.iter().any(|e| matches!(e, YoEvent::DeviceAdded { .. })), "told of it");
    assert!(old.device_joined().unwrap());
}

/// A linked device shows the account's services as the old one does: "/" and the name, without asking the hub about
/// every friend. A friend added by its id alone has the name its connection keeps.
#[test]
fn a_linked_device_knows_the_services_among_its_friends() {
    let config = {
        let mut c = oy_hub::config::Config::for_tests();
        c.yo_mut().add_devices = true;
        c
    };
    let hub = TestHub::start_with(config, "127.0.0.1:0");
    let app = || Arc::new(App(Http::new(hub.url())));
    let n = name_number();
    let service = |name: &str| {
        let push = yo_core::Push { platform: 0, token: Vec::new().into() };
        let mut bot = yo_core::Client::register_username(Http::new(hub.url()), name, None, None, push).unwrap();
        bot.set_bot(true).unwrap();
        bot
    };
    let (lights, gpt, anna) = (format!("Lights{n}"), format!("GPT{n}"), format!("Anna{n}"));
    let (a, b, c) = (service(&lights), service(&gpt), client(&hub, &anna, "ANNA", Disk::new()));
    let (a, b) = (a.user_id().to_string(), b.user_id().to_string());
    let old = client(&hub, &username(n), "OLD", Disk::new());
    for name in [&lights, &anna] {
        let who = old.whois(name.clone()).unwrap().expect("on Yo");
        old.set_friend(who.user, Some(name.clone()), None).unwrap();
    }
    // Connected with another service: the connection alone says that it is one, and its name.
    old.connect_service(gpt.clone(), oyip::b64(&[9; 32])).unwrap();
    old.set_friend(b.clone(), None, None).unwrap();
    old.write_storage().unwrap();
    old.maintenance().unwrap();

    let secret = Some(old.account_secret());
    let new = register_on(app(), Disk::new(), vec![7; 32], username(n), secret, None, None, 0, "".into()).unwrap();
    new.maintenance().unwrap();
    for (device, friends) in
        [("old", old.friends()), ("new", new.friends()), ("page", new.friends_page(None, 9).unwrap().friends)]
    {
        let of = |user: String| friends.iter().find(|f| f.user == user).unwrap_or_else(|| panic!("{device}"));
        assert!(of(a.clone()).bot, "{device}: a service by its lookup");
        assert!(of(b.clone()).bot, "{device}: a service by its connection");
        assert_eq!(of(b.clone()).name.as_deref(), Some(gpt.as_str()), "{device}");
        assert!(!of(c.user_id()).bot, "{device}: a person");
    }
    // A contact this device could not look up: only the storage says that it is a service.
    let mut bot = service(&format!("Ben{n}"));
    let ben = bot.user_id().to_string();
    old.whois(format!("Ben{n}")).unwrap().expect("on Yo");
    old.set_friend(ben.clone(), None, None).unwrap();
    old.write_storage().unwrap();
    old.maintenance().unwrap();
    let http = Http::new(hub.url());
    (0..99).for_each(|_| http.fault("/v1/lookup", yo_tests::Fault::Answer(503)));
    let (line, secret) = (Arc::new(App(http)), Some(old.account_secret()));
    let new = register_on(line, Disk::new(), vec![7; 32], username(n), secret, None, None, 0, "".into()).unwrap();
    bot.send_yo(&new.user_id()).unwrap();
    new.sync(0).unwrap();
    let _ = new.maintenance(); // ends at a lookup, the storage read before it
    assert!(new.contacts().iter().find(|c| c.user == ben).expect("a contact").bot, "the list");
    assert!(new.contact(ben.clone()).unwrap().expect("a contact").bot, "one");
    let page = new.contacts_page(None, 9).unwrap().contacts;
    assert!(page.iter().find(|c| c.user == ben).expect("a contact").bot, "a page");
}

/// Sign-out's "stop waking this phone" (`YoClient::push_off`, `push_off_parked`): unconfirmed offline, the state kept
/// aside asks again until the hub confirms; then no push comes for the signed-out device.
#[test]
fn sign_out_stops_the_pushes_at_once_or_from_the_state_kept_aside() {
    let hub = crate::push::hub();
    let n = name_number();
    let (pa, pb, pc) = (username(n), username(n + 1), username(n + 2));
    let live = || Arc::new(App(Http::new(hub.url())));
    let dead = || Arc::new(App(Http::new("http://127.0.0.1:9".into())));
    let a = client(&hub, &pa, "A", Disk::new());
    let pushes_to = |token: &str| {
        let url = format!("https://api.push.apple.com/3/device/{token}");
        hub.push.sent.lock().unwrap().iter().filter(|r| r.url == url).count()
    };
    let woken = |token: &str, count: usize| {
        let start = std::time::Instant::now();
        while pushes_to(token) < count && start.elapsed() < std::time::Duration::from_secs(3) {
            std::thread::sleep(std::time::Duration::from_millis(20));
        }
        pushes_to(token)
    };
    // B: an iPhone signing out offline (APNs tokens are hex: the hub refuses others). Not confirmed; its state kept
    // aside (a copy of the files).
    let disk = Disk::new();
    let b = shared_client(live(), &disk, &pb, None);
    b.set_push(oyip::net::api::PUSH_APNS, "b1b2b3".into()).unwrap();
    let offline = YoClient::open_db(dead(), disk.db(), vec![7; 32], false, Some(Process::new(&disk))).unwrap();
    assert!(!offline.push_off(), "offline: not confirmed");
    // A consistent snapshot while the app's client still has the database open (WAL and all).
    let aside = Disk::new();
    yo::state_snapshot(disk.path(), aside.path()).unwrap();
    assert!(!std::path::Path::new(&format!("{}-wal", aside.path())).exists(), "one file");
    assert!(!yo::push_off_parked(dead(), aside.db(), vec![7; 32]), "still offline: kept");
    a.send_yo(pb.clone()).unwrap();
    assert_eq!(woken("b1b2b3", 1), 1, "the hub still wakes it");
    // Online again: the copy asks, the hub confirms, and the signed-out device is woken no more.
    assert!(yo::push_off_parked(live(), aside.db(), vec![7; 32]), "confirmed: the copy can go");
    a.send_yo(pb.clone()).unwrap();
    std::thread::sleep(std::time::Duration::from_millis(300));
    assert_eq!(pushes_to("b1b2b3"), 1, "no push after the sign-out went through");
    // A copy no key opens never will: done with it, not tried for ever.
    assert!(yo::push_off_parked(live(), aside.db(), vec![8; 32]));
    // C: online at sign-out, confirmed at once.
    let c = shared_client(live(), &Disk::new(), &pc, None);
    c.set_push(oyip::net::api::PUSH_APNS, "c1c2c3".into()).unwrap();
    assert!(c.push_off());
    a.send_yo(pc.clone()).unwrap();
    std::thread::sleep(std::time::Duration::from_millis(300));
    assert_eq!(pushes_to("c1c2c3"), 0);
    // A closed client never asked: not taken for done.
    c.close();
    assert!(!c.push_off());
}

/// A received photo acknowledged by each device once it is stored (spec 4.3), as the apps do: a group's stays for the
/// members that have not yet, goes after the last; an acknowledgement again (a lost answer) is no error.
#[test]
fn the_app_layer_acknowledges_a_stored_group_photo_per_member() {
    let hub = TestHub::start();
    let n = name_number();
    let (pa, pb, pc) = (username(n), username(n + 1), username(n + 2));
    let a = client(&hub, &pa, "ALICE", Disk::new());
    let b = client(&hub, &pb, "BOB", Disk::new());
    let c = client(&hub, &pc, "CARL", Disk::new());
    let id = a.create_group("FAMILY".into(), vec![b.user_id(), c.user_id()]).unwrap().id;
    drain(&b);
    drain(&c);
    let photo = b"JPEG".repeat(1000);
    let sealed = yo::seal_media(photo.clone(), 40, 30).unwrap();
    let group = || yo::SendTarget::Group { id: id.clone() };
    a.upload_media_to(group(), sealed.media.clone(), sealed.ciphertext).unwrap();
    a.send(group(), MessageKind::Photo { media: sealed.media.clone() }).unwrap();
    let received = |x: &YoClient| {
        drain(x)
            .into_iter()
            .find_map(|e| match e {
                YoEvent::GroupMessage { kind: MessageKind::Photo { media }, .. } => Some(media),
                _ => None,
            })
            .expect("the group's photo")
    };
    let (for_b, for_c) = (received(&b), received(&c));
    assert_eq!(b.fetch_media(for_b.clone()).unwrap(), Some(photo.clone()));
    b.ack_media(for_b.id.clone()).unwrap();
    assert_eq!(c.fetch_media(for_c.clone()).unwrap(), Some(photo), "one member's acknowledgement: still there");
    c.ack_media(for_c.id.clone()).unwrap();
    assert_eq!(b.fetch_media(for_b.clone()).unwrap(), None, "acknowledged by every member: gone");
    b.ack_media(for_b.id).unwrap();
}

/// The notification service's memory with many contacts (spec: its limit is about 24 MB on iOS), as it runs: a process
/// of its own opens the app's state as a guest (on demand), takes in one Yo, marks the requests and names the sender.
/// `OY_NSE_CONTACTS=1000 cargo test --release -p yo-tests --test e2e nse_memory -- --ignored --nocapture`; each line
/// `NSE {step} peak/now/anon MB`. `OY_NSE_WHOLE=1` instead reads the state whole, as the service did before.
#[test]
#[ignore = "a measurement"]
fn nse_memory_with_many_contacts() {
    let peak = || {
        let status = std::fs::read_to_string("/proc/self/status").unwrap();
        let kb = |name: &str| {
            let line = status.lines().find_map(|l| l.strip_prefix(name)).unwrap().to_owned();
            line.trim().trim_end_matches("kB").trim().parse::<u64>().unwrap()
        };
        format!(
            "{:.1}/{:.1}/{:.1}",
            kb("VmHWM:") as f64 / 1024.0,
            kb("VmRSS:") as f64 / 1024.0,
            kb("RssAnon:") as f64 / 1024.0
        )
    };
    if let (Ok(path), Ok(hub)) = (std::env::var("OY_NSE_DB"), std::env::var("OY_NSE_HUB")) {
        println!("NSE start {}", peak());
        let started = std::time::Instant::now();
        if std::env::var_os("OY_NSE_WHOLE").is_some() {
            let db = yo_core::statedb::StateDb::open_fresh(&path, [7; 32], Arc::new(|_| {})).unwrap();
            let loaded = db.load::<yo_core::Content>(None, &[7; 32]).unwrap();
            println!("NSE whole {} {} ms", peak(), started.elapsed().as_millis());
            drop(loaded);
            return;
        }
        let db = yo_tests::Disk::open_at(&path);
        let g = YoClient::open_db(Arc::new(App(Http::new(hub))), db, vec![7; 32], true, None).unwrap();
        println!("NSE opened {} {} ms", peak(), started.elapsed().as_millis());
        let events = g.sync(0).unwrap();
        let from = events.iter().find_map(|e| match e {
            YoEvent::Message { user, .. } => Some(user.clone()),
            _ => None,
        });
        let requests = g.request_users().unwrap();
        let name = from.as_ref().and_then(|user| g.contact(user.clone()).unwrap()).map(|c| c.handles);
        println!(
            "NSE synced {} {} ms ({} events, {} requests, sender {name:?})",
            peak(),
            started.elapsed().as_millis(),
            events.len(),
            requests.len()
        );
        assert!(from.is_some(), "the Yo came");
        return;
    }
    let n: usize = std::env::var("OY_NSE_CONTACTS").ok().and_then(|n| n.parse().ok()).unwrap_or(1000);
    let hub = TestHub::start();
    let base = name_number();
    let (pa, pb) = (username(base), username(base + 1));
    let disk = Disk::new();
    let a = shared_client(Arc::new(App(Http::new(hub.url()))), &disk, &pa, Some("ALICE"));
    let b = client(&hub, &pb, "BOB", Disk::new());
    a.send_yo(pb.clone()).unwrap();
    drain(&b);
    // The account's many contacts, each with a session and what was sent to it, written into its state.
    {
        let db = yo_core::statedb::StateDb::open_fresh(disk.path(), [7; 32], Arc::new(|_| {})).unwrap();
        let yo_core::statedb::Loaded::Newer { word, mut state, mut records } =
            db.load::<yo_core::Content>(None, &[7; 32]).unwrap()
        else {
            panic!()
        };
        for i in 0..n {
            let user = yo_core::state::hex(&oyip::sha256(format!("contact{i}").as_bytes())[..16]);
            let key = oyip::sha256(user.as_bytes());
            let contact = yo_core::state::Contact {
                account_key: key,
                handles: vec![format!("person{i:05}")],
                devices: vec![yo_core::state::Slot { key, slot: 1 }],
                chat: true,
                accepted: i % 10 != 0,
                profile_key: Some(key),
                sent: (0..7u8).map(|k| vec![k; 200]).collect(),
                ..Default::default()
            };
            state.contacts.insert(user.clone(), contact);
            records.insert(format!("s/{user}.1"), vec![(i % 251) as u8; 4200]);
            records.insert(format!("i/{user}"), vec![5; 33]);
        }
        let store = yo_core::statedb::DbStore::new(Arc::new(db), Some(word), None);
        yo_core::Store::save_state(&store, &state, records).unwrap();
    }
    // And as many friends, as the app adds them.
    for i in 0..n {
        let user = yo_core::state::hex(&oyip::sha256(format!("contact{i}").as_bytes())[..16]);
        a.set_friend(user, Some(format!("Friend {i}")), Some((i % 8) as u8)).unwrap();
    }
    a.write_storage().unwrap();
    b.send_yo(pa.clone()).unwrap();
    let size = std::fs::metadata(disk.path()).map(|m| m.len() >> 20).unwrap_or(0);
    for whole in [false, true] {
        let mut run = std::process::Command::new(std::env::current_exe().unwrap());
        run.args(["--ignored", "--exact", "bindings::nse_memory_with_many_contacts", "--nocapture"])
            .env("OY_NSE_DB", disk.path())
            .env("OY_NSE_HUB", hub.url());
        if whole {
            run.env("OY_NSE_WHOLE", "1");
        }
        let out = run.output().unwrap();
        let text = String::from_utf8_lossy(&out.stdout);
        for line in text.lines().filter(|l| l.starts_with("NSE")) {
            println!("{n} contacts, db {size} MB: {line}");
        }
        assert!(out.status.success(), "{}", String::from_utf8_lossy(&out.stderr));
    }
}

/// "Accept and Yo" online, the inbox read meanwhile as the apps do: the Yo is with the hub, the bar never says "Waiting to
/// Send". It did where the Yo was queued behind the key of the yes, on its way in the inbox's thread.
#[test]
fn a_yes_and_its_yo_do_not_wait_online() {
    let hub = TestHub::start();
    let base = name_number();
    let pa = username(base);
    let a = client(&hub, &pa, "ALICE", Disk::new());
    let done = std::sync::atomic::AtomicBool::new(false);
    std::thread::scope(|threads| {
        threads.spawn(|| {
            while !done.load(std::sync::atomic::Ordering::Relaxed) {
                _ = a.sync(1);
            }
        });
        let mut waited = Vec::new();
        for n in 0..10 {
            let b = client(&hub, &username(base + 1 + n), "BOB", Disk::new());
            b.send_yo(pa.clone()).unwrap();
            let asks = || a.request_users().unwrap().contains(&b.user_id());
            for _ in 0..200 {
                if asks() {
                    break;
                }
                std::thread::sleep(std::time::Duration::from_millis(50));
            }
            assert!(asks(), "the request came");
            a.accept(b.user_id()).unwrap();
            a.send_yo(b.user_id()).unwrap();
            if a.send_waits(yo::SendTarget::Contact { id: b.user_id() }).is_some() || a.waiting_unheld() > 0 {
                waited.push(n);
            }
        }
        done.store(true, std::sync::atomic::Ordering::Relaxed);
        assert!(waited.is_empty(), "said to wait: {waited:?}");
    });
}

/// A Yo the core took and the hub did not: `send` succeeds, `send_waits` says it waits, to a friend however named and to
/// a group nobody of got it yet; none once the hub has it.
#[test]
fn a_yo_the_hub_does_not_have_yet_waits_and_is_not_sent() {
    use yo::SendTarget;
    let hub = TestHub::start();
    let n = name_number();
    let (pa, pb, pc) = (username(n), username(n + 1), username(n + 2));
    let http = Http::new(hub.url());
    let a = shared_client(Arc::new(App(http.clone())), &Disk::new(), &pa, Some("ALICE"));
    let b = client(&hub, &pb, "BOB", Disk::new());
    let c = client(&hub, &pc, "CAROL", Disk::new());
    let to = |id: &str| SendTarget::Contact { id: id.to_owned() };
    for (other, name) in [(&b, &pb), (&c, &pc)] {
        a.send(to(name), MessageKind::Yo).unwrap();
        assert!(a.send_waits(to(&other.user_id())).is_none(), "the hub has it");
        drain(other);
        other.accept(a.user_id()).unwrap();
    }
    let id = a.create_group("FAMILY".into(), vec![b.user_id(), c.user_id()]).unwrap().id;
    let group = || SendTarget::Group { id: id.clone() };
    drain(&a);
    a.send(group(), MessageKind::Yo).unwrap();
    a.deliver().unwrap();
    assert!(a.send_waits(group()).is_none());

    *http.base.write().unwrap() = "http://127.0.0.1:9".into();
    a.send(to(&b.user_id()), MessageKind::Yo).expect("the core has it");
    let wait = a.send_waits(to(&b.user_id())).expect("the hub does not");
    assert!(wait.queued && wait.text == yo_ui::Text::WaitingToSend);
    assert!(a.send_waits(to(&pb)).is_some(), "by its name too");
    assert!(a.send_waits(to(&c.user_id())).is_none(), "nothing to C");
    assert!(a.send_waits(group()).is_none(), "nor to the group");
    a.send(group(), MessageKind::Yo).unwrap();
    assert!(a.send_waits(group()).is_some(), "nobody in it has it");

    *http.base.write().unwrap() = hub.url();
    // B's inbox takes nothing yet, C's does: the group's reached someone.
    let deliver = |user: &str| oyip::net::api::deliver_path(&yo_tests::user_id(user));
    for _ in 0..4 {
        http.fault(&deliver(&b.user_id()), yo_tests::Fault::Answer(507));
    }
    a.deliver().unwrap();
    assert!(a.send_waits(to(&b.user_id())).is_some());
    assert!(a.send_waits(group()).is_none(), "C has it");
}

/// Where the outbox cannot be read (iOS took the access back just after a send), nobody says "Sent".
#[test]
fn a_send_waits_where_nobody_can_know() {
    use std::sync::atomic::{AtomicBool, Ordering};
    struct Door(AtomicBool);
    impl yo::StateAccess for Door {
        fn begin(&self) -> bool {
            self.0.load(Ordering::Relaxed)
        }
        fn end(&self) {}
    }
    let hub = TestHub::start();
    let (disk, open) = (Disk::new(), Arc::new(Door(AtomicBool::new(true))));
    let b = client(&hub, &username(name_number()), "BOB", Disk::new());
    let db = disk.db();
    db.set_access(open.clone());
    let a = YoClient::register_username_db(
        Arc::new(App(Http::new(hub.url()))),
        db,
        vec![7; 32],
        Some(Process::new(&disk)),
        username(name_number()),
        None,
        None,
        None,
        None,
        0,
        String::new(),
        None,
    )
    .unwrap();
    let to_b = || yo::SendTarget::Contact { id: b.user_id() };
    assert!(a.send_waits(to_b()).is_none());
    open.0.store(false, Ordering::Relaxed);
    assert!(a.send_waits(to_b()).is_some());
}

/// Blocking says nothing to the blocked one (core/SPEC.md 3.3): whatever they do, their app is told what it is told of a
/// friend whose phone is off. One Yo or many, a photo, without a network, days later, over a restart.
#[test]
fn a_block_looks_like_a_phone_that_is_off() {
    use yo::{SendTarget, YoUndelivered};
    const HOUR: u64 = 60 * 60 * 1000;
    let steps = |blocked: bool| -> Vec<String> {
        let hub = TestHub::start();
        let n = name_number();
        let ha = Http::new(hub.url());
        let a = shared_client(Arc::new(App(ha.clone())), &Disk::new(), &username(n), Some("ALICE"));
        let b = client(&hub, &username(n + 1), "BOB", Disk::new());
        a.send(SendTarget::Contact { id: username(n + 1) }, MessageKind::Yo).unwrap();
        drain(&b);
        b.accept(a.user_id()).unwrap();
        drain(&a);
        drain(&b);
        if blocked {
            b.set_blocked(a.user_id(), true).unwrap();
            b.maintenance().unwrap();
        }
        let skew = Arc::new(std::sync::atomic::AtomicU64::new(0));
        let clock = skew.clone();
        a.core_for_tests(|c| {
            c.set_clock(Arc::new(move || {
                let since = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap();
                since.as_millis() as u64 + clock.load(std::sync::atomic::Ordering::Relaxed)
            }))
        });
        let kept = YoUndelivered::new(None, a.user_id(), Paper::new(), 0);
        let mut all = Vec::new();
        let look = |when: &str, all: &mut Vec<String>| {
            let to_b = SendTarget::Contact { id: b.user_id() };
            let (waits, held) = (a.send_waits(to_b).map(|w| w.text), a.request_held(b.user_id()));
            let counts = (a.waiting(), a.waiting_unheld(), a.outbox_goes(), a.unsent_yos(), a.unsure());
            all.push(format!("{when}: {waits:?} {held} {counts:?} {:?}", kept.users().len()));
        };
        let send = |when: &str, kind: MessageKind, all: &mut Vec<String>| {
            let sent = a.send(SendTarget::Contact { id: b.user_id() }, kind).map(|events| events.len());
            all.push(format!("{when}: {sent:?}"));
            look(when, all);
        };
        let turn = |when: &str, all: &mut Vec<String>| {
            for _ in 0..3 {
                let events = a.sync(0).unwrap_or_default();
                let told = events.iter().filter(|e| matches!(e, YoEvent::NotSent { .. })).count();
                all.push(format!("{when}: {} events, {told} not sent", events.len()));
                kept.took(events, a.clone(), 1);
                let _ = a.after_sync();
            }
            look(when, all);
        };
        for i in 0..14 {
            send(&format!("Yo {i}"), MessageKind::Yo, &mut all);
        }
        send("photo", a_photo(1), &mut all);
        turn("read", &mut all);
        let hub_at = std::mem::replace(&mut *ha.base.write().unwrap(), "http://127.0.0.1:9".into());
        send("offline", MessageKind::Yo, &mut all);
        turn("offline", &mut all);
        *ha.base.write().unwrap() = hub_at;
        a.core_for_tests(|c| c.pass_time_for_tests(2 * 60_000));
        turn("network", &mut all);
        for hours in [1, 22, 2, 24, 31 * 24] {
            skew.fetch_add(hours * HOUR, std::sync::atomic::Ordering::Relaxed);
            a.core_for_tests(|c| c.pass_time_for_tests(hours * HOUR));
            turn(&format!("{hours} h on"), &mut all);
            send(&format!("{hours} h on"), MessageKind::Yo, &mut all);
        }
        let got = drain(&b).iter().filter(|e| matches!(e, YoEvent::Message { .. })).count();
        assert_eq!(got == 0, blocked, "{got}");
        all
    };
    let (off, blocked) = (steps(false), steps(true));
    assert!(off.iter().any(|s| s.starts_with("offline: Some")), "a network that is gone is told: {off:#?}");
    for (blocked, off) in blocked.iter().zip(&off) {
        assert_eq!(blocked, off);
    }
    assert_eq!(blocked.len(), off.len());
}

/// A friend's key is gone and no new one comes (they blocked someone, their app is away): a Yo waits a day, then it is
/// over and told once. The bar's line stays over a restart; "Send as Request" gets the Yo there and ends it, and so does
/// a later Yo the hub took, never one that only waits.
#[test]
fn a_yo_nobody_got_is_told_and_goes_as_a_request_once_chosen() {
    use yo::{SendTarget, YoUndelivered};
    const DAY: u64 = 24 * 60 * 60 * 1000;
    let hub = TestHub::start();
    let n = name_number();
    let (pa, pb, px) = (username(n), username(n + 1), username(n + 2));
    let (ha, hb) = (Http::new(hub.url()), Http::new(hub.url()));
    let a = shared_client(Arc::new(App(ha.clone())), &Disk::new(), &pa, Some("ALICE"));
    let b = shared_client(Arc::new(App(hb.clone())), &Disk::new(), &pb, Some("BOB"));
    let x = client(&hub, &px, "MALLORY", Disk::new());
    let to_b = || SendTarget::Contact { id: b.user_id() };
    for (other, name) in [(&a, &pb), (&x, &pb)] {
        other.send(SendTarget::Contact { id: name.clone() }, MessageKind::Yo).unwrap();
        drain(&b);
        b.accept(other.user_id()).unwrap();
        drain(other);
        drain(&b);
    }
    let lost = |on: bool| {
        hb.faults.lock().unwrap().clear();
        if on {
            for _ in 0..40 {
                hb.fault(&oyip::net::api::deliver_path(&yo_tests::user_id(&a.user_id())), yo_tests::Fault::Answer(507));
            }
        }
    };
    // B's new key does not reach A.
    lost(true);
    b.set_blocked(x.user_id(), true).unwrap();
    a.send(to_b(), MessageKind::Yo).unwrap();
    a.send(to_b(), MessageKind::Yo).unwrap();
    let paper = Paper::new();
    let kept = YoUndelivered::new(None, a.user_id(), paper.clone(), 0);
    let skew = Arc::new(std::sync::atomic::AtomicU64::new(0));
    let clock = skew.clone();
    let now = move || {
        let since = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap();
        since.as_millis() as u64 + clock.load(std::sync::atomic::Ordering::Relaxed)
    };
    let round = |client: &Arc<YoClient>, kept: &YoUndelivered| {
        let events = client.sync(0).unwrap();
        let told = events.iter().filter(|e| matches!(e, YoEvent::NotSent { group: None, .. })).count();
        kept.took(events, client.clone(), now());
        told
    };
    assert_eq!(round(&a, &kept), 0);
    assert!(a.send_waits(to_b()).is_some() && kept.users().is_empty(), "it waits for their key");
    a.core_for_tests(|c| c.set_clock(Arc::new(now.clone())));
    skew.store(DAY + 60_000, std::sync::atomic::Ordering::Relaxed);
    let told: usize = (0..3).map(|_| round(&a, &kept)).sum();
    assert_eq!(told, 2);
    assert!(a.send_waits(to_b()).is_none());
    assert_eq!(kept.users(), [b.user_id()]);
    let kept = YoUndelivered::new(Some(paper.has()), a.user_id(), paper.clone(), now());
    assert!(kept.contents(b.user_id()) == [MessageKind::Yo], "one for both, over a restart");
    // Left behind as Yo ended in the middle of a sign-out: nothing of it for the next account, which writes over it.
    let left = Paper::new();
    left.0.lock().unwrap().0 = paper.has();
    let next = YoUndelivered::new(Some(left.has()), b.user_id(), left.clone(), now());
    assert!(next.users().is_empty() && next.contents(b.user_id()).is_empty(), "another account's");
    assert!(next.due() && next.took(Vec::new(), b.clone(), now()) && !next.due());
    assert!(YoUndelivered::new(Some(left.has()), a.user_id(), left, now()).users().is_empty(), "gone from the file");

    // Another one that waits too ends nothing.
    a.send(to_b(), MessageKind::Yo).unwrap();
    kept.sent(b.user_id());
    round(&a, &kept);
    assert_eq!(kept.users(), [b.user_id()]);
    // Chosen: it goes signed, B gets it and B's next Yo brings the key.
    let before = drain(&b).len();
    let again = kept.queue_again(b.user_id(), a.clone()).unwrap();
    assert!(again.queued && again.error.is_none() && kept.users().is_empty(), "the outbox has it");
    assert!(kept.queue_again(b.user_id(), a.clone()).is_none(), "a second tap sends and signs nothing");
    a.send_as_request(b.user_id()).unwrap();
    round(&a, &kept);
    assert!(a.send_waits(to_b()).is_none() && kept.users().is_empty(), "the hub has it");
    let yos = |e: &&YoEvent| matches!(e, YoEvent::Message { user, .. } if *user == a.user_id());
    assert_eq!((before, drain(&b).iter().filter(yos).count()), (0, 2), "the later one and this, each once");
}

/// "Not Delivered" stays while its Yo could not go again or its file not be written, and is never sent twice.
#[test]
fn what_nobody_got_goes_again_once_or_stays() {
    use yo::{SendTarget, YoUndelivered};
    let hub = TestHub::start();
    let n = name_number();
    let a = client(&hub, &username(n), "ALICE", Disk::new());
    let b = client(&hub, &username(n + 1), "BOB", Disk::new());
    a.send(SendTarget::Contact { id: username(n + 1) }, MessageKind::Yo).unwrap();
    drain(&b);
    b.accept(a.user_id()).unwrap();
    drain(&a);
    drain(&b);
    let ended = |kind| YoEvent::NotSent { user: b.user_id(), group: None, sent_at_ms: 1, kind };
    let paper = Paper::new();
    let kept = YoUndelivered::new(None, a.user_id(), paper.clone(), 0);
    paper.room(0);
    assert!(!kept.took(vec![ended(MessageKind::Yo), ended(a_photo(1))], a.clone(), 1), "its event is to come again");
    assert!(!kept.took(Vec::new(), a.clone(), 1), "not written: the next round tries again");
    // Numbers are taken only once the file has what went before.
    let again = kept.queue_again(b.user_id(), a.clone()).unwrap();
    assert!(!again.queued && matches!(again.error, Some(yo::YoError::Save { .. })));
    assert!(a.waiting() == 0 && kept.contents(b.user_id()).len() == 2);
    paper.room(usize::MAX);
    assert!(
        kept.took(Vec::new(), a.clone(), 1)
            && YoUndelivered::new(Some(paper.has()), a.user_id(), paper.clone(), 1).due()
    );

    a.set_blocked(b.user_id(), true).unwrap();
    let again = kept.queue_again(b.user_id(), a.clone()).unwrap();
    assert!(!again.queued && matches!(again.error, Some(yo::YoError::Blocked)));
    assert_eq!(kept.contents(b.user_id()).len(), 2, "it did not go: still there");
    a.set_blocked(b.user_id(), false).unwrap();
    b.send(SendTarget::Contact { id: a.user_id() }, MessageKind::Yo).unwrap();
    drain(&a);

    let taps: Vec<_> = std::thread::scope(|s| {
        let tap = || kept.queue_again(b.user_id(), a.clone());
        let both = [s.spawn(tap), s.spawn(tap)];
        both.into_iter().map(|t| t.join().unwrap()).collect()
    });
    assert!(taps.iter().any(Option::is_some) && kept.users().is_empty());
    assert!(kept.queue_again(b.user_id(), a.clone()).is_none());
    a.deliver().unwrap();
    let got = drain(&b).into_iter().filter(|e| matches!(e, YoEvent::Message { .. })).count();
    assert_eq!(got, 2, "the photo and the Yo, once each");
}

/// The app's file of what nobody got, with room for so many writes.
struct Paper(Mutex<(Vec<u8>, usize)>);

impl Paper {
    fn new() -> Arc<Self> {
        Arc::new(Self(Mutex::new((Vec::new(), usize::MAX))))
    }
    fn has(&self) -> Vec<u8> {
        self.0.lock().unwrap().0.clone()
    }
    fn room(&self, writes: usize) {
        self.0.lock().unwrap().1 = writes;
    }
}

impl yo::UndeliveredFile for Paper {
    fn write(&self, kept: Vec<u8>) -> bool {
        let mut paper = self.0.lock().unwrap();
        if paper.1 == 0 {
            return false;
        }
        *paper = (kept, paper.1 - 1);
        true
    }
}

/// A and B, friends; A's clock goes ahead by the last.
fn friends(hub: &TestHub) -> (Arc<YoClient>, Arc<YoClient>, Arc<std::sync::atomic::AtomicU64>) {
    let (a, b, skew, _) = befriended(hub);
    (a, b, skew)
}

/// And nothing A sends reaches B, whose new key is lost on the way.
fn apart(hub: &TestHub) -> (Arc<YoClient>, Arc<YoClient>, Arc<std::sync::atomic::AtomicU64>) {
    let (a, b, skew, hb) = befriended(hub);
    let x = client(hub, &username(name_number()), "MALLORY", Disk::new());
    x.send(yo::SendTarget::Contact { id: b.username().unwrap() }, MessageKind::Yo).unwrap();
    drain(&b);
    b.accept(x.user_id()).unwrap();
    for _ in 0..40 {
        hb.fault(&oyip::net::api::deliver_path(&yo_tests::user_id(&a.user_id())), yo_tests::Fault::Answer(507));
    }
    b.set_blocked(x.user_id(), true).unwrap();
    (a, b, skew)
}

#[allow(clippy::type_complexity)]
fn befriended(hub: &TestHub) -> (Arc<YoClient>, Arc<YoClient>, Arc<std::sync::atomic::AtomicU64>, Arc<Http>) {
    let n = name_number();
    let (pa, pb) = (username(n), username(n + 1));
    let hb = Http::new(hub.url());
    let a = shared_client(Arc::new(App(Http::new(hub.url()))), &Disk::new(), &pa, Some("ALICE"));
    let b = shared_client(Arc::new(App(hb.clone())), &Disk::new(), &pb, Some("BOB"));
    a.send(yo::SendTarget::Contact { id: pb }, MessageKind::Yo).unwrap();
    drain(&b);
    b.accept(a.user_id()).unwrap();
    drain(&a);
    drain(&b);
    let skew = Arc::new(std::sync::atomic::AtomicU64::new(0));
    let clock = skew.clone();
    a.core_for_tests(|c| {
        c.set_clock(Arc::new(move || {
            let since = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap();
            since.as_millis() as u64 + clock.load(std::sync::atomic::Ordering::Relaxed)
        }))
    });
    (a, b, skew, hb)
}

fn a_photo(n: u8) -> MessageKind {
    let (id, key, sha256) = (vec![n; 16], vec![n; 32], vec![n; 32]);
    MessageKind::Photo { media: yo::YoMedia { id, key, sha256, size: 9, width: 1, height: 1 } }
}

/// A later Yo that ended too, its event not with the app yet, ends nothing: the photo before it stays.
#[test]
fn a_later_yo_that_ended_unheard_keeps_the_photo() {
    use yo::{SendTarget, YoUndelivered};
    let hub = TestHub::start();
    let (a, b, skew) = apart(&hub);
    let to_b = || SendTarget::Contact { id: b.user_id() };
    let kept = YoUndelivered::new(None, a.user_id(), Paper::new(), 0);
    let ended = YoEvent::NotSent { user: b.user_id(), group: None, sent_at_ms: 1, kind: a_photo(1) };
    kept.took(vec![ended], a.clone(), 1);
    a.send(to_b(), MessageKind::Yo).unwrap();
    kept.sent(b.user_id());
    a.sync(0).unwrap(); // it waits for their key from here on
    kept.took(Vec::new(), a.clone(), 1);
    assert_eq!(kept.users(), [b.user_id()], "it waits");
    skew.store(24 * 60 * 60 * 1000 + 60_000, std::sync::atomic::Ordering::Relaxed);
    let told: Vec<_> =
        (0..3).flat_map(|_| a.sync(0).unwrap()).filter(|e| matches!(e, YoEvent::NotSent { .. })).collect();
    assert!(told.len() == 1 && a.send_waits(to_b()).is_none());
    // Handed out, on its way to the bars; a round of another thread comes first.
    kept.took(Vec::new(), a.clone(), 1);
    assert!(kept.contents(b.user_id()) == [a_photo(1)], "handed out, not taken yet");
    // Or kept for the app by another process.
    a.core_for_tests(|c| {
        let mut handed = Vec::new();
        c.acknowledge_only(|e| {
            handed.push(e.clone());
            false
        });
        c.hand_back(&handed);
    });
    kept.took(Vec::new(), a.clone(), 1);
    assert!(kept.contents(b.user_id()) == [a_photo(1)], "not handed out yet");
    // The app got it from the sync already: it comes once.
    assert!(a.saved_events().unwrap().is_empty());
    kept.took(told, a.clone(), 1);
    assert!(kept.contents(b.user_id()) == [a_photo(1), MessageKind::Yo]);
}

/// Another device's Yo of before what nobody got, heard of after it, is no later one.
#[test]
fn an_older_yo_heard_of_late_ends_nothing() {
    use yo::YoUndelivered;
    let hub = TestHub::start();
    let (a, b, _) = apart(&hub);
    let kept = YoUndelivered::new(None, a.user_id(), Paper::new(), 0);
    kept.took(
        vec![YoEvent::NotSent { user: b.user_id(), group: None, sent_at_ms: 20, kind: a_photo(1) }],
        a.clone(),
        20,
    );
    let sent = |sent_at_ms| vec![YoEvent::Sent { user: b.user_id(), sent_at_ms, kind: MessageKind::Yo }];
    kept.took(sent(10), a.clone(), 20);
    assert_eq!(kept.users(), [b.user_id()], "sent before it");
    kept.took(sent(30), a.clone(), 30);
    assert!(kept.users().is_empty(), "sent after it");
}

/// Yo ends as a photo goes again, its file as it was before (not written, or no more time): what is there by its number is
/// not sent or asked about again, also once the hub has it and whatever else waits. What never got there stays.
#[test]
fn cut_off_on_its_way_again_it_goes_once_or_stays() {
    use yo::{SendTarget, YoUndelivered};
    let hub = TestHub::start();
    let (a, b, _) = friends(&hub);
    let to_b = || SendTarget::Contact { id: b.user_id() };
    let paper = Paper::new();
    let kept = YoUndelivered::new(None, a.user_id(), paper.clone(), 0);
    kept.took(vec![YoEvent::NotSent { user: b.user_id(), group: None, sent_at_ms: 1, kind: a_photo(1) }], a.clone(), 1);
    let after = || YoUndelivered::new(Some(paper.has()), a.user_id(), Paper::new(), 1);
    // It never got there, though an extension sent something else to them since.
    a.send(to_b(), MessageKind::Yo).unwrap();
    let again = after();
    again.took(Vec::new(), a.clone(), 1);
    assert!(again.contents(b.user_id()) == [a_photo(1)], "kept");

    paper.room(0);
    assert!(kept.queue_again(b.user_id(), a.clone()).unwrap().queued && a.waiting() == 1);
    for delivered in [false, true] {
        if delivered {
            a.deliver().unwrap();
            assert_eq!(a.waiting(), 0);
        }
        assert!(after().queue_again(b.user_id(), a.clone()).is_none(), "no second photo");
        let again = after();
        assert!(again.took(Vec::new(), a.clone(), 1) && again.users().is_empty(), "nor asked about");
    }
    let photos = |e: &YoEvent| matches!(e, YoEvent::Message { kind: MessageKind::Photo { .. }, .. });
    assert_eq!(drain(&b).iter().filter(|e| photos(e)).count(), 1);
}

/// The core's own bound for its numbers is an hour, a line stays 28 days: it forgets one only as it takes the next, which
/// is `queue_again`, after it took what is there off the file.
#[test]
fn the_core_keeps_a_number_until_the_next() {
    let hub = TestHub::start();
    let (a, b, skew) = friends(&hub);
    let user = b.user_id();
    a.core_for_tests(|c| {
        c.for_command(Some("one"), |c| c.send(&user, yo_core::Content::Yo)).unwrap();
        skew.store(29 * 24 * 60 * 60 * 1000, std::sync::atomic::Ordering::Relaxed);
        c.send(&user, yo_core::Content::Yo).unwrap();
        assert!(c.command("one").is_some());
        c.for_command(Some("two"), |c| c.send(&user, yo_core::Content::Yo)).unwrap();
        assert!(c.command("one").is_none() && c.command("two").is_some());
    });
}

/// A widget's Yo has a number too, and taking one makes the core forget those over an hour old: not while the file still
/// has what went under one, or that would go a second time. The widget's waits: without its number it could go twice.
#[test]
fn a_widgets_number_makes_none_forgotten_that_the_file_still_has() {
    use yo::{SendTarget, YoUndelivered};
    let hub = TestHub::start();
    let (a, b, skew) = friends(&hub);
    let to_b = || SendTarget::Contact { id: b.user_id() };
    let paper = Paper::new();
    let kept = YoUndelivered::new(None, a.user_id(), paper.clone(), 0);
    kept.took(
        vec![YoEvent::NotSent { user: b.user_id(), group: None, sent_at_ms: 1, kind: MessageKind::Yo }],
        a.clone(),
        1,
    );
    let before = paper.has();
    paper.room(0);
    assert!(kept.queue_again(b.user_id(), a.clone()).unwrap().queued);
    a.deliver().unwrap();
    assert!(paper.has() == before, "gone, and the file does not know");
    skew.store(2 * 60 * 60 * 1000, std::sync::atomic::Ordering::Relaxed);
    let refused = kept.send_numbered(to_b(), MessageKind::Yo, "1".into(), a.clone());
    assert!(matches!(refused, Err(yo::YoError::Save { .. })) && !kept.has_tap("1".into(), a.clone()));
    // Yo starts anew with the file as it is.
    paper.room(usize::MAX);
    let kept = YoUndelivered::new(Some(before), a.user_id(), paper.clone(), 2);
    kept.took(Vec::new(), a.clone(), 2);
    assert!(kept.users().is_empty() && kept.queue_again(b.user_id(), a.clone()).is_none());
    // With the file up to date it has its number: the same tap again sends nothing.
    assert!(kept.send_numbered(to_b(), MessageKind::Yo, "2".into(), a.clone()).unwrap().is_some());
    assert!(kept.send_numbered(to_b(), MessageKind::Yo, "2".into(), a.clone()).unwrap().is_none());
    let got = drain(&b).into_iter().filter(|e| matches!(e, YoEvent::Message { kind: MessageKind::Yo, .. })).count();
    assert_eq!(got, 2, "the one again, and a Yo for the tap with a number");
}

/// A widget's work run anew long after its tap asks whether the Yo went, instead of asking the person: the core knows it
/// over its hour, until it takes the next number. Asking sends nothing.
#[test]
fn a_widgets_tap_is_known_until_the_core_forgets_it() {
    use yo::{SendTarget, YoUndelivered};
    let hub = TestHub::start();
    let (a, b, skew) = friends(&hub);
    let to_b = || SendTarget::Contact { id: b.user_id() };
    let kept = YoUndelivered::new(None, a.user_id(), Paper::new(), 0);
    let has = |tap: &str| kept.has_tap(tap.into(), a.clone());
    assert!(!has("1"), "never sent");
    assert!(kept.send_numbered(to_b(), MessageKind::Yo, "1".into(), a.clone()).unwrap().is_some());
    assert!(has("1") && !has("2"));
    skew.store(2 * 60 * 60 * 1000, std::sync::atomic::Ordering::Relaxed);
    assert!(has("1"), "after the hour");
    assert!(kept.send_numbered(to_b(), MessageKind::Yo, "2".into(), a.clone()).unwrap().is_some());
    assert!(!has("1") && has("2"), "forgotten with the next");
    let got = drain(&b).into_iter().filter(|e| matches!(e, YoEvent::Message { kind: MessageKind::Yo, .. })).count();
    assert_eq!(got, 2);
}

/// A photo whose wait ended goes again: it is not taken for one that arrived. Sealed or as a request, once.
#[test]
fn a_photo_nobody_got_arrives_once_sent_again() {
    use yo::{SendTarget, YoUndelivered};
    let hub = TestHub::start();
    let (a, b, skew) = apart(&hub);
    a.send(SendTarget::Contact { id: b.user_id() }, a_photo(1)).unwrap();
    a.sync(0).unwrap(); // it waits for their key from here on
    skew.store(24 * 60 * 60 * 1000 + 60_000, std::sync::atomic::Ordering::Relaxed);
    let kept = YoUndelivered::new(None, a.user_id(), Paper::new(), 0);
    for _ in 0..3 {
        kept.took(a.sync(0).unwrap(), a.clone(), 1);
    }
    assert!(kept.contents(b.user_id()) == [a_photo(1)] && a.waiting() == 0);
    let again = kept.queue_again(b.user_id(), a.clone()).unwrap();
    assert!(again.queued && again.error.is_none() && a.waiting() > 0 && kept.users().is_empty());
    a.send_as_request(b.user_id()).unwrap();
    assert!(kept.queue_again(b.user_id(), a.clone()).is_none());
    // Its event was never acknowledged. Over an hour later something of another one goes, and the core forgets the number.
    let other = client(&hub, &username(name_number()), "CAROL", Disk::new());
    a.send(SendTarget::Contact { id: other.username().unwrap() }, MessageKind::Yo).unwrap();
    let other = other.user_id();
    kept.took(
        vec![YoEvent::NotSent { user: other.clone(), group: None, sent_at_ms: 1, kind: a_photo(2) }],
        a.clone(),
        1,
    );
    skew.fetch_add(2 * 60 * 60 * 1000, std::sync::atomic::Ordering::Relaxed);
    assert!(kept.queue_again(other, a.clone()).unwrap().queued);
    a.core_for_tests(|c| {
        let mut handed = Vec::new();
        c.acknowledge_only(|e| {
            handed.push(e.clone());
            false
        });
        c.hand_back(&handed);
    });
    kept.took(a.saved_events().unwrap(), a.clone(), 1);
    assert!(!kept.users().contains(&b.user_id()), "asked about again though it went");
    let photos = |e: &YoEvent| matches!(e, YoEvent::Message { kind: MessageKind::Photo { .. }, .. });
    assert_eq!(drain(&b).iter().filter(|e| photos(e)).count(), 1);
}

/// Two plain Yos nobody got go again as one: neither's event, not acknowledged, brings the line back.
#[test]
fn two_yos_nobody_got_are_settled_by_the_one_sent_again() {
    settled_by_the_one_sent_again(false, false);
}

/// The same with the newer one's acknowledged, the older one's not (its batch could not be written).
#[test]
fn an_older_yo_is_settled_by_the_one_sent_again_for_a_newer() {
    settled_by_the_one_sent_again(true, false);
}

/// And with Yo ending as the one was in the outbox, before the older one's event was acknowledged for it.
#[test]
fn an_older_yo_is_settled_by_the_one_sent_again_though_yo_ended_in_it() {
    settled_by_the_one_sent_again(true, true);
}

fn settled_by_the_one_sent_again(newer_acknowledged: bool, ends: bool) {
    use yo::{SendTarget, YoUndelivered};
    let hub = TestHub::start();
    let (a, b, skew) = apart(&hub);
    let (user, paper) = (b.user_id(), Paper::new());
    for _ in 0..2 {
        a.send(SendTarget::Contact { id: user.clone() }, MessageKind::Yo).unwrap();
        a.sync(0).unwrap();
        skew.fetch_add(1000, std::sync::atomic::Ordering::Relaxed);
    }
    skew.fetch_add(24 * 60 * 60 * 1000 + 60_000, std::sync::atomic::Ordering::Relaxed);
    let kept = YoUndelivered::new(None, a.user_id(), paper.clone(), 0);
    let told: Vec<_> =
        (0..3).flat_map(|_| a.sync(0).unwrap()).filter(|e| matches!(e, YoEvent::NotSent { .. })).collect();
    assert_eq!(told.len(), 2, "both ended");
    let sent_at = |e: &yo_core::Event| match e {
        yo_core::Event::NotSent { sent_at_ms, .. } => *sent_at_ms,
        _ => 0,
    };
    kept.took(told, a.clone(), 1);
    if newer_acknowledged {
        a.core_for_tests(|c| {
            let mut newest = 0;
            c.acknowledge_only(|e| {
                newest = newest.max(sent_at(e));
                false
            });
            c.acknowledge_only(|e| sent_at(e) == newest);
        });
    }
    assert!(kept.contents(user.clone()) == [MessageKind::Yo], "one for both");
    // Yo ends before it acknowledged them; the one goes again, then something else is looked at.
    let kept = match ends {
        false => {
            assert!(kept.queue_again(user.clone(), a.clone()).unwrap().queued && kept.users().is_empty());
            kept
        }
        // All that is there of it is the number in the outbox (`YoUndelivered::queue`), and the file as it was.
        true => {
            let id = yo_core::undelivered::Undelivered::read(&paper.has(), &a.user_id()).ids().remove(0);
            a.core_for_tests(|c| c.for_command(Some(&id), |c| c.send(&user, yo_core::Content::Yo)).map(drop)).unwrap();
            let kept = YoUndelivered::new(Some(paper.has()), a.user_id(), paper.clone(), 1);
            kept.took(Vec::new(), a.clone(), 1);
            assert!(kept.users().is_empty(), "the outbox has it");
            kept
        }
    };
    assert!(kept.queue_again(user.clone(), a.clone()).is_none());
    a.core_for_tests(|c| {
        let mut handed = Vec::new();
        c.acknowledge_only(|e| {
            handed.push(e.clone());
            false
        });
        c.hand_back(&handed);
    });
    let again = YoUndelivered::new(Some(paper.has()), a.user_id(), paper, 1);
    again.took(a.saved_events().unwrap(), a.clone(), 1);
    assert!(again.users().is_empty(), "asked about again though it went");
}

/// A Yo from a widget that ended before the app heard of the widget's note: the time from before it was sent ends neither
/// it nor what is older only because of it. A later one does.
#[test]
fn its_own_note_heard_of_late_ends_no_yo() {
    use yo::{SendTarget, YoUndelivered};
    let hub = TestHub::start();
    let (a, b, skew) = apart(&hub);
    let user = b.user_id();
    let kept = YoUndelivered::new(None, a.user_id(), Paper::new(), 0);
    kept.took(
        vec![YoEvent::NotSent { user: user.clone(), group: None, sent_at_ms: 1, kind: a_photo(1) }],
        a.clone(),
        1,
    );
    let began = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_millis() as u64;
    a.send(SendTarget::Contact { id: user.clone() }, MessageKind::Yo).unwrap();
    a.sync(0).unwrap();
    skew.store(24 * 60 * 60 * 1000 + 60_000, std::sync::atomic::Ordering::Relaxed);
    for _ in 0..3 {
        kept.took(a.sync(0).unwrap(), a.clone(), 1);
        a.core_for_tests(|c| c.acknowledge_only(|_| true));
    }
    let note = |sent_at_ms| vec![YoEvent::Sent { user: user.clone(), sent_at_ms, kind: MessageKind::Yo }];
    kept.took(note(began), a.clone(), 1);
    assert!(kept.contents(user.clone()) == [a_photo(1), MessageKind::Yo], "its own");
    kept.took(note(began + 60_000), a.clone(), 1);
    assert!(kept.users().is_empty(), "a later one");
}

/// Older than the hub's file while Yo runs: gone here too, from the file as well.
#[test]
fn too_old_it_goes_without_another_one() {
    use yo::YoUndelivered;
    let hub = TestHub::start();
    let n = name_number();
    let a = client(&hub, &username(n), "ALICE", Disk::new());
    let paper = Paper::new();
    let kept = YoUndelivered::new(None, a.user_id(), paper.clone(), 0);
    let user = "ab".repeat(16);
    let ended = YoEvent::NotSent { user: user.clone(), group: None, sent_at_ms: 1, kind: a_photo(1) };
    kept.took(vec![ended], a.clone(), 1);
    let late = 29 * 24 * 60 * 60 * 1000;
    let read = YoUndelivered::new(Some(paper.has()), a.user_id(), paper.clone(), late);
    assert!(read.users().is_empty() && read.due(), "the file still has it");
    assert!(kept.took(Vec::new(), a, late) && kept.users().is_empty() && !kept.due());
    assert!(!String::from_utf8(paper.has()).unwrap().contains(&user));
}

/// Holds one request once armed, until let go.
struct Gated(App, Mutex<Option<std::sync::mpsc::Receiver<()>>>, Mutex<std::sync::mpsc::Sender<()>>);
impl HttpTransport for Gated {
    fn opened(&self, _: String, _: String, _: u16) {}

    fn request(&self, method: String, path: String, headers: Vec<yo::Header>, body: Vec<u8>) -> HttpResult {
        let armed = self.1.lock().unwrap().take();
        if let Some(go) = armed {
            self.2.lock().unwrap().send(()).unwrap();
            go.recv().unwrap();
        }
        self.0.request(method, path, headers, body)
    }
}

/// A turn that is always had, writing down what its steps are at.
struct Told(Mutex<Vec<String>>, Mutex<std::sync::mpsc::Sender<()>>);
impl yo::StateLock for Told {
    fn lock(&self) -> Result<(), yo::YoError> {
        Ok(())
    }
    fn held(&self) -> bool {
        true
    }
    fn unlock(&self, _: bool) {}
    fn front(&self) -> bool {
        true
    }

    fn doing(&self, step: String) {
        let waits = step.contains(" waits for ");
        self.0.lock().unwrap().push(step);
        if waits {
            self.1.lock().unwrap().send(()).unwrap();
        }
    }
}

/// A turn held long names its step, and the one it waits for: places in the code, nothing else.
#[test]
fn a_turn_says_which_step_it_is_at() {
    use std::sync::mpsc::channel;
    let hub = TestHub::start();
    let disk = Disk::new();
    drop(client(&hub, &username(name_number()), "A", disk.clone()));
    let ((asks, asked), (go, gone), (waits, waited)) = (channel(), channel(), channel());
    let slow = Arc::new(Gated(App(Http::new(hub.url())), Mutex::new(None), Mutex::new(asks)));
    let told = Arc::new(Told(Mutex::default(), Mutex::new(waits)));
    disk.thaw();
    let c = YoClient::open_db(slow.clone(), disk.db(), vec![7; 32], false, Some(told.clone())).unwrap();
    told.0.lock().unwrap().clear();
    *slow.1.lock().unwrap() = Some(gone);
    std::thread::scope(|s| {
        s.spawn(|| c.own_devices().unwrap());
        asked.recv().unwrap();
        s.spawn(|| c.own_devices().unwrap());
        waited.recv_timeout(std::time::Duration::from_secs(20)).expect("the step says it waits");
        go.send(()).unwrap();
    });
    let told = told.0.lock().unwrap();
    let at = &told[1];
    let line = at.strip_prefix("lib.rs:").expect("the file alone, no path");
    assert!(line.parse::<u32>().is_ok(), "{at}");
    let reads = format!("{at} reads the state");
    assert_eq!(*told, [reads.clone(), at.clone(), format!("{at} waits for {at}"), reads, at.clone()]);
}

/// The app's line to the hub; what it does to deliveries is set by the test.
#[derive(Clone, Copy, PartialEq)]
enum Way {
    Open,
    /// Held until the test lets go, then no network.
    HeldThenLost,
    /// The hub asks for a pause.
    Pause,
    /// The app's own code fails.
    Panics,
    /// What a send asks before it is queued is held until the test lets go.
    Asks,
}
struct Line {
    app: App,
    /// Where deliveries to the friend go.
    to: Mutex<String>,
    way: Mutex<Way>,
    held: Mutex<std::sync::mpsc::Sender<()>>,
    release: Mutex<std::sync::mpsc::Receiver<()>>,
}
impl HttpTransport for Line {
    fn opened(&self, _: String, _: String, _: u16) {}

    fn request(&self, method: String, path: String, headers: Vec<yo::Header>, body: Vec<u8>) -> HttpResult {
        let way = *self.way.lock().unwrap();
        let lost = || HttpResult { status: 0, body: Vec::new(), error: Some("offline".into()), headers: Vec::new() };
        let delivers = method == "POST" && path == *self.to.lock().unwrap();
        match way {
            Way::HeldThenLost if delivers => {
                self.held.lock().unwrap().send(()).unwrap();
                self.release.lock().unwrap().recv().unwrap();
                lost()
            }
            Way::Pause if delivers => HttpResult { status: 429, body: Vec::new(), error: None, headers: Vec::new() },
            Way::Asks if !delivers => {
                *self.way.lock().unwrap() = Way::Pause;
                self.held.lock().unwrap().send(()).unwrap();
                self.release.lock().unwrap().recv().unwrap();
                self.app.request(method, path, headers, body)
            }
            Way::Panics if delivers => panic!("the app's transport"),
            _ => self.app.request(method, path, headers, body),
        }
    }
}
type Line3 = (Arc<Line>, std::sync::mpsc::Receiver<()>, std::sync::mpsc::Sender<()>);
fn line(hub: &TestHub, friend: &YoClient) -> Line3 {
    let user: [u8; 16] = hex(&friend.user_id()).try_into().unwrap();
    let to = Mutex::new(oyip::net::api::deliver_path(&user));
    let ((held, holding), (release, released)) = (std::sync::mpsc::channel(), std::sync::mpsc::channel());
    let app = App(Http::new(hub.url()));
    let line = Line { app, to, way: Mutex::new(Way::Open), held: Mutex::new(held), release: Mutex::new(released) };
    (Arc::new(line), holding, release)
}
/// Syncs until nothing goes any more: a pause of the hub's is waited for.
fn all_gone(client: &YoClient) -> bool {
    let until = std::time::Instant::now() + std::time::Duration::from_secs(30);
    while client.outbox_goes() && std::time::Instant::now() < until {
        _ = client.sync(0);
        std::thread::sleep(std::time::Duration::from_millis(200));
    }
    !client.outbox_goes()
}

/// An app may end only once nothing goes: `outbox_goes` from the tap until the hub has it, over a try cut off, the end
/// of the app during one, and a pause the hub asks for.
#[test]
fn the_outbox_goes_until_the_hub_has_it() {
    let hub = TestHub::start();
    let n = name_number();
    let (pa, pb) = (username(n), username(n + 1));
    let b = client(&hub, &pb, "BOB", Disk::new());
    let (way, holding, release) = line(&hub, &b);
    let disk = Disk::new();
    let a = register_on(way.clone(), disk.clone(), vec![7; 32], pa, None, None, Some("ALICE".into()), 0, "".into());
    let a = a.unwrap();
    let limit = std::time::Duration::from_secs(30);
    let set = |to| *way.way.lock().unwrap() = to;
    a.send_yo(pb.clone()).unwrap();
    assert!(all_gone(&a), "the hub has it");

    let send = |a: &Arc<YoClient>| {
        let (a, pb) = (a.clone(), pb.clone());
        std::thread::spawn(move || a.send_yo(pb))
    };
    set(Way::HeldThenLost);
    let sending = send(&a);
    holding.recv_timeout(limit).expect("a try starts");
    assert_eq!((a.waiting_unheld(), a.outbox_goes()), (0, true), "on its way: no banner, yet not there");
    release.send(()).unwrap();
    sending.join().unwrap().unwrap();
    assert_eq!((a.waiting_unheld(), a.outbox_goes()), (1, true), "the try was cut off");
    set(Way::Open);
    assert!(all_gone(&a));

    set(Way::Pause);
    a.send_yo(pb.clone()).unwrap();
    assert_eq!((a.waiting_unheld(), a.outbox_goes()), (1, true), "the hub asks for a pause");
    a.sync(0).unwrap();
    assert!(a.outbox_goes(), "during it too");
    set(Way::Open);
    assert!(all_gone(&a), "after it, it goes");

    set(Way::HeldThenLost);
    let sending = send(&a);
    holding.recv_timeout(limit).expect("a try starts");
    disk.freeze();
    release.send(()).unwrap();
    _ = sending.join().unwrap();
    drop(a);
    let (next, _, _) = line(&hub, &b);
    let a = reopen(next, disk, vec![7; 32]).unwrap();
    assert!(a.outbox_goes(), "the app ended during a try: the next one knows");
    assert!(all_gone(&a));
    assert_eq!(yos(&drain(&b), &a.user_id()), 4, "each once");
}

/// A send that still asks the hub who the friend is has queued nothing: until it returns, its caller counts it. Once it
/// returned, the outbox says so.
#[test]
fn a_send_that_returned_is_there_or_goes() {
    let hub = TestHub::start();
    let n = name_number();
    let (pa, pb) = (username(n), username(n + 1));
    let b = client(&hub, &pb, "BOB", Disk::new());
    let (way, holding, release) = line(&hub, &b);
    let a = register_on(way.clone(), Disk::new(), vec![7; 32], pa, None, None, Some("ALICE".into()), 0, "".into());
    let a = a.unwrap();
    *way.way.lock().unwrap() = Way::Asks;
    let sending = std::thread::spawn({
        let a = a.clone();
        move || a.send_yo(pb)
    });
    holding.recv_timeout(std::time::Duration::from_secs(30)).expect("it asks first");
    assert!(!sending.is_finished(), "the caller still has it");
    release.send(()).unwrap();
    sending.join().unwrap().unwrap();
    assert!(a.outbox_goes(), "queued, the hub asks for a pause");
    *way.way.lock().unwrap() = Way::Open;
    assert!(all_gone(&a));
    assert_eq!(yos(&drain(&b), &a.user_id()), 1, "once");
}

/// The app's transport fails in the middle of a try: what was on its way waits again and goes.
#[test]
fn a_try_that_broke_leaves_nothing_on_its_way() {
    let hub = TestHub::start();
    let n = name_number();
    let (pa, pb) = (username(n), username(n + 1));
    let b = client(&hub, &pb, "BOB", Disk::new());
    let (way, _holding, _release) = line(&hub, &b);
    let a = register_on(way.clone(), Disk::new(), vec![7; 32], pa, None, None, Some("ALICE".into()), 0, "".into());
    let a = a.unwrap();
    a.send_yo(pb.clone()).unwrap();
    assert!(all_gone(&a));
    *way.way.lock().unwrap() = Way::Panics;
    _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| a.send_yo(pb)));
    assert!(a.outbox_goes(), "the hub does not have it");
    *way.way.lock().unwrap() = Way::Open;
    assert!(all_gone(&a), "it goes");
    assert_eq!(yos(&drain(&b), &a.user_id()), 2, "each once");
}

/// `hub_group_send` reads `/.well-known/yo-hub` direct, and `set_group_send` persists to `StateDb` so extensions and
/// reopened clients see it immediately and keep it across `catch_up`.
#[test]
fn group_send_flag_is_read_and_persisted_for_extensions() {
    struct Says(u16, &'static str);
    impl HttpTransport for Says {
        fn request(&self, _: String, _: String, _: Vec<yo::Header>, _: Vec<u8>) -> HttpResult {
            HttpResult { status: self.0, body: self.1.as_bytes().to_vec(), error: None, headers: Vec::new() }
        }
        fn opened(&self, _: String, _: String, _: u16) {}
    }

    assert!(yo::hub_group_send(Arc::new(Says(200, r#"{"group_send":true}"#))).unwrap());
    assert!(!yo::hub_group_send(Arc::new(Says(200, r#"{}"#))).unwrap());
    assert!(!yo::hub_group_send(Arc::new(Says(404, ""))).unwrap());
    assert!(yo::hub_group_send(Arc::new(Says(503, ""))).is_err());

    let hub = TestHub::start();
    assert!(!yo::hub_group_send(Arc::new(App(Http::new(hub.url())))).unwrap());
    let disk = Disk::new();
    let a = client(&hub, &username(name_number()), "ALICE", disk.clone());
    assert!(!a.group_send().unwrap());
    a.set_group_send(true).unwrap();
    assert!(a.group_send().unwrap());

    // An extension opening the shared database reads the persisted flag without its own `/.well-known/yo-hub` call.
    let guest = YoClient::open_db(Arc::new(App(Http::new(hub.url()))), disk.db(), vec![7; 32], true, None).unwrap();
    assert!(guest.group_send().unwrap());
    guest.sync(0).unwrap();
    drop(guest);
    assert!(a.group_send().unwrap(), "kept after catch_up");

    a.set_group_send(false).unwrap();
    drop(a);
    let reopened = reopen(Arc::new(App(Http::new(hub.url()))), disk, vec![7; 32]).unwrap();
    assert!(!reopened.group_send().unwrap());
}
