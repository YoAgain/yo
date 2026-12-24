//! Every 1:1 flow end to end through the layer the apps call (`yo::YoClient`, UniFFI), against a hub in-process:
//! the app's HTTP and its file as callbacks, faults and crashes where the app meets them.

use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use yo::{HttpResult, HttpTransport, MessageKind, YoClient, YoError, YoEvent};
use yo_tests::{
    access_shown, deliver_raw_with, random_u64, username, Alone, AppClient, Disk, Fault, Http, Process, TestHub,
};

const KEY: [u8; 32] = [7; 32];

/// The app's HTTP: the harness's, with its faults; and a crash, once told: the process dies right after the
/// request to a path reached the hub (its file keeps what was saved until then).
struct App(Arc<Http>, Mutex<Option<(String, Arc<Disk>)>>);

impl App {
    fn new(http: Arc<Http>) -> Arc<App> {
        Arc::new(App(http, Mutex::default()))
    }
}

impl HttpTransport for App {
    fn opened(&self, _: String, _: String, _: u16) {}

    fn request(&self, method: String, path: String, headers: Vec<yo::Header>, body: Vec<u8>) -> HttpResult {
        let headers: Vec<(String, String)> = headers.into_iter().map(|h| (h.name, h.value)).collect();
        let result = yo_core::Transport::request(self.0.as_ref(), &method, &path, &headers, &body);
        let mut crash = self.1.lock().unwrap();
        if crash.as_ref().is_some_and(|(pattern, _)| path.contains(pattern.as_str())) {
            let (_, file) = crash.take().unwrap();
            file.freeze();
            return HttpResult { status: 0, body: Vec::new(), error: Some("crashed".into()), headers: Vec::new() };
        }
        match result {
            Ok(r) => HttpResult { status: r.status, body: r.body, error: None, headers: Vec::new() },
            Err(e) => HttpResult { status: 0, body: Vec::new(), error: Some(e), headers: Vec::new() },
        }
    }
}

/// A phone: the client, its HTTP and its file.
struct Phone {
    client: Arc<YoClient>,
    app: Arc<App>,
    http: Arc<Http>,
    file: Arc<Disk>,
    name: String,
}

impl std::ops::Deref for Phone {
    type Target = YoClient;
    fn deref(&self) -> &YoClient {
        &self.client
    }
}

impl Phone {
    fn new(hub: &TestHub, name: &str, shown: Option<&str>) -> Phone {
        Phone::register(hub, name, shown, None)
    }

    fn register(hub: &TestHub, name: &str, shown: Option<&str>, secret: Option<Vec<u8>>) -> Phone {
        let http = Http::new(hub.url());
        let app = App::new(http.clone());
        let file = Disk::new();
        let client = YoClient::register_username_db(
            app.clone(),
            file.db(),
            KEY.to_vec(),
            Some(Arc::new(Alone(file.clone()))),
            name.into(),
            secret,
            None,
            None,
            shown.map(str::to_owned),
            0,
            String::new(),
            None,
        )
        .unwrap();
        Phone { client, app, http, file, name: name.into() }
    }

    /// The process dies right after the next request to `path` reached the hub.
    fn crash_after(&self, path: &str) {
        *self.app.1.lock().unwrap() = Some((path.into(), self.file.clone()));
    }

    /// The app killed and started again from what its file holds.
    fn restart(self, hub: &TestHub) -> Phone {
        // The dead process's database closes first: it keeps its connection open as a live one does.
        let Phone { client, app, http, file, name } = self;
        drop((client, app, http));
        file.thaw();
        let http = Http::new(hub.url());
        let app = App::new(http.clone());
        let client =
            YoClient::open_db(app.clone(), file.db(), KEY.to_vec(), false, Some(Arc::new(Alone(file.clone()))))
                .unwrap();
        Phone { client, app, http, file, name }
    }

    fn user(&self) -> String {
        self.client.user_id()
    }

    /// Syncs and does the work after, until nothing more comes; the events, acknowledged.
    fn drain(&self) -> Vec<YoEvent> {
        let mut all = Vec::new();
        for _ in 0..4 {
            let events = self.sync(0).unwrap();
            self.acknowledge_events();
            self.after_sync().unwrap();
            all.extend(events);
        }
        all
    }
}

fn pair(hub: &TestHub) -> (Phone, Phone) {
    let n = random_u64() % 1_000_000_000;
    (Phone::new(hub, &username(n), Some("ALICE")), Phone::new(hub, &username(n + 1), Some("BOB")))
}

/// A and B with sessions both ways.
fn friends(hub: &TestHub) -> (Phone, Phone) {
    let (a, b) = pair(hub);
    a.send_yo(b.name.clone()).unwrap();
    assert_eq!(yos(&b.drain(), &a.user()), 1);
    b.send_yo(a.user()).unwrap();
    assert_eq!(yos(&a.drain(), &b.user()), 1);
    // Each has the other's profile key (spec 3.3).
    b.drain();
    a.drain();
    (a, b)
}

fn yos(events: &[YoEvent], from: &str) -> usize {
    events.iter().filter(|e| matches!(e, YoEvent::Message { user, kind: MessageKind::Yo, .. } if user == from)).count()
}

/// Events as words, for a failure's message.
fn describe(events: &[YoEvent]) -> String {
    let one = |e: &YoEvent| match e {
        YoEvent::NewChat { user } => format!("new chat {}", &user[..8]),
        YoEvent::Message { user, kind, .. } => format!("message {} {}", &user[..8], kind_name(kind)),
        YoEvent::Profile { user, name } => format!("profile {} {name}", &user[..8]),
        YoEvent::IdentityChanged { user } => format!("identity {}", &user[..8]),
        YoEvent::GroupMessage { group, user, kind, .. } => {
            format!("group {} message {} {}", &group[..8], &user[..8], kind_name(kind))
        }
        YoEvent::GroupChanged { group } => format!("group {} changed", &group[..8]),
        YoEvent::Sent { user, kind, .. } => format!("sent {} {}", &user[..8], kind_name(kind)),
        YoEvent::NotSent { user, kind, .. } => format!("not sent {} {}", &user[..8], kind_name(kind)),
        YoEvent::ConnectionChanged { user } => format!("connection {}", &user[..8]),
        YoEvent::DeviceAdded { user } => format!("device added {}", &user[..8]),
    };
    events.iter().map(one).collect::<Vec<_>>().join(", ")
}

fn kind_name(kind: &MessageKind) -> &'static str {
    match kind {
        MessageKind::Yo => "yo",
        MessageKind::Photo { .. } => "photo",
        MessageKind::Video { .. } => "video",
        _ => "other",
    }
}

fn yo_times(events: &[YoEvent], from: &str) -> Vec<u64> {
    events
        .iter()
        .filter_map(|e| match e {
            YoEvent::Message { user, sent_at_ms, kind: MessageKind::Yo } if user == from => Some(*sent_at_ms),
            _ => None,
        })
        .collect()
}

/// How many deliveries to a user went signed by the device, naming it to the hub.
fn signed(http: &Http, to: &str) -> usize {
    let path = oyip::net::api::deliver_path(&yo_tests::user_id(to));
    let named = |hs: &[(String, String)]| hs.iter().any(|(n, _)| n == oyip::net::request::HEADER_DEVICE);
    http.recorded.lock().unwrap().iter().filter(|(_, p, hs, _)| *p == path && named(hs)).count()
}

