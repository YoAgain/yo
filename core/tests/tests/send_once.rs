//! A Yo from outside the app (a widget, the Action button) whose background time ends while it is sent: iOS takes the
//! turn on the shared state back (apps/ios SharedAccess), from then on every step of that send fails. Whenever it ends,
//! one tap is one Yo.

use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering::SeqCst};
use std::sync::{Arc, Barrier, Mutex};
use yo::{HttpResult, HttpTransport, MessageKind, OneSend, SendTarget, YoClient, YoError, YoEvent};
use yo_tests::{
    random_u64, register, register_on, user_id, username, AppClient, Disk, Fault, Http, Lying, Process, TestHub,
};

/// When the widget's background time ends.
#[derive(Clone, Copy, PartialEq)]
enum Ends {
    Never,
    /// Before it has the turn even once.
    AtStart,
    /// With the hub's answer to its first request, whatever that is (no session yet: the friend's keys).
    AtFirstAnswer,
    /// With the hub's answer to the Yo's delivery: the hub has it.
    AtDelivery,
    /// As the Yo's delivery leaves: the hub never hears of it.
    BeforeDelivery,
}

struct Phone {
    http: Arc<Http>,
    ended: Arc<AtomicBool>,
    ends: Ends,
}

/// A phone past the hub's limit by address.
struct Limited(AtomicUsize);

impl HttpTransport for Limited {
    fn opened(&self, _: String, _: String, _: u16) {}

    fn request(&self, _: String, _: String, _: Vec<yo::Header>, _: Vec<u8>) -> HttpResult {
        self.0.fetch_add(1, SeqCst);
        HttpResult { status: 429, body: b"ip 30".to_vec(), error: None, headers: Vec::new() }
    }
}

impl HttpTransport for Phone {
    fn opened(&self, _: String, _: String, _: u16) {}

    fn request(&self, method: String, path: String, headers: Vec<yo::Header>, body: Vec<u8>) -> HttpResult {
        let failed = |e: String| HttpResult { status: 0, body: Vec::new(), error: Some(e), headers: Vec::new() };
        let delivery = method == "POST" && path.starts_with("/v1/inbox/");
        if self.ends == Ends::BeforeDelivery && delivery {
            self.ended.store(true, SeqCst);
            return failed("cut off".into());
        }
        let headers: Vec<(String, String)> = headers.into_iter().map(|h| (h.name, h.value)).collect();
        let answer = yo_core::Transport::request(self.http.as_ref(), &method, &path, &headers, &body);
        if self.ends == Ends::AtFirstAnswer || self.ends == Ends::AtDelivery && delivery {
            self.ended.store(true, SeqCst);
        }
        match answer {
            Ok(r) => HttpResult { status: r.status, body: r.body, error: None, headers: Vec::new() },
            Err(e) => failed(e),
        }
    }
}

/// The widget's turn on the state: gone once its time ended, and no save goes while the disk is full.
struct Turn(Arc<Process>, Arc<AtomicBool>, Arc<Disk>);

impl yo::StateLock for Turn {
    fn front(&self) -> bool {
        true
    }

    fn doing(&self, _: String) {}

    fn lock(&self) -> Result<(), YoError> {
        match self.1.load(SeqCst) {
            true => Err(YoError::Network { message: "shared storage is not available now".into() }),
            false => yo::StateLock::lock(self.0.as_ref()),
        }
    }
    fn held(&self) -> bool {
        !self.1.load(SeqCst) && !self.2.full.load(SeqCst) && yo::StateLock::held(self.0.as_ref())
    }
    fn unlock(&self, saved: bool) {
        yo::StateLock::unlock(self.0.as_ref(), saved);
    }
}

/// The tap as the app keeps it on the phone (LateYos.swift): what the app and the widget both see.
#[derive(Default)]
struct Tap(Mutex<(Kept, usize)>);

#[derive(Default, Clone, Copy, Debug, PartialEq)]
enum Kept {
    #[default]
    Due,
    Going,
    Queued,
}

impl Tap {
    fn kept(&self) -> Kept {
        self.0.lock().unwrap().0
    }
}

