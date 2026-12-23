//! What goes to the hub while a step holds the turn (`StateLock`): on a slow network the other process on the state (the
//! notification service) and every other step wait as long.

use std::sync::{Arc, Mutex};
use std::thread::ThreadId;
use yo::{HttpResult, HttpTransport, MessageKind, SendTarget, YoClient, YoEvent};
use yo_tests::{random_u64, username, AppClient, Disk, Fault, Http, Process, TestHub};

/// The turns taken so far, each with the requests made in it ("POST v1/inbox/ack").
#[derive(Default)]
pub struct Turns {
    owner: Mutex<Option<ThreadId>>,
    taken: Mutex<Vec<Vec<String>>>,
    outside: Mutex<Vec<String>>,
}

impl Turns {
    /// The requests under a turn since the last call, and those without one.
    fn since(&self) -> (Vec<Vec<String>>, Vec<String>) {
        (std::mem::take(&mut self.taken.lock().unwrap()), std::mem::take(&mut self.outside.lock().unwrap()))
    }

    fn note(&self, request: String) {
        match *self.owner.lock().unwrap() == Some(std::thread::current().id()) {
            true => self.taken.lock().unwrap().last_mut().unwrap().push(request),
            false => self.outside.lock().unwrap().push(request),
        }
    }
}

struct Turn(Arc<Process>, Arc<Turns>);

impl yo::StateLock for Turn {
    fn doing(&self, _: String) {}

    fn lock(&self) -> Result<(), yo::YoError> {
        self.0.hold();
        *self.1.owner.lock().unwrap() = Some(std::thread::current().id());
        self.1.taken.lock().unwrap().push(Vec::new());
        Ok(())
    }

    fn held(&self) -> bool {
        yo::StateLock::held(self.0.as_ref())
    }

    fn unlock(&self, _: bool) {
        *self.1.owner.lock().unwrap() = None;
        self.0.release();
    }
}

/// The app's transport, noting each request by its turn.
struct Line(Arc<Http>, Arc<Turns>);

impl HttpTransport for Line {
    fn opened(&self, _: String, _: String, _: u16) {}