/// The envelopes posted to a user's inbox, in order, whether the hub got them or not.
fn posted(http: &Http, to: &str) -> Vec<Vec<u8>> {
    let path = oyip::net::api::deliver_path(&yo_tests::user_id(to));
    http.sent.lock().unwrap().iter().filter(|(m, p, _)| m == "POST" && *p == path).map(|(_, _, b)| b.clone()).collect()
}

/// What an envelope to `to` carries, opened with its account secret.
fn payload(to: &Phone, envelope: &[u8]) -> oyip::seal::envelope::Payload {
    let (payload, _) = yo_core::sealed::testing::open(&to.account_secret().try_into().unwrap(), envelope).unwrap();
    oyip::decode(&payload).unwrap()
}

#[test]
fn register_add_a_friend_and_yo_both_ways() {
    let hub = TestHub::start();
    let (a, b) = pair(&hub);
    // A adds B by the name typed: asked of the hub, kept as a friend.
    let found = a.whois(b.name.clone()).unwrap().expect("B is on Yo");
    assert_eq!(found.user, b.user());
    a.set_friend(b.user(), Some("Bob".into()), Some(3)).unwrap();
    a.write_storage().unwrap();
    assert!(a.whois(username(999_999_999)).unwrap().is_none());
    a.send_yo(b.name.clone()).unwrap();
    let events = b.drain();
    assert!(events.contains(&YoEvent::NewChat { user: a.user() }));
    assert!(!events.iter().any(|e| matches!(e, YoEvent::Profile { .. })));
    assert_eq!(yos(&events, &a.user()), 1);
    b.send_yo(a.user()).unwrap();
    let events = a.drain();
    assert_eq!(yos(&events, &b.user()), 1);
    assert!(!events.iter().any(|e| matches!(e, YoEvent::Profile { .. })));
    assert!(!events.iter().any(|e| matches!(e, YoEvent::NewChat { .. })), "A wrote first: no new chat for A");
    for (me, peer) in [(&a, &b), (&b, &a)] {
        let sessions = me.sessions_with(peer.user()).unwrap();
        assert_eq!(sessions.len(), 1);
        assert!(sessions[0].usable && !sessions[0].retrying);
        assert_eq!(me.safety_number(peer.user()).unwrap(), peer.safety_number(me.user()).unwrap());
    }
    assert_eq!(a.friends().iter().map(|f| f.user.clone()).collect::<Vec<_>>(), [b.user()]);
    assert_eq!(b.contacts()[0].handles, std::slice::from_ref(&a.name), "known by the name its owner writes");
    assert_eq!(a.waiting() + b.waiting(), 0);
}

#[test]
fn unread_counts_the_yos_received_until_the_app_shows_them() {
    let hub = TestHub::start();
    let (a, b) = friends(&hub);
    b.mark_read();
    assert_eq!(b.unread(), 0);
    for _ in 0..3 {
        a.send_yo(b.user()).unwrap();
    }
    assert_eq!(yos(&b.drain(), &a.user()), 3);
    assert_eq!(b.unread(), 3);
    a.send_yo(b.user()).unwrap();
    b.drain();
    assert_eq!(b.unread(), 4, "counts on until shown");
    b.mark_read();
    assert_eq!(b.unread(), 0);
    assert_eq!(a.unread(), 1, "the Yo B sent while making friends");
}

/// "No new Yos" (iPhone) is said only when that is known: not with something dropped or put aside, but with nothing
/// there, a Yo taken already or one of a sender the account does not accept.
#[test]
fn unsure_when_something_came_that_was_not_shown() {
    let hub = TestHub::start();
    let (a, b) = friends(&hub);
    assert!(b.drain().is_empty() && !b.unsure(), "nothing there");
    a.send_yo(b.user()).unwrap();
    assert_eq!(yos(&b.drain(), &a.user()), 1);
    assert!(b.drain().is_empty() && !b.unsure(), "taken before");
    a.send_yo(b.user()).unwrap();
    b.set_blocked(a.user(), true).unwrap();
    assert_eq!((yos(&b.drain(), &a.user()), b.unsure()), (0, false), "a sender not accepted: nothing new");
    // One from a friend's new phone, which cannot be looked up now: put aside.
    let name = format!("Uns{}", random_u64() % 100_000);
    let mut c =
        yo_core::Client::register_username(Http::new(hub.url()), &name, None, None, oyip::net::api::Push::none())
            .unwrap();
    c.send(&b.user(), yo_core::Content::Yo).unwrap();
    assert_eq!(yos(&b.drain(), c.user_id()), 1);
    b.core_for_tests(|core| core.set_recovery_lookups_per_day(0));
    let mut c = yo_tests::new_phone(Http::new(hub.url()), &name, &c);
    c.send(&b.user(), yo_core::Content::Yo).unwrap();
    assert_eq!((yos(&b.sync(0).unwrap(), c.user_id()), b.unsure()), (0, true), "one came that was not shown");
}

#[test]
fn a_photo_and_a_video_go_as_blobs_and_are_opened_once() {
    let hub = TestHub::start();
    let (a, b) = friends(&hub);
    let photo = b"HEIC".repeat(20_000);
    let video = b"MP4!".repeat(100_000);
    let (sealed_photo, sealed_video) =
        (yo::seal_media(photo.clone(), 640, 480).unwrap(), yo::seal_media(video.clone(), 1080, 1920).unwrap());
    let to = || yo::send_target(b.user());
    a.upload_media_to(to(), sealed_photo.media.clone(), sealed_photo.ciphertext.clone()).unwrap();
    a.upload_media_to(to(), sealed_video.media.clone(), sealed_video.ciphertext.clone()).unwrap();
    a.send_photo(b.user(), sealed_photo.media.clone()).unwrap();
    a.send(
        yo::SendTarget::Contact { id: b.user() },
        MessageKind::Video { media: sealed_video.media.clone(), duration_ms: 4_500 },
    )
    .unwrap();
    let events = b.drain();
    let (mut photos, mut videos) = (Vec::new(), Vec::new());
    for event in events {
        match event {
            YoEvent::Message { kind: MessageKind::Photo { media }, .. } => photos.push(media),
            YoEvent::Message { kind: MessageKind::Video { media, duration_ms }, .. } => {
                videos.push((media, duration_ms))
            }
            _ => {}
        }
    }
    assert_eq!((photos.len(), videos.len()), (1, 1));
    assert!(photos[0] == sealed_photo.media && videos[0].0 == sealed_video.media && videos[0].1 == 4_500);
    assert_eq!(b.fetch_media(photos[0].clone()).unwrap(), Some(photo));
    assert_eq!(b.fetch_media(videos[0].0.clone()).unwrap(), Some(video));
    b.ack_media(photos[0].id.clone()).unwrap();
    b.ack_media(videos[0].0.id.clone()).unwrap();
    assert_eq!(b.fetch_media(photos[0].clone()).unwrap(), None, "fetched by B's one device: gone");
    // The ciphertext is all the hub holds: a key that is not the photo's opens nothing.
    let mut wrong = sealed_photo.media.clone();
    wrong.key = vec![0; 32];
    let video_blob = sealed_video.media.clone();
    assert!(a.fetch_media(video_blob).unwrap().is_none(), "gone after its fetch");
    assert!(b.fetch_media(wrong).unwrap().is_none());
    // A photo whose blob is not there: its Yo still arrives, the fetch finds nothing.
    let missing = yo::seal_media(b"JPEG".to_vec(), 1, 1).unwrap();
    a.send_photo(b.user(), missing.media.clone()).unwrap();
    let events = b.drain();
    assert!(events.iter().any(|e| matches!(e, YoEvent::Message { kind: MessageKind::Photo { .. }, .. })));
    assert_eq!(b.fetch_media(missing.media).unwrap(), None);
}