impl OneSend for Tap {
    fn take(&self) -> bool {
        let mut tap = self.0.lock().unwrap();
        let due = tap.0 == Kept::Due;
        if due {
            tap.0 = Kept::Going;
        }
        due
    }
    fn put_back(&self) {
        self.0.lock().unwrap().0 = Kept::Due;
    }
    fn queued(&self) {
        let mut tap = self.0.lock().unwrap();
        *tap = (Kept::Queued, tap.1 + 1);
    }
}

const KEY: [u8; 32] = [7; 32];

fn to(c: &YoClient) -> SendTarget {
    SendTarget::Contact { id: c.user_id() }
}

fn account(hub: &TestHub, disk: Arc<Disk>) -> Arc<YoClient> {
    let phone = Arc::new(Phone { http: Http::new(hub.url()), ended: Arc::default(), ends: Ends::Never });
    let name = username(random_u64() % 1_000_000_000);
    register_on(phone, disk, KEY.to_vec(), name, None, None, None, 0, String::new()).unwrap()
}

/// Two friends with a session both ways: the sender, its state on a shared disk, and the receiver.
fn friends(hub: &TestHub) -> (Arc<YoClient>, Arc<Disk>, Arc<YoClient>) {
    let disk = Disk::new();
    let (a, b) = (account(hub, disk.clone()), account(hub, Disk::new()));
    a.send(to(&b), MessageKind::Yo).unwrap();
    assert_eq!(yos(&b), 1);
    b.send(to(&a), MessageKind::Yo).unwrap();
    assert_eq!(yos(&a), 1);
    (a, disk, b)
}

/// One sync, what waits in the outbox sent with it: the Yos that came.
fn yos(c: &YoClient) -> usize {
    let events = c.sync(0).unwrap();
    c.after_sync().unwrap();
    let yo = |e: &&YoEvent| {
        matches!(
            e,
            YoEvent::Message { kind: MessageKind::Yo, .. } | YoEvent::GroupMessage { kind: MessageKind::Yo, .. }
        )
    };
    events.iter().filter(yo).count()
}

/// A widget's process, a guest on the app's state.
fn widget(hub: &TestHub, disk: &Arc<Disk>, ends: Ends) -> Arc<YoClient> {
    widget_on(Http::new(hub.url()), disk, ends, Arc::default())
}

/// `widget` over `http`, its time over once `ended`.
fn widget_on(http: Arc<Http>, disk: &Arc<Disk>, ends: Ends, ended: Arc<AtomicBool>) -> Arc<YoClient> {
    let phone = Arc::new(Phone { http, ended: ended.clone(), ends });
    let turn = Arc::new(Turn(Process::new(disk), ended.clone(), disk.clone()));
    let guest = YoClient::open_db(phone, disk.db(), KEY.to_vec(), true, Some(turn)).unwrap();
    ended.store(ends == Ends::AtStart, SeqCst);
    guest
}

/// The tap cut off at `ends`, then sent by the app; what the tap was after the widget, and how many Yos arrived.
fn cut_off(hub: &TestHub, ends: Ends) -> (Kept, usize) {
    let (app, disk, friend) = friends(hub);
    let tap = Arc::new(Tap::default());
    _ = widget(hub, &disk, ends).send_once(to(&friend), MessageKind::Yo, tap.clone());
    let kept = tap.kept();
    for _ in 0..2 {
        app.send_once(to(&friend), MessageKind::Yo, tap.clone()).unwrap();
        yos(&app);
    }
    assert_eq!(tap.0.lock().unwrap().1, 1, "queued once");
    (kept, yos(&friend))
}

#[test]
fn a_yo_the_outbox_has_is_never_told_unsent() {
    let hub = TestHub::start();
    for ends in [Ends::AtDelivery, Ends::BeforeDelivery] {
        let (app, disk, friend) = friends(&hub);
        // Told it did not go, its sender sends it again.
        if widget(&hub, &disk, ends).send(to(&friend), MessageKind::Yo).is_err() {
            app.send(to(&friend), MessageKind::Yo).unwrap();
        }
        yos(&app);
        assert_eq!(yos(&friend), 1, "one tap, one Yo");
    }
}

