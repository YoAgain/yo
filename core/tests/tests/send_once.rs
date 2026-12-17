//! A Yo from outside the app (a widget, the Action button) whose background time ends while it is sent: iOS takes the
//! turn on the shared state back (apps/ios SharedAccess), from then on every step of that send fails. Whenever it ends,
//! one tap is one Yo.

use std::sync::atomic::{AtomicBool, Ordering::SeqCst};
use std::sync::{Arc, Barrier, Mutex};
use yo::{HttpResult, HttpTransport, MessageKind, OneSend, SendTarget, YoClient, YoError, YoEvent};
use yo_tests::{random_u64, register_on, username, AppClient, Disk, Http, Process, TestHub};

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

struct Turn(Arc<Process>, Arc<AtomicBool>);

impl yo::StateLock for Turn {
    fn lock(&self) -> Result<(), YoError> {
        match self.1.load(SeqCst) {
            true => Err(YoError::Network { message: "shared storage is not available now".into() }),
            false => yo::StateLock::lock(self.0.as_ref()),
        }
    }
    fn held(&self) -> bool {
        !self.1.load(SeqCst) && yo::StateLock::held(self.0.as_ref())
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
    let ended = Arc::new(AtomicBool::new(false));
    let phone = Arc::new(Phone { http: Http::new(hub.url()), ended: ended.clone(), ends });
    let turn = Arc::new(Turn(Process::new(disk), ended.clone()));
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
    assert!(matches!(app.send_once(to(&friend), MessageKind::Yo, tap), Err(YoError::Blocked)));
}