#[test]
fn many_yos_fast_arrive_each_once_in_order_both_ways() {
    const BURST: usize = 150;
    let hub = Arc::new(TestHub::start());
    let (a, b) = friends(&hub);
    let (a, b) = (Arc::new(a), Arc::new(b));
    let sender = |from: Arc<Phone>, to: String| {
        std::thread::spawn(move || {
            for _ in 0..BURST {
                from.send_yo(to.clone()).unwrap();
            }
        })
    };
    // Both send while both receive: the long polls and the bursts share the clients.
    let receiver = |me: Arc<Phone>, from: String| {
        std::thread::spawn(move || {
            let mut times = Vec::new();
            let started = std::time::Instant::now();
            while times.len() < BURST && started.elapsed() < std::time::Duration::from_secs(120) {
                let events = me.sync(1).unwrap();
                me.acknowledge_events();
                me.after_sync().unwrap();
                times.extend(yo_times(&events, &from));
            }
            times
        })
    };
    let (ra, rb) = (receiver(a.clone(), b.user()), receiver(b.clone(), a.user()));
    let (sa, sb) = (sender(a.clone(), b.user()), sender(b.clone(), a.user()));
    sa.join().unwrap();
    sb.join().unwrap();
    for (received, who) in [(ra.join().unwrap(), "A"), (rb.join().unwrap(), "B")] {
        assert_eq!(received.len(), BURST, "{who}: each once");
        assert!(received.windows(2).all(|w| w[0] < w[1]), "{who}: in order");
    }
    assert_eq!(a.waiting() + b.waiting(), 0);
}

/// One envelope never reaches the hub, one twice (its answer lost, sent again), one late after the next one:
/// what arrives is shown once, in the ratchet's order of what opened, and the session goes on.
#[test]
fn lost_duplicated_and_reordered_envelopes() {
    let hub = TestHub::start();
    let (a, b) = friends(&hub);
    let to_b = oyip::net::api::deliver_path(&yo_tests::user_id(&b.user()));
    // Lost: A is told the hub took it.
    a.http.fault(&to_b, Fault::Answer(202));
    a.send_yo(b.user()).unwrap();
    // Twice: the hub took it, the answer was lost; A sends it again.
    a.http.fault(&to_b, Fault::LoseAnswer);
    a.send_yo(b.user()).unwrap();
    assert_eq!(a.waiting(), 1, "not known to have arrived");
    a.deliver().unwrap();
    assert_eq!(a.waiting(), 0);
    // Late: held back, posted by hand after the next one; and the next one once more.
    a.http.fault(&to_b, Fault::Answer(202));
    a.send_yo(b.user()).unwrap();
    a.send_yo(b.user()).unwrap();
    let sent = posted(&a.http, &b.user());
    let (late, next) = (sent[sent.len() - 2].clone(), sent[sent.len() - 1].clone());
    assert_eq!(yos(&b.drain(), &a.user()), 2, "the doubled one once, and the next");
    assert_eq!(deliver_raw_with(&hub.url(), &b.user(), access_shown(&a.http, &b.user()).as_deref(), late), 202);
    assert_eq!(deliver_raw_with(&hub.url(), &b.user(), access_shown(&a.http, &b.user()).as_deref(), next), 202);
    assert_eq!(yos(&b.drain(), &a.user()), 1, "the late one, the copy skipped");
    // Both ways still.
    b.send_yo(a.user()).unwrap();
    assert_eq!(yos(&a.drain(), &b.user()), 1);
    a.send_yo(b.user()).unwrap();
    assert_eq!(yos(&b.drain(), &a.user()), 1);
}

pub(crate) fn hub_on_file() -> (oy_hub::config::Config, std::path::PathBuf) {
    let dir = std::env::temp_dir().join(format!("yo-flows-{}", random_u64()));
    std::fs::create_dir_all(&dir).unwrap();
    let mut config = oy_hub::config::Config::for_tests();
    config.db_path = dir.join("hub.sqlite").to_string_lossy().into_owned();
    (config, dir)
}

/// The hub dies while a Yo is on its way (it took it, the answer never came), and while the next waits; started
/// again on its database (another port), everything arrives once.
#[test]
fn a_hub_restart_in_the_middle_of_a_send_loses_and_repeats_nothing() {
    let (config, dir) = hub_on_file();
    let hub = TestHub::start_with(config.clone(), "127.0.0.1:0");
    let (a, b) = friends(&hub);
    let to_b = oyip::net::api::deliver_path(&yo_tests::user_id(&b.user()));
    a.http.fault(&to_b, Fault::LoseAnswer);
    a.send_yo(b.user()).unwrap();
    assert_eq!(a.waiting(), 1);
    hub.stop();
    // Down: the Yo by user id waits in the outbox, and by the contact's name (resolved locally, spec 3.1); a name
    // no contact has needs the hub.
    a.send_yo(b.user()).unwrap();
    a.send_yo(b.name.clone()).unwrap();
    assert!(matches!(a.send_yo(format!("{}x", b.name)), Err(YoError::Network { .. })));
    assert!(matches!(b.sync(0), Err(YoError::Network { .. })));
    assert_eq!(a.waiting(), 3);
    let hub = TestHub::start_with(config, "127.0.0.1:0");
    for phone in [&a, &b] {
        *phone.http.base.write().unwrap() = hub.url();
    }
    a.deliver().unwrap();
    assert_eq!(a.waiting(), 0);
    let times = yo_times(&b.drain(), &a.user());
    assert_eq!(times.len(), 3, "the one the hub took before it died once, the two that waited");
    b.send_yo(a.user()).unwrap();
    assert_eq!(yos(&a.drain(), &b.user()), 1);
    drop(hub);
    let _ = std::fs::remove_dir_all(dir);
}