#[test]
fn time_over_before_the_send_leaves_it_to_the_app() {
    assert_eq!(cut_off(&TestHub::start(), Ends::AtStart), (Kept::Due, 1));
}

#[test]
fn time_over_once_the_hub_has_it_sends_no_second() {
    assert_eq!(cut_off(&TestHub::start(), Ends::AtDelivery), (Kept::Queued, 1));
}

#[test]
fn time_over_as_it_leaves_goes_from_the_outbox() {
    assert_eq!(cut_off(&TestHub::start(), Ends::BeforeDelivery), (Kept::Queued, 1));
}

#[test]
fn time_over_while_the_first_session_opens_leaves_it_to_the_app() {
    let hub = TestHub::start();
    let disk = Disk::new();
    let (app, friend) = (account(&hub, disk.clone()), account(&hub, Disk::new()));
    let tap = Arc::new(Tap::default());
    let cut = widget(&hub, &disk, Ends::AtFirstAnswer).send_once(to(&friend), MessageKind::Yo, tap.clone());
    assert!(cut.is_err());
    assert_eq!(tap.kept(), Kept::Due);
    assert!(app.send_once(to(&friend), MessageKind::Yo, tap.clone()).unwrap().is_some());
    assert!(app.send_once(to(&friend), MessageKind::Yo, tap).unwrap().is_none());
    assert_eq!(yos(&friend), 1);
}

/// The first Yo to someone, from Siri or a widget past the hub's limit: told as taken, so it must be: the app started
/// next sends it once, by either way of sending.
#[test]
fn a_first_yo_past_the_hubs_limit_is_in_the_outbox() {
    let hub = TestHub::start();
    for once in [true, false] {
        let disk = Disk::new();
        let (app, friend) = (account(&hub, disk.clone()), account(&hub, Disk::new()));
        drop(app);
        let limited = Arc::new(Limited(AtomicUsize::new(0)));
        let turn = Arc::new(Turn(Process::new(&disk), Arc::default(), disk.clone()));
        let guest = YoClient::open_db(limited.clone(), disk.db(), KEY.to_vec(), true, Some(turn)).unwrap();
        let tap = Arc::new(Tap::default());
        if once {
            assert!(guest.send_once(to(&friend), MessageKind::Yo, tap.clone()).unwrap().is_some());
            assert_eq!(*tap.0.lock().unwrap(), (Kept::Queued, 1), "never sent a second time by the app");
        } else {
            guest.send(to(&friend), MessageKind::Yo).unwrap();
        }
        assert_eq!(limited.0.load(SeqCst), 1, "asked once");
        drop(guest);
        let app = widget(&hub, &disk, Ends::Never);
        app.deliver().unwrap();
        app.deliver().unwrap();
        assert_eq!((app.waiting(), yos(&friend)), (0, 1), "once: {once}");
    }
}

#[test]
fn the_app_and_the_widget_at_once_send_one() {
    let hub = TestHub::start();
    let (app, disk, friend) = friends(&hub);
    for round in 0..20 {
        let tap = Arc::new(Tap::default());
        let start = Arc::new(Barrier::new(2));
        let both = [app.clone(), widget(&hub, &disk, Ends::Never)].map(|client| {
            let (tap, start, to) = (tap.clone(), start.clone(), to(&friend));
            std::thread::spawn(move || {
                start.wait();
                client.send_once(to, MessageKind::Yo, tap).unwrap().is_some()
            })
        });
        let sent = both.map(|one| one.join().unwrap());
        assert_eq!(sent.iter().filter(|sent| **sent).count(), 1, "round {round}");
        yos(&app);
        assert_eq!(yos(&friend), 1, "round {round}");
    }
}