    fn request(&self, method: String, path: String, headers: Vec<yo::Header>, body: Vec<u8>) -> HttpResult {
        let route = path.split('?').next().unwrap().split('/').filter(|p| !p.is_empty()).take(3);
        let route: Vec<&str> = route.map(|p| if p.len() > 16 { "ID" } else { p }).collect();
        self.1.note(format!("{method} {}", route.join("/")));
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

/// An account whose turns are watched, as iOS's app: its database, its transport.
struct Watched {
    disk: Arc<Disk>,
    client: Arc<YoClient>,
    http: Arc<Http>,
    turns: Arc<Turns>,
}

fn watched(hub: &TestHub) -> Watched {
    let watched = registered(hub, &Disk::new());
    watched.client.maintenance().unwrap();
    watched
}

/// A new account on `disk`.
fn registered(hub: &TestHub, disk: &Arc<Disk>) -> Watched {
    account(hub, disk, username(random_u64() % 1_000_000_000), None)
}

/// An account on `disk`: a new one, or (`secret`) one moved to a new phone.
fn account(hub: &TestHub, disk: &Arc<Disk>, name: String, secret: Option<Vec<u8>>) -> Watched {
    let (http, turns, disk) = (Http::new(hub.url()), Arc::new(Turns::default()), disk.clone());
    let line = Arc::new(Line(http.clone(), turns.clone()));
    let lock: Arc<dyn yo::StateLock> = Arc::new(Turn(Process::new(&disk), turns.clone()));
    let (key, token) = (vec![7; 32], String::new());
    let client = YoClient::register_username_db(
        line,
        disk.db(),
        key,
        Some(lock),
        name,
        secret,
        None,
        None,
        None,
        0,
        token,
        None,
    );
    let client = client.unwrap();
    client.set_trust_roots(vec![yo_tests::trust_root().to_vec()]).unwrap();
    client.set_zk_params(yo_tests::zk_params()).unwrap();
    Watched { disk, client, http, turns }
}

/// The notification service on the account's database: a client of its own, its turns watched.
fn service_of(who: &Watched) -> (Arc<YoClient>, Arc<Turns>) {
    let turns = Arc::new(Turns::default());
    let line = Arc::new(Line(who.http.clone(), turns.clone()));
    let lock: Arc<dyn yo::StateLock> = Arc::new(Turn(Process::new(&who.disk), turns.clone()));
    let client = YoClient::open_db(line, who.disk.db(), vec![7; 32], true, Some(lock)).unwrap();
    client.set_trust_roots(vec![yo_tests::trust_root().to_vec()]).unwrap();
    (client, turns)
}

fn yo_to(from: &Watched, to: &Watched) {
    from.client.send(SendTarget::Contact { id: to.client.user_id() }, MessageKind::Yo).unwrap();
}

fn yos(events: &[YoEvent]) -> usize {
    events.iter().filter(|e| matches!(e, YoEvent::Message { .. })).count()
}

/// Two accounts that said yes to each other, all of it settled.
fn friends(hub: &TestHub) -> (Watched, Watched) {
    let (a, b) = (watched(hub), watched(hub));
    yo_to(&b, &a);
    assert_eq!(yos(&a.client.sync(0).unwrap()), 1);
    a.client.accept(b.client.user_id()).unwrap();
    for _ in 0..3 {
        a.client.maintenance().unwrap();
        b.client.maintenance().unwrap();
    }
    a.turns.since();
    (a, b)
}

const ACK: &str = "POST v1/inbox/ack";

fn acks(requests: &[String]) -> usize {
    requests.iter().filter(|r| *r == ACK).count()
}

/// The hub is told what was received and saved without the turn: with the next look at the inbox, and as the app comes
/// back in front.
#[test]
fn an_inbox_is_acknowledged_without_the_turn() {
    let hub = TestHub::start();
    let (a, b) = friends(&hub);
    for front in [false, true] {
        yo_to(&b, &a);
        assert_eq!(yos(&a.client.sync(0).unwrap()), 1);
        a.turns.since();
        let again = if front { a.client.maintenance() } else { a.client.sync(0) };
        assert_eq!(yos(&again.unwrap()), 0, "once");
        let (turns, outside) = a.turns.since();
        assert_eq!(acks(&turns.concat()), 0, "front {front}: under a turn: {turns:?}");
        assert_eq!(acks(&outside), 1, "front {front}: {outside:?}");
    }
}

/// An ack that did not arrive goes again, one refused for its time is signed anew at once, and no Yo comes twice.
#[test]
fn an_ack_that_fails_goes_again_and_no_yo_comes_twice() {
    let hub = TestHub::start();
    let (a, b) = friends(&hub);
    for (status, at_once) in [(500, 1), (401, 2)] {
        yo_to(&b, &a);
        assert_eq!(yos(&a.client.sync(0).unwrap()), 1);
        a.turns.since();
        a.http.fault("/v1/inbox/ack", Fault::Answer(status));
        assert_eq!(yos(&a.client.sync(0).unwrap()), 0, "{status}: known");
        assert_eq!(acks(&a.turns.since().1), at_once, "{status}");
        yo_to(&b, &a);
        assert_eq!(yos(&a.client.sync(0).unwrap()), 1, "{status}: the next one, once");
        assert_eq!(yos(&a.client.sync(0).unwrap()), 0);
        assert_eq!(yos(&a.client.sync(0).unwrap()), 0);
        a.turns.since();
        a.client.sync(0).unwrap();
        assert_eq!(acks(&a.turns.since().1), 0, "{status}: all told");
    }
}

/// Signed out, or another account on the same database, while a process still runs on the old one (the notification
/// service between two looks at the inbox, the app's client not closed yet): it sends nothing for that account any more.
#[test]
fn a_client_whose_account_went_away_tells_the_hub_nothing() {
    let hub = TestHub::start();
    for switched in [false, true] {
        let (a, b) = friends(&hub);
        yo_to(&b, &a);
        assert_eq!(yos(&a.client.sync(0).unwrap()), 1);
        yo_to(&b, &a);
        let (service, asked) = service_of(&a);
        assert_eq!(yos(&service.sync(0).unwrap()), 1);
        a.turns.since();
        asked.since();
        a.disk.db().clear().unwrap();
        let other = switched.then(|| registered(&hub, &a.disk));
        let word = a.disk.word();
        for front in [false, true] {
            let went = if front { a.client.maintenance() } else { service.sync(0) };
            assert!(
                matches!(went, Err(yo::YoError::Closed)),
                "switched {switched}, front {front}: {:?}",
                went.map(|e| e.len())
            );
        }
        for (turns, outside) in [a.turns.since(), asked.since()] {
            assert_eq!((turns.concat(), outside), (vec![], vec![]), "switched {switched}: asked for the old account");
        }
        assert_eq!(a.disk.word(), word, "switched {switched}: nothing saved over it");
        drop(other);
    }
}

/// The app comes back in front and the hub does not take the acknowledgement now: it is not tried again under the turn,
/// and the Yo that waits shows all the same, once.
#[test]
fn an_ack_that_fails_in_front_does_not_take_the_turn() {
    let hub = TestHub::start();
    let (a, b) = friends(&hub);
    for (status, faults) in [(500, 1), (429, 1), (401, 2)] {
        yo_to(&b, &a);
        assert_eq!(yos(&a.client.sync(0).unwrap()), 1);
        yo_to(&b, &a);
        a.turns.since();
        (0..faults).for_each(|_| a.http.fault("/v1/inbox/ack", Fault::Answer(status)));
        assert_eq!(yos(&a.client.maintenance().unwrap()), 1, "{status}: the one that waits, once");
        let (turns, outside) = a.turns.since();
        assert_eq!(acks(&turns.concat()), 0, "{status}: under a turn: {turns:?}");
        assert_eq!(acks(&outside), faults, "{status}: {outside:?}");
        assert_eq!(yos(&a.client.maintenance().unwrap()), 0, "{status}: known");
        assert!(acks(&a.turns.since().1) > 0, "{status}: told now");
        a.client.sync(0).unwrap();
        assert_eq!(yos(&a.client.sync(0).unwrap()), 0);
        a.turns.since();
        a.client.sync(0).unwrap();
        assert_eq!(acks(&a.turns.since().1), 0, "{status}: all told");
    }
}

/// A turn that is refused from its `left`th on, `long` times.
struct Refused {
    process: Arc<Process>,
    left: std::sync::atomic::AtomicI64,
    long: std::sync::atomic::AtomicI64,
}

const NEVER: i64 = i64::MAX / 2;

impl Refused {
    fn from(&self, left: i64, long: i64) {
        self.long.store(long, std::sync::atomic::Ordering::SeqCst);
        self.left.store(left, std::sync::atomic::Ordering::SeqCst);
    }
}

fn busy() -> yo::YoError {
    yo::YoError::Network { message: "the turn is not to be had".into() }
}

impl yo::StateLock for Refused {
    fn lock(&self) -> Result<(), yo::YoError> {
        use std::sync::atomic::Ordering::SeqCst;
        let left = self.left.fetch_sub(1, SeqCst);
        if left <= 0 && left > -self.long.load(SeqCst) {
            return Err(busy());
        }
        self.process.hold();
        Ok(())
    }

    fn held(&self) -> bool {
        yo::StateLock::held(self.process.as_ref())
    }

    fn unlock(&self, _: bool) {
        self.process.release();
    }
}

fn refusing(who: &Watched, guest: bool) -> (Arc<YoClient>, Arc<Refused>) {
    let lock = Arc::new(Refused { process: Process::new(&who.disk), left: NEVER.into(), long: 0.into() });
    let turn: Arc<dyn yo::StateLock> = lock.clone();
    let line = Arc::new(Line(who.http.clone(), Arc::default()));
    let client = YoClient::open_db(line, who.disk.db(), vec![7; 32], guest, Some(turn)).unwrap();
    client.set_trust_roots(vec![yo_tests::trust_root().to_vec()]).unwrap();
    client.set_zk_params(yo_tests::zk_params()).unwrap();
    (client, lock)
}

/// A Yo that waits goes out and the hub names the friend's new phone: the inbox is read before the old one goes. Then
/// the turn is refused (the background time is over). The app lives on, and what was read shows in it, once.
#[test]
fn a_turn_refused_after_a_delivery_that_read_the_inbox_hides_no_yo() {
    let hub = TestHub::start();
    let (a, b) = friends(&hub);
    let mut b = b;
    let (app, turn) = refusing(&a, false);
    app.sync(0).unwrap();
    app.acknowledge_events();
    let (user, name) = (b.client.user_id(), b.client.username().unwrap());
    let mut wrong = Vec::new();
    for front in [false, true] {
        for long in [1, NEVER] {
            for left in 0..8 {
                let case = format!("front {front}, {long} from the {left}th");
                a.http.fault("/v1/", Fault::Answer(500));
                _ = app.send(SendTarget::Contact { id: user.clone() }, MessageKind::Yo);
                a.http.faults.lock().unwrap().clear();
                yo_to(&b, &a);
                b = account(&hub, &Disk::new(), name.clone(), Some(b.client.account_secret()));
                turn.from(left, long);
                let came = if front { app.maintenance() } else { app.sync(0) };
                let mut shown = came.map_or(0, |events| yos(&events));
                turn.from(NEVER, 0);
                for _ in 0..4 {
                    shown += yos(&app.sync(0).unwrap());
                }
                if shown != 1 {
                    wrong.push(format!("{case}: {shown} of 1"));
                }
                b.client.maintenance().unwrap();
                assert!(yos(&b.client.sync(0).unwrap()) <= 1);
                yo_to(&b, &a);
                assert_eq!(yos(&app.sync(0).unwrap()), 1, "{case}: the new phone");
                app.acknowledge_events();
            }
        }
    }
    assert!(wrong.is_empty(), "{wrong:#?}");
}

/// Before the inbox is asked the `left`th time from now and each later one, `then` runs; what it says is the answer
/// (none: the hub's).
struct Asked {
    http: Arc<Http>,
    left: std::sync::atomic::AtomicI64,
    then: Mutex<Box<dyn FnMut() -> Option<u16> + Send>>,
    /// The test's own thread: a delivery beside a look asks from another.
    caller: ThreadId,
    /// Only the caller's own looks count, not a delivery's beside it.
    own: std::sync::atomic::AtomicBool,
    /// The hub was not asked in the caller's thread: its look failed.
    missed: std::sync::atomic::AtomicBool,
}

impl HttpTransport for Asked {
    fn opened(&self, _: String, _: String, _: u16) {}

    fn request(&self, method: String, path: String, headers: Vec<yo::Header>, body: Vec<u8>) -> HttpResult {
        let own = std::thread::current().id() == self.caller;
        let counts = own || !self.own.load(std::sync::atomic::Ordering::SeqCst);
        let inbox = method == "GET" && path.starts_with("/v1/inbox") && counts;
        if inbox && self.left.fetch_sub(1, std::sync::atomic::Ordering::SeqCst) <= 0 {
            if let Some(status) = (self.then.lock().unwrap())() {
                if own {
                    self.missed.store(true, std::sync::atomic::Ordering::SeqCst);
                }
                return HttpResult { status, body: Vec::new(), error: None, headers: Vec::new() };
            }
        }
        Line(self.http.clone(), Arc::default()).request(method, path, headers, body)
    }
}

/// The client on `who`'s state whose inbox and turn can be refused.
fn troubled(who: &Watched, guest: bool) -> (Arc<YoClient>, Arc<Asked>, Arc<Refused>) {
    let lock = Arc::new(Refused { process: Process::new(&who.disk), left: NEVER.into(), long: 0.into() });
    let line = Arc::new(Asked {
        http: who.http.clone(),
        left: NEVER.into(),
        then: Mutex::new(Box::new(|| None)),
        caller: std::thread::current().id(),
        own: false.into(),
        missed: false.into(),
    });
    let turn: Arc<dyn yo::StateLock> = lock.clone();
    let client = YoClient::open_db(line.clone(), who.disk.db(), vec![7; 32], guest, Some(turn)).unwrap();
    client.set_trust_roots(vec![yo_tests::trust_root().to_vec()]).unwrap();
    client.set_zk_params(yo_tests::zk_params()).unwrap();
    (client, line, lock)
}

/// `test` in a thread of its own: past `TOO_LONG` it failed, never a test that hangs. It notes where it is.
fn in_time(test: impl FnOnce(&Mutex<String>) + Send + 'static) {
    const TOO_LONG: std::time::Duration = std::time::Duration::from_secs(120);
    let (at, (done, ended)) = (Arc::new(Mutex::new(String::new())), std::sync::mpsc::channel::<()>());
    let noted = at.clone();
    let runs = std::thread::spawn(move || {
        let _done = done;
        test(&noted);
    });
    // Nothing is sent: the sender goes with the test, whether it passed or not.
    if ended.recv_timeout(TOO_LONG) == Err(std::sync::mpsc::RecvTimeoutError::Timeout) {
        panic!("still at it after {TOO_LONG:?}: {}", at.lock().unwrap());
    }
    if let Err(panic) = runs.join() {
        std::panic::resume_unwind(panic);
    }
}

/// `client` closed by another thread, as the app does; whether it is within a moment (else once the step under way is
/// done, which has the client).
fn closes(client: Arc<YoClient>) -> bool {
    let (done, closed) = std::sync::mpsc::channel();
    std::thread::spawn(move || {
        client.close();
        _ = done.send(());
    });
    closed.recv_timeout(std::time::Duration::from_millis(300)).is_ok()
}

/// Signed out while a step waits for the turn another process has: that is done at once, and the step ends with the
/// turn, handing nothing out.
#[test]
fn a_client_is_closed_while_a_step_waits_for_the_turn() {
    in_time(|at| {
        let hub = TestHub::start();
        for front in [false, true] {
            *at.lock().unwrap() = format!("front {front}");
            let (a, b) = friends(&hub);
            yo_to(&b, &a);
            let (app, _, _) = troubled(&a, false);
            let other = Process::new(&a.disk);
            other.hold();
            let step = app.clone();
            let waits = std::thread::spawn(move || if front { step.maintenance() } else { step.sync(0) });
            std::thread::sleep(std::time::Duration::from_millis(300));
            assert!(!waits.is_finished(), "it waits");
            assert!(closes(app), "front {front}: closed only with the turn");
            other.release();
            assert!(matches!(waits.join().unwrap(), Err(yo::YoError::Closed)), "front {front}");
        }
    });
}

/// A Yo for B waits at A, one of B's for A at the hub, and B has a new phone: the delivery reads A's inbox.
fn delivery_that_reads(hub: &TestHub, app: &YoClient, a: &Watched, b: &Watched) -> Watched {
    a.http.fault("/v1/", Fault::Answer(500));
    _ = app.send(SendTarget::Contact { id: b.client.user_id() }, MessageKind::Yo);
    a.http.faults.lock().unwrap().clear();
    yo_to(b, a);
    account(hub, &Disk::new(), b.client.username().unwrap(), Some(b.client.account_secret()))
}

/// Who asks once (a push's worker, the notification service, "Back Up Now", leaving a group) goes by the answer: "came"
/// says the inbox was read, so with a Yo left at the hub it is a failure, whatever a delivery brought. That shows
/// with the next call, once, also if the app takes note of others first or starts anew.
#[test]
fn a_look_that_failed_says_so_whatever_a_delivery_brought() {
    in_time(|at| {
        use std::sync::atomic::Ordering::SeqCst;
        let hub = TestHub::start();
        let (a, mut b) = friends(&hub);
        let (mut app, mut line, mut turn) = troubled(&a, false);
        app.sync(0).unwrap();
        app.acknowledge_events();
        let (mut wrong, mut failed) = (Vec::new(), 0);
        for front in [false, true] {
            // The inbox's answer, or no turn from then on.
            for refused in [Some(500), Some(429), None] {
                for asked in 0..4 {
                    for after in ["", "acknowledged", "started anew"] {
                        let case = format!("front {front}, {refused:?} at the {asked}th, {after:?}");
                        *at.lock().unwrap() = case.clone();
                        b = delivery_that_reads(&hub, &app, &a, &b);
                        let (from, to, late) = (b.client.clone(), a.client.user_id(), Arc::new(Mutex::new(0)));
                        let (sent, no_turn) = (late.clone(), turn.clone());
                        *line.then.lock().unwrap() = Box::new(move || {
                            let mut sent = sent.lock().unwrap();
                            if *sent == 0 {
                                from.send(SendTarget::Contact { id: to.clone() }, MessageKind::Yo).unwrap();
                                *sent = 1;
                            }
                            if refused.is_none() {
                                no_turn.from(0, NEVER);
                            }
                            refused
                        });
                        line.own.store(!front, SeqCst);
                        line.left.store(asked, SeqCst);
                        let came = if front { app.maintenance() } else { app.sync(0) };
                        line.left.store(NEVER, SeqCst);
                        turn.from(NEVER, 0);
                        let sent = 1 + *late.lock().unwrap();
                        let mut shown = came.as_ref().map_or(0, |events| yos(events));
                        failed += usize::from(came.is_err());
                        if line.missed.swap(false, SeqCst) && came.is_ok() {
                            wrong.push(format!("{case}: \"came\", with {shown} of {sent}"));
                        }
                        match after {
                            "acknowledged" => app.acknowledge_events(),
                            "started anew" => (app, line, turn) = troubled(&a, false),
                            _ => {}
                        }
                        // Only what the call did hand out is shown: started anew, that comes again.
                        if after == "started anew" {
                            shown = 0;
                        }
                        shown += yos(&app.saved_events().unwrap());
                        for _ in 0..4 {
                            shown += yos(&app.sync(0).unwrap());
                        }
                        if shown != sent {
                            wrong.push(format!("{case}: {shown} of {sent} shown"));
                        }
                        app.acknowledge_events();
                        b.client.maintenance().unwrap();
                    }
                }
            }
        }
        assert!(wrong.is_empty(), "{wrong:#?}");
        assert!(failed > 0);
    });
}

/// Signed out by the other process while the inbox is asked, and no turn after it: nothing of that account is handed
/// out, in the notification service as in the app.
#[test]
fn an_account_that_went_away_hands_nothing_out() {
    in_time(|at| {
        use std::sync::atomic::Ordering::SeqCst;
        let hub = TestHub::start();
        let mut went = 0;
        for guest in [false, true] {
            for front in [false, true] {
                for closed in [false, true] {
                    for asked in 0..3 {
                        let case = format!("guest {guest}, front {front}, closed {closed}, at the {asked}th");
                        *at.lock().unwrap() = case.clone();
                        let (a, b) = friends(&hub);
                        let (app, line, turn) = troubled(&a, guest);
                        app.sync(0).unwrap();
                        delivery_that_reads(&hub, &app, &a, &b);
                        let (db, no_turn, own) = (a.disk.db(), turn.clone(), Arc::downgrade(&app));
                        let away = Arc::new(std::sync::atomic::AtomicBool::new(false));
                        let gone = away.clone();
                        *line.then.lock().unwrap() = Box::new(move || {
                            let away = match closed {
                                true => closes(own.upgrade().unwrap()),
                                false => db.clear().is_ok(),
                            };
                            gone.store(away, SeqCst);
                            no_turn.from(0, NEVER);
                            None
                        });
                        line.left.store(asked, SeqCst);
                        let came = if front { app.maintenance() } else { app.sync(0) };
                        if away.load(SeqCst) {
                            went += 1;
                            assert!(came.is_err(), "{case}: {} handed out", came.unwrap().len());
                        }
                    }
                }
            }
        }
        assert!(went > 0);
    });
}

/// "Leave the group?" with nobody else in it, as it looks: the inbox could not be read, so nobody knows.
#[test]
fn leaving_a_group_unread_is_no_answer() {
    in_time(|at| {
        use std::sync::atomic::Ordering::SeqCst;
        let hub = TestHub::start();
        let (a, b) = friends(&hub);
        let (app, line, _turn) = troubled(&a, false);
        line.own.store(true, SeqCst);
        let group = app.create_group("G".into(), Vec::new()).unwrap().id;
        app.maintenance().unwrap();
        let mut b = b;
        for asked in 0..3 {
            b = delivery_that_reads(&hub, &app, &a, &b);
            *at.lock().unwrap() = format!("at the {asked}th");
            let (from, to, mut late) = (b.client.clone(), a.client.user_id(), false);
            *line.then.lock().unwrap() = Box::new(move || {
                if !std::mem::replace(&mut late, true) {
                    from.send(SendTarget::Contact { id: to.clone() }, MessageKind::Yo).unwrap();
                }
                Some(500)
            });
            line.left.store(asked, SeqCst);
            let left = app.leaving_group(group.clone());
            let failed = line.left.swap(NEVER, SeqCst) < 0;
            let mut shown = left.as_ref().map_or(0, |left| yos(&left.events));
            let sent = 1 + usize::from(failed);
            let missed = line.missed.swap(false, SeqCst);
            assert!(!missed || left.is_err(), "at the {asked}th: an answer, with {shown} of {sent} read");
            for _ in 0..3 {
                shown += yos(&app.sync(0).unwrap());
            }
            assert_eq!(shown, sent, "at the {asked}th");
            app.acknowledge_events();
            b.client.maintenance().unwrap();
        }
    });
}