/// The app dies at each point of a send and a receive: before its save (the disk full: nothing left), after the
/// save before the hub took it (it goes after the restart), after the hub took it before the state knew (it goes
/// again, shown once), after events were saved before the app showed them (they come again, once).
#[test]
fn a_crash_before_or_after_a_save_loses_nothing_and_shows_nothing_twice() {
    let hub = TestHub::start();
    let (a, b) = friends(&hub);
    let to_b = oyip::net::api::deliver_path(&yo_tests::user_id(&b.user()));
    // Before the save: nothing leaves, the call says so.
    a.file.full.store(true, Ordering::Relaxed);
    assert!(matches!(a.send_yo(b.user()), Err(YoError::Save { .. })));
    a.file.full.store(false, Ordering::Relaxed);
    assert_eq!(yos(&b.drain(), &a.user()), 0, "nothing left unsaved");
    // Saved, then the process dies before the hub takes it: the restarted app sends it.
    a.http.fault(&to_b, Fault::Answer(503));
    a.send_yo(b.user()).unwrap();
    assert_eq!(a.waiting(), 1);
    let a = a.restart(&hub);
    assert_eq!(a.waiting(), 1, "the outbox was saved");
    a.deliver().unwrap();
    assert_eq!(yos(&b.drain(), &a.user()), 1);
    // The hub takes it and the process dies before its state notes that: it goes again after the restart, once.
    a.crash_after(&to_b);
    a.send_yo(b.user()).unwrap();
    let a = a.restart(&hub);
    a.deliver().unwrap();
    assert_eq!(a.waiting(), 0);
    assert_eq!(yos(&b.drain(), &a.user()), 1, "the repeat skipped");
    // B saves what arrived and dies before the app has it: it comes again after the restart, and only then.
    a.send_yo(b.user()).unwrap();
    assert_eq!(yos(&b.sync(0).unwrap(), &a.user()), 1);
    let b = b.restart(&hub);
    assert_eq!(yos(&b.sync(0).unwrap(), &a.user()), 1, "handed again: the app never had it");
    b.acknowledge_events();
    b.after_sync().unwrap();
    let b = b.restart(&hub);
    assert_eq!(yos(&b.drain(), &a.user()), 0, "acknowledged: never again");
    // A frozen B (it died right after the hub handed out its inbox, nothing saved): the hub sends it again.
    a.send_yo(b.user()).unwrap();
    b.file.freeze();
    assert_eq!(yos(&b.sync(0).unwrap(), &a.user()), 1);
    let b = b.restart(&hub);
    assert_eq!(yos(&b.drain(), &a.user()), 1, "not acknowledged unsaved: again");
    // And the sessions survived all of it.
    b.send_yo(a.user()).unwrap();
    assert_eq!(yos(&a.drain(), &b.user()), 1);
    a.send_yo(b.user()).unwrap();
    assert_eq!(yos(&b.drain(), &a.user()), 1);
}

/// A process that dies at its `at`-th point: a request about to leave, its answer about to be heard, a write to the
/// state, the end of a step. What its file held then is what the next start finds.
struct Life {
    app: Arc<App>,
    file: Arc<Disk>,
    at: usize,
    points: AtomicUsize,
}

impl Life {
    fn over(&self) -> bool {
        self.points.load(Ordering::SeqCst) > self.at
    }

    /// One more point. True: dead.
    fn point(&self) -> bool {
        if !self.over() && self.points.fetch_add(1, Ordering::SeqCst) == self.at {
            self.file.freeze();
        }
        self.over()
    }
}

impl HttpTransport for Life {
    fn opened(&self, _: String, _: String, _: u16) {}

    fn request(&self, method: String, path: String, headers: Vec<yo::Header>, body: Vec<u8>) -> HttpResult {
        let dead = || HttpResult { status: 0, body: Vec::new(), error: Some("dead".into()), headers: Vec::new() };
        if self.point() {
            return dead();
        }
        let answer = self.app.request(method, path, headers, body);
        if self.point() {
            return dead();
        }
        answer
    }
}

impl yo::StateLock for Life {
    fn front(&self) -> bool {
        true
    }

    fn doing(&self, _: String) {}

    fn lock(&self) -> Result<(), YoError> {
        Ok(())
    }

    fn held(&self) -> bool {
        self.point();
        true
    }

    fn unlock(&self, _: bool) {
        self.point();
    }
}

/// The app's file of what nobody got, always with room.
struct Room;

impl yo::UndeliveredFile for Room {
    fn write(&self, _: Vec<u8>) -> bool {
        true
    }
}

#[derive(Clone, Copy, Debug, PartialEq)]
enum To {
    Friend,
    /// Nobody written to before: the session is opened on the way.
    Stranger,
    Group,
}

/// `send` runs in a process that dies at each point of it in turn, and at last in one that lives but ends before the app
/// noted that it went. The next start does it again, as an app's line or a phone's work does: it arrives once.
fn once_wherever_it_ends(to: To, send: impl Fn(&Arc<YoClient>, yo::SendTarget, usize) -> Result<(), YoError>) {
    let hub = TestHub::start();
    let (mut a, mut b) = friends(&hub);
    let group = (to == To::Group).then(|| {
        let id = a.create_group("Night".into(), vec![b.user()]).unwrap().id;
        b.drain();
        b.accept_group(id.clone()).unwrap();
        a.drain();
        b.drain();
        id
    });
    for at in 0.. {
        assert!(at < 200, "a send has an end");
        if to == To::Stranger {
            (a, b) = pair(&hub);
        }
        let target = || match &group {
            Some(id) => yo::SendTarget::Group { id: id.clone() },
            None => yo::SendTarget::Contact { id: b.user() },
        };
        let Phone { client, app, http, file, name } = a;
        drop(client);
        let life = Arc::new(Life { app: app.clone(), file: file.clone(), at, points: AtomicUsize::new(0) });
        let client = YoClient::open_db(life.clone(), file.db(), KEY.to_vec(), false, Some(life.clone())).unwrap();
        let sent = send(&client, target(), at);
        let died = life.over();
        assert!(died || sent.is_ok(), "{to:?}, {at}: {sent:?}");
        file.freeze();
        a = Phone { client, app, http, file, name }.restart(&hub);
        send(&a.client, target(), at).unwrap();
        a.deliver().unwrap();
        assert_eq!(a.waiting(), 0);
        let got = b.drain();
        let from_a = |e: &&YoEvent| match e {
            YoEvent::Message { user, .. } | YoEvent::GroupMessage { user, .. } => *user == a.user(),
            _ => false,
        };
        assert_eq!(got.iter().filter(from_a).count(), 1, "{to:?}, ended at {at}");
        a.drain();
        if !died {
            assert!(at > 4, "points on the way");
            return;
        }
    }
}

fn same(to: &yo::SendTarget) -> yo::SendTarget {
    match to {
        yo::SendTarget::Contact { id } => yo::SendTarget::Contact { id: id.clone() },
        yo::SendTarget::Group { id } => yo::SendTarget::Group { id: id.clone() },
    }
}

/// The app's line of photos and videos (MediaQueue.kt, MediaOutbox in Media.swift) sends what it still has after a start
/// again, whole: its blob's id, saved with the message, tells the core.
#[test]
fn a_photo_goes_once_wherever_yo_ends() {
    for to in [To::Friend, To::Stranger, To::Group] {
        once_of_the_line(to, |media| MessageKind::Photo { media });
    }
}

#[test]
fn a_video_goes_once_wherever_yo_ends() {
    once_of_the_line(To::Friend, |media| MessageKind::Video { media, duration_ms: 4_500 });
}

fn once_of_the_line(to: To, kind: impl Fn(yo::YoMedia) -> MessageKind) {
    let sealed = Mutex::new((usize::MAX, None));
    once_wherever_it_ends(to, |client, target, at| {
        let mut sealed = sealed.lock().unwrap();
        if sealed.0 != at {
            *sealed = (at, Some(yo::seal_media(b"HEIC".repeat(500), 8, 8).unwrap()));
        }
        let one = sealed.1.as_ref().unwrap();
        client.upload_media_to(same(&target), one.media.clone(), one.ciphertext.clone())?;
        client.send(target, kind(one.media.clone())).map(|_| ())
    });
}