#[test]
fn a_yo_to_a_group_is_sent_once_too() {
    let hub = TestHub::start();
    let (app, disk, friend) = friends(&hub);
    let group = app.create_group("Night".into(), vec![friend.user_id()]).unwrap().id;
    yos(&friend);
    friend.accept_group(group.clone()).unwrap();
    yos(&app);
    let to = || SendTarget::Group { id: group.clone() };
    for ends in [Ends::AtStart, Ends::AtDelivery, Ends::BeforeDelivery] {
        let tap = Arc::new(Tap::default());
        _ = widget(&hub, &disk, ends).send_once(to(), MessageKind::Yo, tap.clone());
        app.send_once(to(), MessageKind::Yo, tap).unwrap();
        yos(&app);
        assert_eq!(yos(&friend), 1);
    }
}

#[test]
fn a_refusal_is_told_as_one() {
    let hub = TestHub::start();
    let (app, _, friend) = friends(&hub);
    app.set_blocked(friend.user_id(), true).unwrap();
    let tap = Arc::new(Tap::default());
    assert!(matches!(app.send_once(to(&friend), MessageKind::Yo, tap.clone()), Err(YoError::Blocked)));
    assert_eq!(*tap.0.lock().unwrap(), (Kept::Going, 0), "told, never sent again");
    let tap = Arc::new(Tap::default());
    let empty = SendTarget::Group { id: app.create_group("Empty".into(), Vec::new()).unwrap().id };
    assert!(matches!(app.send_once(empty, MessageKind::Yo, tap.clone()), Err(YoError::GroupEmpty)));
    assert_eq!(*tap.0.lock().unwrap(), (Kept::Due, 0), "never in the outbox");
    yos(&app);
    assert_eq!(yos(&friend), 0);
}

/// What happens to a send that cannot go in steps (`send_once`'s last way), as it begins.
#[derive(Clone, Copy, Debug, PartialEq)]
enum Meets {
    Nothing,
    FullDisk,
    /// Its time is over.
    End,
}

/// A tap whose first two tries find no room to save, so it goes the last way: its third take.
struct LastWay {
    tap: Tap,
    takes: AtomicUsize,
    disk: Arc<Disk>,
    ended: Arc<AtomicBool>,
    meets: Meets,
}

impl OneSend for LastWay {
    fn take(&self) -> bool {
        let last = self.takes.fetch_add(1, SeqCst) == 2;
        self.disk.full.store(!last || self.meets == Meets::FullDisk, SeqCst);
        self.ended.store(last && self.meets == Meets::End, SeqCst);
        self.tap.take()
    }
    fn put_back(&self) {
        self.disk.full.store(false, SeqCst);
        self.tap.put_back();
    }
    fn queued(&self) {
        self.tap.queued();
    }
}

/// A Yo sent the last way, to a friend or a group: what the widget's call said, how the tap was kept, and how many
/// Yos arrived once the app went on with it.
fn last_way(group: bool, meets: Meets, ends: Ends, answer: Option<u16>) -> (Result<bool, YoError>, Kept, usize) {
    let hub = TestHub::start();
    let (app, disk, friend) = friends(&hub);
    let group = group.then(|| {
        let id = app.create_group("Night".into(), vec![friend.user_id()]).unwrap().id;
        yos(&friend);
        friend.accept_group(id.clone()).unwrap();
        yos(&app);
        id
    });
    let to = || group.clone().map_or_else(|| to(&friend), |id| SendTarget::Group { id });
    let ended = Arc::<AtomicBool>::default();
    let http = Http::new(hub.url());
    if let Some(status) = answer {
        http.fault(&oyip::net::api::deliver_path(&user_id(&friend.user_id())), Fault::Answer(status));
    }
    let guest = widget_on(http, &disk, ends, ended.clone());
    let once = Arc::new(LastWay { tap: Tap::default(), takes: AtomicUsize::new(0), disk: disk.clone(), ended, meets });
    let said = guest.send_once(to(), MessageKind::Yo, once.clone()).map(|sent| sent.is_some());
    assert_eq!(once.takes.load(SeqCst), 3, "the last way");
    disk.full.store(false, SeqCst);
    let tap = Arc::new(Tap(Mutex::new(*once.tap.0.lock().unwrap())));
    let kept = tap.kept();
    for _ in 0..2 {
        app.send_once(to(), MessageKind::Yo, tap.clone()).unwrap();
        yos(&app);
    }
    (said, kept, yos(&friend))
}

/// The disk full, or the time over, before the outbox has it: nothing of it is saved, so the app sends it.
#[test]
fn the_last_way_gives_back_a_yo_that_was_not_saved() {
    for group in [false, true] {
        for meets in [Meets::FullDisk, Meets::End] {
            let (said, kept, arrived) = last_way(group, meets, Ends::Never, None);
            assert!(matches!(said, Err(YoError::Save { .. })), "{said:?}");
            assert_eq!((kept, arrived), (Kept::Due, 1), "group {group}, {meets:?}");
        }
    }
}

/// Saved, whatever comes after: it goes from the outbox, once.
#[test]
fn the_last_way_keeps_a_saved_yo_queued() {
    for group in [false, true] {
        for ends in [Ends::Never, Ends::AtDelivery, Ends::BeforeDelivery] {
            let (said, kept, arrived) = last_way(group, Meets::Nothing, ends, None);
            assert!(matches!(said, Ok(true)), "{said:?}");
            assert_eq!((kept, arrived), (Kept::Queued, 1), "group {group}");
        }
    }
}

/// The hub refuses it for good, or knows the friend no more: the refusal is told. The core says so with the same errors
/// it has before a save, so nobody knows, and it is never sent again.
#[test]
fn the_last_way_tells_a_refusal_and_never_sends_it_again() {
    let (said, kept, arrived) = last_way(false, Meets::Nothing, Ends::Never, Some(400));
    assert!(matches!(said, Err(YoError::Refused { status: 400 })), "{said:?}");
    assert_eq!((kept, arrived), (Kept::Going, 0));
    let (said, kept, arrived) = last_way(false, Meets::Nothing, Ends::Never, Some(404));
    assert!(matches!(said, Err(YoError::NotOnYo)), "{said:?}");
    assert_eq!((kept, arrived), (Kept::Going, 0));
}

/// A friend whose app is too old for sessions: `Outdated`, and the Yo waits in the outbox. Given back, it would go twice.
#[test]
fn a_yo_that_waits_for_the_friends_update_goes_once() {
    let (config, dir) = crate::flows::hub_on_file();
    let hub = TestHub::start_with(config.clone(), "127.0.0.1:0");
    let disk = Disk::new();
    let (app, friend) = (account(&hub, disk.clone()), account(&hub, Disk::new()));
    let updated = crate::flows::old_app(&config, &friend.user_id());
    let tap = Arc::new(Tap::default());
    let said = widget(&hub, &disk, Ends::Never).send_once(to(&friend), MessageKind::Yo, tap.clone());
    assert!(matches!(said, Err(YoError::Outdated)));
    assert_eq!(*tap.0.lock().unwrap(), (Kept::Queued, 1));
    assert!(app.send_once(to(&friend), MessageKind::Yo, tap).unwrap().is_none());
    updated();
    let later = oy_hub::now_ms() + 3601 * 1000;
    app.core_for_tests(|c| c.set_clock(Arc::new(move || later)));
    app.deliver().unwrap();
    assert_eq!(yos(&friend), 1);
    drop(hub);
    let _ = std::fs::remove_dir_all(dir);
}

/// `Lying` as the apps' transport, counting the messages the hub took.
struct Liar(Arc<Lying>, Arc<AtomicUsize>);

impl HttpTransport for Liar {
    fn opened(&self, _: String, _: String, _: u16) {}

    fn request(&self, method: String, path: String, headers: Vec<yo::Header>, body: Vec<u8>) -> HttpResult {
        let headers: Vec<(String, String)> = headers.into_iter().map(|h| (h.name, h.value)).collect();
        match yo_core::Transport::request(self.0.as_ref(), &method, &path, &headers, &body) {
            Ok(r) => {
                if oyip::net::api::anonymous(&method, &path)
                    && path.starts_with(oyip::net::api::INBOX)
                    && r.status == oyip::net::api::status::ACCEPTED
                {
                    self.1.fetch_add(1, SeqCst);
                }
                HttpResult { status: r.status, body: r.body, error: None, headers: Vec::new() }
            }
            Err(e) => HttpResult { status: 0, body: Vec::new(), error: Some(e), headers: Vec::new() },
        }
    }
}