/// A widget's tap on Android is a work of its own, run anew when Yo ended in it: its number, saved with the Yo, tells the
/// core.
#[test]
fn a_widgets_yo_goes_once_wherever_yo_ends() {
    for to in [To::Friend, To::Stranger, To::Group] {
        once_wherever_it_ends(to, |client, target, at| {
            let kept = yo::YoUndelivered::new(None, client.user_id(), Arc::new(Room), 0);
            kept.send_numbered(target, MessageKind::Yo, at.to_string(), client.clone()).map(|_| ())
        });
    }
}

/// A full phone: the received Yo cannot be saved, so the hub is never told of it and keeps it, however often it is asked
/// again; once there is room it is there, once.
#[test]
fn a_yo_a_full_phone_could_not_save_stays_at_the_hub() {
    let hub = TestHub::start();
    let (a, b) = friends(&hub);
    a.send_yo(b.user()).unwrap();
    b.file.full.store(true, std::sync::atomic::Ordering::Relaxed);
    for _ in 0..3 {
        // Handed out before its save (Android), or not at all.
        _ = b.sync_unsaved(0);
        assert!(matches!(b.sync(0), Err(yo::YoError::Save { .. })), "not saved, not received");
    }
    b.file.freeze();
    let b = b.restart(&hub);
    b.file.full.store(false, std::sync::atomic::Ordering::Relaxed);
    assert_eq!(yos(&b.drain(), &a.user()), 1, "still at the hub");
    let b = b.restart(&hub);
    assert_eq!(yos(&b.drain(), &a.user()), 0, "once");
}

/// Shown before it is saved (`sync_unsaved`, Android): nothing is acknowledged at the hub until the save. Died before
/// any save, the Yo comes again, once; saved, the hub's copy sent again is skipped; saved and acknowledged, never again.
#[test]
fn a_yo_shown_before_its_save_comes_again_only_when_nothing_saved_it() {
    let hub = TestHub::start();
    let (a, b) = friends(&hub);
    // Dies between showing and saving: the hub still has it.
    a.send_yo(b.user()).unwrap();
    assert_eq!(yos(&b.sync_unsaved(0).unwrap(), &a.user()), 1);
    b.file.freeze();
    b.save_received().unwrap();
    let b = b.restart(&hub);
    assert_eq!(yos(&b.drain(), &a.user()), 1, "never saved: fetched and shown again, once");
    // Saved (here by the app's acknowledgement), then dies before the hub is told: the hub sends it again and the saved
    // guard list skips the copy.
    a.send_yo(b.user()).unwrap();
    assert_eq!(yos(&b.sync_unsaved(0).unwrap(), &a.user()), 1);
    b.acknowledge_events();
    b.file.freeze();
    let b = b.restart(&hub);
    assert_eq!(yos(&b.drain(), &a.user()), 0, "saved: the hub's copy is skipped");
    // Saved and acknowledged at the hub: never again; the sessions go on.
    a.send_yo(b.user()).unwrap();
    assert_eq!(yos(&b.sync_unsaved(0).unwrap(), &a.user()), 1);
    b.save_received().unwrap();
    b.acknowledge_events();
    b.after_sync().unwrap();
    let b = b.restart(&hub);
    assert_eq!(yos(&b.drain(), &a.user()), 0);
    b.send_yo(a.user()).unwrap();
    assert_eq!(yos(&a.drain(), &b.user()), 1);
}

/// A new phone from the backup: opened by the words, registered with the account secret it holds, friends back from
/// the storage; the old phone is out; the friend's sessions form with the new device on its next delivery, both ways.
#[test]
fn a_new_phone_from_the_words_gets_its_friends_back_and_sessions_form_again() {
    let hub = TestHub::start();
    let (a, b) = friends(&hub);
    a.set_friend(b.user(), Some("Bob".into()), Some(2)).unwrap();
    a.write_storage().unwrap();
    let words = yo_tests::backup::recovery_key([9; 16]);
    let json = format!("{{\"secret\":{:?}}}", a.account_secret());
    a.put_backup(json.clone().into_bytes(), words.clone(), yo::YoPasskeyDoor::None).unwrap();
    // The new phone: nothing but the words.
    let app = App::new(Http::new(hub.url()));
    let opened = yo::open_backup(app, None, yo::YoDoor::RecoveryKey { key: words }).unwrap().expect("the record");
    assert_eq!((opened.k.len(), String::from_utf8(opened.sealed).unwrap()), (32, json));
    let a2 = Phone::register(&hub, &a.name, None, Some(a.account_secret()));
    assert_eq!(a2.user(), a.user());
    assert_eq!(a2.username(), Some(a.name.clone()));
    let friends = a2.friends();
    assert_eq!(friends.len(), 1);
    assert_eq!(
        (friends[0].user.clone(), friends[0].name.clone(), friends[0].color),
        (b.user(), Some("Bob".into()), Some(2))
    );
    assert!(matches!(a.sync(0), Err(YoError::Replaced)));
    assert!(matches!(a.send_yo(b.user()), Err(YoError::Replaced)));
    // B writes to the account as it knew it: the hub names the new device, B starts a session with it.
    b.send_yo(a.user()).unwrap();
    assert_eq!(b.waiting(), 0);
    let events = a2.drain();
    assert_eq!(yos(&events, &b.user()), 1);
    assert!(!events.iter().any(|e| matches!(e, YoEvent::IdentityChanged { .. })));
    a2.send_yo(b.user()).unwrap();
    let events = b.drain();
    assert_eq!(yos(&events, &a.user()), 1);
    assert!(
        !events.iter().any(|e| matches!(e, YoEvent::IdentityChanged { .. } | YoEvent::NewChat { .. })),
        "the same account: no new chat, no new key"
    );
    let sessions = b.sessions_with(a.user()).unwrap();
    assert_eq!(sessions.len(), 1, "the old device's session is gone");
    assert!(sessions[0].usable);
    b.send_yo(a.name.clone()).unwrap();
    assert_eq!(yos(&a2.drain(), &b.user()), 1);
}

/// Friends made by writing and by saying yes to a request, never named or coloured by the app (no `set_friend`):
/// a phone restored from the storage has them as friends, not as requests.
#[test]
fn a_restored_phone_keeps_friends_made_by_writing_and_by_saying_yes() {
    let hub = TestHub::start();
    let (a, b) = friends(&hub);
    // C writes first: a request to A, which A says yes to.
    let c = Phone::new(&hub, &username(random_u64() % 1_000_000_000 + 2_000_000_000), Some("CAROL"));
    c.send_yo(a.name.clone()).unwrap();
    assert_eq!(yos(&a.drain(), &c.user()), 1);
    a.accept(c.user()).unwrap();
    c.drain();
    a.write_storage().unwrap();
    let a2 = Phone::register(&hub, &a.name, None, Some(a.account_secret()));
    let mut kept: Vec<_> = a2.friends().into_iter().map(|f| f.user).collect();
    kept.sort();
    let mut want = vec![b.user(), c.user()];
    want.sort();
    assert_eq!(kept, want, "both kept as friends");
    for user in [b.user(), c.user()] {
        let contact = a2.contacts().into_iter().find(|x| x.user == user).expect("a contact");
        assert!(contact.accepted, "a friend, not a request");
    }
}

/// The account on a new phone, the old one still sending: what it had waiting goes out unsigned (deliveries are),
/// and the friend shows nothing of it once it knows the new device. Its own calls are refused (`Replaced`).
#[test]
fn a_replaced_device_still_sending_is_not_heard() {
    let hub = TestHub::start();
    let (a, b) = friends(&hub);
    let to_b = oyip::net::api::deliver_path(&yo_tests::user_id(&b.user()));
    // A Yo of the old phone held back, posted later by hand (it can still deliver).
    a.http.fault(&to_b, Fault::Answer(202));
    a.send_yo(b.user()).unwrap();
    let held = posted(&a.http, &b.user()).pop().unwrap();
    // A Yo of the old phone waiting in its outbox while the account moves.
    a.http.fault(&to_b, Fault::Answer(503));
    a.send_yo(b.user()).unwrap();
    assert_eq!(a.waiting(), 1);
    let a2 = Phone::register(&hub, &a.name, None, Some(a.account_secret()));
    a2.send_yo(b.user()).unwrap();
    let events = b.drain();
    assert_eq!(yos(&events, &a.user()), 1, "the new phone's Yo");
    // The old phone comes back online.
    let _ = a.deliver();
    assert!(matches!(a.sync(0), Err(YoError::Replaced)));
    assert!(matches!(a.send_yo(b.user()), Err(YoError::Replaced)));
    assert_eq!(deliver_raw_with(&hub.url(), &b.user(), access_shown(&a.http, &b.user()).as_deref(), held), 202);
    let events = b.drain();
    assert_eq!(yos(&events, &a.user()), 0, "nothing of the replaced device: {}", describe(&events));
    // B and the new phone go on.
    b.send_yo(a.user()).unwrap();
    assert_eq!(yos(&a2.drain(), &b.user()), 1);
    assert_eq!(b.sessions_with(a.user()).unwrap().len(), 1);
}

/// B's one-time prekeys used up at the hub (lookups that never led to a message): the next sender's session is made
/// with the last resort, and it opens; a second one too; then B refills.
#[test]
fn exhausted_prekeys_fall_back_to_the_last_resort() {
    let hub = TestHub::start();
    let n = random_u64() % 1_000_000_000;
    let b = Phone::new(&hub, &username(n), Some("BOB"));
    let mut stranger =
        yo_core::Client::register_username(Http::new(hub.url()), &username(n + 1), None, None, yo_core::Push::none())
            .unwrap();
    let lookup = oyip::encode(&oyip::net::api::Lookup {
        handle: oyip::net::handle::Handle::user(&yo_tests::user_id(&b.user())),
        flags: oyip::net::api::LOOKUP_PREKEYS,
        except: Vec::new(),
    });
    let mut last = None;
    for _ in 0..oyip::net::limits::PREKEY_TARGET + 2 {
        let response = stranger.signed_for_tests("POST", oyip::net::api::LOOKUP, &lookup).unwrap();
        assert_eq!(response.status, 200);
        last = Some(oyip::decode::<oyip::net::api::LookupResult>(&response.body).unwrap());
    }
    let bundle = &last.unwrap().bundles[0];
    assert!(bundle.one_time.is_none(), "none left");
    let senders: Vec<Phone> = (2..4).map(|i| Phone::new(&hub, &username(n + i), None)).collect();
    for sender in &senders {
        sender.send_yo(b.user()).unwrap();
    }
    let events = b.drain();
    for sender in &senders {
        assert_eq!(yos(&events, &sender.user()), 1, "made with the last resort, opened");
        b.send_yo(sender.user()).unwrap();
        assert_eq!(yos(&sender.drain(), &b.user()), 1);
    }
    // Refilled: the next lookup has a one-time prekey again.
    let response = stranger.signed_for_tests("POST", oyip::net::api::LOOKUP, &lookup).unwrap();
    let found = oyip::decode::<oyip::net::api::LookupResult>(&response.body).unwrap();
    assert!(found.bundles[0].one_time.is_some(), "refilled");
}

#[test]
fn a_blocked_friend_is_not_heard_and_not_written_to() {
    let hub = TestHub::start();
    let (a, b) = friends(&hub);
    b.set_blocked(a.user(), true).unwrap();
    let before = signed(&a.http, &b.user());
    a.send_yo(b.user()).unwrap();
    assert_eq!(yos(&b.drain(), &a.user()), 0, "not heard");
    assert!(matches!(b.send_yo(a.user()), Err(YoError::Blocked)));
    assert_eq!(yos(&a.drain(), &b.user()), 0);
    // B's old key refused, A's Yo waits, as nobody told A: never signed instead, not heard either.
    assert_eq!(yos(&b.drain(), &a.user()), 0, "not heard as a request");
    assert!(b.contacts().iter().any(|c| c.user == a.user() && c.blocked));
    assert!(b.friends().iter().any(|f| f.user == a.user() && f.blocked), "kept in the storage");
    b.set_blocked(a.user(), false).unwrap();
    b.drain();
    // B's key comes to A again: what waited goes, and what comes after, each once.
    a.drain();
    a.send_yo(b.user()).unwrap();
    assert_eq!(yos(&b.drain(), &a.user()), 2, "heard again");
    assert_eq!(yos(&b.drain(), &a.user()), 0);
    assert_eq!(signed(&a.http, &b.user()), before, "never signed");
    b.send_yo(a.user()).unwrap();
    assert_eq!(yos(&a.drain(), &b.user()), 1);
}

/// Silent receipts (spec 3.2): B never sends anything, yet each sync of B answers A's Yos with a receipt, so A's
/// session is acknowledged and its ratchet moves: A's Yos stop being prekey messages after B's first receipt.
#[test]
fn silent_receipts_heal_a_one_way_stream() {
    let hub = TestHub::start();
    let (a, b) = pair(&hub);
    let kinds = |a: &Phone, b: &Phone| -> Vec<u8> {
        posted(&a.http, &b.user()).iter().map(|e| payload(b, e).copies[0].kind).collect()
    };
    a.send_yo(b.user()).unwrap();
    a.send_yo(b.user()).unwrap();
    assert_eq!(kinds(&a, &b), [1, 1], "two Yos, unacknowledged: prekey messages");
    assert_eq!(yos(&b.drain(), &a.user()), 2);
    assert!(b.contacts().iter().any(|c| c.user == a.user() && !c.accepted), "a request");
    // B says yes (spec 3.3): from now on receipts. A takes in B's receipt: nothing to show.
    b.accept(a.user()).unwrap();
    let events = a.drain();
    assert!(events.is_empty(), "{}", describe(&events));
    let ratchets = |a: &Phone, b: &Phone| -> Vec<Vec<u8>> {
        posted(&a.http, &b.user())
            .iter()
            .map(|e| payload(b, e).copies.remove(0))
            .filter(|c| c.kind == 0)
            .map(|c| {
                // A SignalMessage: its version, then its protobuf, whose field 1 is the sender's ratchet key.
                let m = c.message.as_slice();
                assert_eq!((m[1], m[2]), (0x0a, 33));
                m[3..36].to_vec()
            })
            .collect()
    };
    let mut keys = Vec::new();
    for round in 0..3 {
        a.send_yo(b.user()).unwrap();
        assert_eq!(yos(&b.drain(), &a.user()), 1, "round {round}");
        a.drain();
        // Each round's Yo, the last one sent: the profile key may go in a round's chain too.
        keys.push(ratchets(&a, &b).pop().unwrap());
    }
    assert_eq!(*kinds(&a, &b).last().unwrap(), 0, "acknowledged: plain session messages");
    let mut distinct = keys.clone();
    distinct.dedup();
    assert_eq!(distinct.len(), keys.len(), "a new ratchet key each round: the stream heals");
    assert!(b.sent_nothing_shown(&a));
}