/// A verified friend whose key is another at the hub from now on; and the count of messages the hub took.
fn friend_with_a_new_key(hub: &TestHub) -> (Arc<YoClient>, impl Fn() -> SendTarget, Arc<AtomicUsize>) {
    let n = random_u64() % 100_000_000;
    let (name, new_name) = (username(n), username(n + 1));
    let lying = Lying::new(hub.url());
    let taken = Arc::new(AtomicUsize::new(0));
    let http = Arc::new(Liar(lying.clone(), taken.clone()));
    let app =
        register_on(http, Disk::new(), KEY.to_vec(), username(n + 2), None, None, None, 0, String::new()).unwrap();
    let mut friend = register(Http::new(hub.url()), &name, None);
    let id = friend.user_id().to_owned();
    let to = move || SendTarget::Contact { id: id.clone() };
    app.send(to(), MessageKind::Yo).unwrap();
    friend.sync(0).unwrap();
    friend.accept(&app.user_id()).unwrap();
    yos(&app);
    app.set_verified(friend.user_id().to_owned(), true).unwrap();
    let stand_in = register(Http::new(hub.url()), &new_name, None);
    let asker = register(Http::new(hub.url()), &username(n + 3), None);
    lying.lie(&friend, &name, &stand_in, &new_name, asker);
    (app, to, taken)
}

/// The hub names the new key as the Yo is delivered: it waits in the outbox until the key is confirmed, and says so.
/// The next ones are never queued, and say that. Told alike, one of the two is sent twice or never.
#[test]
fn a_yo_held_for_a_new_key_is_told_from_one_never_queued() {
    let hub = TestHub::start();
    let (app, to, _) = friend_with_a_new_key(&hub);
    for (kept, held) in [((Kept::Queued, 1), true), ((Kept::Due, 0), false)] {
        let tap = Arc::new(Tap::default());
        let said = app.send_once(to(), MessageKind::Yo, tap.clone()).map(|sent| sent.is_some());
        assert_eq!(matches!(said, Err(YoError::Held)), held, "{said:?}");
        assert_eq!(matches!(said, Err(YoError::Unconfirmed)), !held, "{said:?}");
        assert_eq!(*tap.0.lock().unwrap(), kept);
        assert_eq!(app.waiting(), 1);
    }
    let (app, to, _) = friend_with_a_new_key(&hub);
    assert!(matches!(app.send(to(), MessageKind::Yo), Err(YoError::Held)));
    assert!(matches!(app.send(to(), MessageKind::Yo), Err(YoError::Unconfirmed)));
    assert_eq!(app.waiting(), 1);
}

/// Two photos to a new key, one queued and one not (`product_wait_of` says which): once the key is confirmed the outbox
/// sends the first and the app the second, each once. (Counted at the hub: the stand-in cannot read what is for `user`.)
#[test]
fn two_photos_to_a_new_key_go_once_each() {
    let hub = TestHub::start();
    let (app, to, taken) = friend_with_a_new_key(&hub);
    let photos = [b"one", b"two"].map(|photo| yo::seal_media(photo.repeat(100), 8, 8).unwrap().media);
    let send = |at: usize| app.send(to(), MessageKind::Photo { media: photos[at].clone() }).map(|_| ());
    let waits = [0, 1].map(|at| yo::product_wait_of(&send(at).unwrap_err()).unwrap());
    assert_eq!(waits.map(|w| w.queued), [true, false]);
    assert!(waits.iter().all(|w| w.text == yo_ui::Text::ConfirmNewKey));
    let before = taken.load(SeqCst);
    let went = || taken.load(SeqCst) - before;
    let SendTarget::Contact { id } = to() else { unreachable!() };
    app.confirm_identity(id).unwrap();
    app.deliver().unwrap();
    assert_eq!((went(), app.waiting()), (1, 0));
    send(1).unwrap();
    app.deliver().unwrap();
    assert_eq!((went(), app.waiting()), (2, 0));
}