trait Quiet {
    fn sent_nothing_shown(&self, to: &Phone) -> bool;
}

impl Quiet for Phone {
    /// Nothing this phone sent showed at `to` as content.
    fn sent_nothing_shown(&self, to: &Phone) -> bool {
        to.drain().iter().all(|e| !matches!(e, YoEvent::Message { user, .. } if *user == self.user()))
    }
}

/// What an envelope shows anyone but its recipient: a bucket of random-looking bytes; nothing of who sent it, to
/// which device, or what (a Yo and a text look alike), and nothing repeats between two of the same.
#[test]
fn sealed_bytes_reveal_nothing() {
    let hub = TestHub::start();
    let (a, b) = friends(&hub);
    // The first ones of the session carry its PQXDH (a larger bucket, as any session's first): those after count.
    let before = posted(&a.http, &b.user()).len();
    a.send_yo(b.user()).unwrap();
    a.send_yo(b.user()).unwrap();
    let sealed_photo = yo::seal_media(b"JPEG".repeat(100), 1, 1).unwrap();
    a.send_photo(b.user(), sealed_photo.media.clone()).unwrap();
    let envelopes = posted(&a.http, &b.user()).split_off(before);
    assert_eq!(envelopes.len(), 3);
    let sizes: std::collections::BTreeSet<usize> = envelopes.iter().map(Vec::len).collect();
    assert_eq!(sizes.len(), 1, "one bucket for a Yo and a photo: {sizes:?}");
    let a_account = yo_tests::account_key(&a.account_secret().try_into().unwrap());
    let b_account = yo_tests::account_key(&b.account_secret().try_into().unwrap());
    let a_payload = payload(&b, &envelopes[0]);
    let secrets: Vec<(&str, Vec<u8>)> = vec![
        ("A's user id", yo_tests::user_id(&a.user()).to_vec()),
        ("B's user id", yo_tests::user_id(&b.user()).to_vec()),
        ("A's account key", a_account.to_vec()),
        ("B's account key", b_account.to_vec()),
        ("A's device key", a_payload.device_key.to_vec()),
        ("B's device key", a_payload.copies[0].device_key.to_vec()),
        ("A's name", a.name.clone().into_bytes()),
        ("A's shown name", b"ALICE".to_vec()),
        ("the blob id", sealed_photo.media.id.clone()),
        ("the blob key", sealed_photo.media.key.clone()),
    ];
    for envelope in &envelopes {
        assert_eq!(envelope[0], oyip::seal::envelope::SEALED);
        for (what, bytes) in &secrets {
            assert!(!envelope.windows(bytes.len()).any(|w| w == bytes.as_slice()), "{what} in an envelope");
        }
        // No long run of padding zeros, nothing shared with another envelope beyond chance.
        assert!(!envelope.windows(16).any(|w| w.iter().all(|&x| x == 0)), "padding in the clear");
    }
    for (i, x) in envelopes.iter().enumerate() {
        for y in &envelopes[i + 1..] {
            let same = x.windows(12).step_by(12).filter(|w| y.windows(12).any(|v| v == *w)).count();
            assert_eq!(same, 0, "two envelopes share bytes");
        }
    }
    // The state's files too: its keys sealed under the app's key (names and ids are columns of their own).
    let saved: Vec<u8> = a.file.snapshot().into_iter().flat_map(|(_, bytes)| bytes).collect();
    for (what, bytes) in secrets.iter().filter(|(what, _)| what.contains("key")) {
        assert!(!saved.windows(bytes.len()).any(|w| w == bytes.as_slice()), "{what} in the saved state");
    }
}

/// The client's clock moved on by `ms` (the hub's and libsignal's stay).
fn later(phone: &Phone, ms: u64) {
    let at = oy_hub::now_ms() + ms;
    phone.core_for_tests(|c| c.set_clock(Arc::new(move || at)));
}

const HOUR: u64 = 3600 * 1000;
const DAY: u64 = 24 * HOUR;

/// `user`'s device as an app from before sessions has it at the hub: without prekeys. The closure brings them back, as
/// the update uploads them.
pub(crate) fn old_app(config: &oy_hub::config::Config, user: &str) -> impl FnOnce() {
    let db = rusqlite::Connection::open(&config.db_path).unwrap();
    db.busy_timeout(std::time::Duration::from_secs(10)).unwrap();
    let device: Vec<u8> = db
        .query_row("SELECT id FROM account_device WHERE user_id = ?1", [yo_tests::user_id(user).to_vec()], |r| r.get(0))
        .unwrap();
    let rows: Vec<(i64, i64, Vec<u8>, Vec<u8>)> = db
        .prepare("SELECT kind, id, key, signature FROM account_prekey WHERE device_id = ?1")
        .unwrap()
        .query_map([&device], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)))
        .unwrap()
        .collect::<Result<_, _>>()
        .unwrap();
    db.execute("DELETE FROM account_prekey WHERE device_id = ?1", [&device]).unwrap();
    move || {
        for (kind, id, key, signature) in &rows {
            db.execute(
                "INSERT INTO account_prekey (device_id, kind, id, key, signature) VALUES (?1, ?2, ?3, ?4, ?5)",
                rusqlite::params![&device, kind, id, key, signature],
            )
            .unwrap();
        }
    }
}

/// A friend whose app is too old for sessions (its device has no prekeys at the hub): the Yo waits, `Outdated`, the
/// friend shows "needs update"; once its prekeys are there, the outbox goes, each Yo once, in order.
#[test]
fn a_friend_who_must_update_gets_what_waited_once_prekeys_appear() {
    let (config, dir) = hub_on_file();
    let hub = TestHub::start_with(config.clone(), "127.0.0.1:0");
    let (a, b) = pair(&hub);
    let updated = old_app(&config, &b.user());
    assert!(matches!(a.send_yo(b.name.clone()), Err(YoError::Outdated)));
    assert!(matches!(a.send_yo(b.user()), Err(YoError::Outdated)));
    assert!(a.contacts().iter().any(|c| c.user == b.user() && c.outdated));
    assert_eq!(a.waiting(), 2, "both Yos wait");
    assert_eq!(yos(&b.drain(), &a.user()), 0);
    // Updated: its prekeys are there. Asked again at most hourly.
    updated();
    later(&a, HOUR + 1000);
    a.deliver().unwrap();
    assert_eq!(a.waiting(), 0, "the outbox went");
    assert!(a.contacts().iter().all(|c| !c.outdated));
    let events = b.drain();
    let times = yo_times(&events, &a.user());
    assert_eq!(times.len(), 2, "each once: {}", describe(&events));
    assert!(times[0] < times[1]);
    b.send_yo(a.user()).unwrap();
    assert_eq!(yos(&a.drain(), &b.user()), 1);
    a.send_yo(b.user()).unwrap();
    assert_eq!(yos(&b.drain(), &a.user()), 1);
    drop(hub);
    let _ = std::fs::remove_dir_all(dir);
}

/// B away 30 days (its app not run, its prekeys replaced weekly before): what waited at the hub opens, the session
/// goes on both ways; A, whose clock moved as far, too.
#[test]
fn thirty_days_offline_then_everything_arrives() {
    let hub = TestHub::start();
    let (a, b) = pair(&hub);
    a.send_yo(b.user()).unwrap();
    let mut events = Vec::new();
    for week in 1..=4 {
        later(&b, week * 7 * DAY + HOUR);
        events.extend(b.maintenance().unwrap());
        b.acknowledge_events();
    }
    assert_eq!(yos(&events, &a.user()), 1, "the first one, while B was still about");
    a.send_yo(b.user()).unwrap();
    a.send_yo(b.user()).unwrap();
    hub.hub.prune(oy_hub::now_ms() + 29 * DAY).unwrap();
    later(&b, 4 * 7 * DAY + HOUR + 30 * DAY);
    let events = b.drain();
    assert_eq!(yos(&events, &a.user()), 2, "{}", describe(&events));
    b.send_yo(a.user()).unwrap();
    later(&a, 30 * DAY);
    assert_eq!(yos(&a.drain(), &b.user()), 1);
    a.send_yo(b.user()).unwrap();
    assert_eq!(yos(&b.drain(), &a.user()), 1);
    for phone in [&a, &b] {
        let (dropped, why) = phone.core_for_tests(|c| (c.dropped(), c.drop_reasons().to_vec()));
        assert_eq!(dropped, 0, "{why:?}");
    }
}

/// The state's file shared by the app and its notification service: the sealed state with how often it was saved,
/// and the lock between them.
/// The notification service opens the app's state as a guest while the app has it open (in memory, between
/// calls): it decrypts the pushed Yos and returns them for the notification; the app, at its next call, takes in
/// the newer state (the session moved on), shows the Yos once and goes on writing in the same sessions.
#[test]
fn the_notification_service_decrypts_while_the_app_holds_the_state() {
    let hub = TestHub::start();
    let n = random_u64() % 1_000_000_000;
    let disk = Disk::new();
    let a = YoClient::register_username_db(
        App::new(Http::new(hub.url())),
        disk.db(),
        KEY.to_vec(),
        Some(Process::new(&disk)),
        username(n),
        None,
        None,
        None,
        Some("ALICE".into()),
        0,
        String::new(),
        None,
    )
    .unwrap();
    let b = Phone::new(&hub, &username(n + 1), Some("BOB"));
    a.send_yo(b.user()).unwrap();
    assert_eq!(yos(&b.drain(), &a.user_id()), 1);
    for round in 0..3 {
        b.send_yo(a.user_id()).unwrap();
        b.send_yo(a.user_id()).unwrap();
        // The push: the extension's own process, a turn for each of its steps.
        let guest =
            YoClient::open_db(App::new(Http::new(hub.url())), disk.db(), KEY.to_vec(), true, Some(Process::new(&disk)))
                .unwrap();
        let shown = guest.sync(0).unwrap();
        guest.after_sync().unwrap();
        guest.acknowledge_events();
        drop(guest);
        assert_eq!(yos(&shown, &b.user()), 2, "round {round}: decrypted by the extension");
        // The app comes back: what the extension received, once.
        let events = a.saved_events().unwrap();
        a.acknowledge_events();
        assert_eq!(yos(&events, &b.user()), 2, "round {round}: handed to the app");
        assert!(a.sync(0).unwrap().is_empty(), "round {round}: nothing twice");
        a.acknowledge_events();
        a.after_sync().unwrap();
        a.send_yo(b.user()).unwrap();
        assert_eq!(yos(&b.drain(), &a.user_id()), 1, "round {round}: the app writes on");
    }
    assert!(!disk.is_held());
    assert_eq!(a.core_for_tests(|c| c.dropped()), 0);
    assert_eq!(b.core_for_tests(|c| c.dropped()), 0);
}

/// The friend who had to update writes first once it has: its session is there, so what waited goes with the next
/// delivery, and the friend is no longer "needs update", nor is a Yo to it `Outdated`.
#[test]
fn a_friend_who_updated_and_writes_first_is_no_longer_outdated() {
    let (config, dir) = hub_on_file();
    let hub = TestHub::start_with(config.clone(), "127.0.0.1:0");
    let (a, b) = pair(&hub);
    let updated = old_app(&config, &b.user());
    assert!(matches!(a.send_yo(b.user()), Err(YoError::Outdated)));
    updated();
    b.send_yo(a.user()).unwrap();
    assert_eq!(yos(&a.drain(), &b.user()), 1);
    assert_eq!(a.waiting(), 0, "what waited went with the session B's Yo made");
    assert!(a.contacts().iter().all(|c| !c.outdated), "no longer needs an update");
    a.send_yo(b.user()).unwrap();
    assert_eq!(yos(&b.drain(), &a.user()), 2);
    drop(hub);
    let _ = std::fs::remove_dir_all(dir);
}

/// A Yo the old phone sent before the account moved, taken by the hub, still in the friend's inbox when the friend
/// writes to the account and learns of the new phone (the hub's `409`): it arrives, once. Its device is gone by then,
/// but was not when it sent.
#[test]
fn a_yo_the_old_phone_sent_before_the_move_arrives_after_the_friend_learned_of_it() {
    let hub = TestHub::start();
    let (a, b) = friends(&hub);
    a.send_yo(b.user()).unwrap();
    let a2 = Phone::register(&hub, &a.name, None, Some(a.account_secret()));
    let mut events = b.send_yo(a.user()).unwrap();
    assert_eq!(yos(&a2.drain(), &b.user()), 1);
    events.extend(b.drain());
    assert_eq!(yos(&events, &a.user()), 1, "{}", describe(&events));
    a2.send_yo(b.user()).unwrap();
    assert_eq!(yos(&b.drain(), &a.user()), 1);
}

/// As above, the inbox not readable just then (`503`): the roster waits with the Yo to the account, and the old
/// phone's Yo still opens once the inbox is read.
#[test]
fn the_roster_waits_while_the_inbox_cannot_be_read_first() {
    let hub = TestHub::start();
    let (a, b) = friends(&hub);
    a.send_yo(b.user()).unwrap();
    let a2 = Phone::register(&hub, &a.name, None, Some(a.account_secret()));
    b.http.fault("/v1/inbox?wait=0", Fault::Answer(503));
    let mut events = b.send_yo(a.user()).unwrap_or_default();
    events.extend(b.drain());
    assert_eq!(yos(&events, &a.user()), 1, "{}", describe(&events));
    assert_eq!(b.waiting(), 0);
    assert_eq!(yos(&a2.drain(), &b.user()), 1);
}
