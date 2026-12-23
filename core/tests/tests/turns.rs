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
    fn doing(&self, _: String) {}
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

/// Back in front with nothing to tell the hub, a delivery reads the inbox: what it saved is told before the maintenance,
/// without the turn too.
#[test]
fn what_a_delivery_read_is_acknowledged_without_the_turn() {
    let hub = TestHub::start();
    let (a, b) = friends(&hub);
    a.client.sync(0).unwrap();
    a.client.sync(0).unwrap();
    let _b = delivery_that_reads(&hub, &a.client, &a, &b);
    a.turns.since();
    assert_eq!(yos(&a.client.maintenance().unwrap()), 1);
    let (turns, outside) = a.turns.since();
    assert_eq!(acks(&turns.concat()), 0, "under a turn: {turns:?}");
    assert_eq!(acks(&outside), 1, "{outside:?}");
}

/// A process's turn, refused once with the given error after so many more.
struct Says {
    process: Arc<Process>,
    next: Mutex<Option<(usize, yo::YoError)>>,
}

impl yo::StateLock for Says {
    fn doing(&self, _: String) {}

    fn lock(&self) -> Result<(), yo::YoError> {
        let mut next = self.next.lock().unwrap();
        match next.take() {
            Some((0, error)) => return Err(error),
            Some((left, error)) => *next = Some((left - 1, error)),
            None => {}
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

/// A Yo under its number that cannot go now says why, as it is: by that the app waits, opens the state again or asks.
/// Whatever it was, the same number goes once after it.
#[test]
fn a_numbered_yo_says_why_it_did_not_go() {
    use yo::YoError;
    let hub = TestHub::start();
    let (a, b) = friends(&hub);
    let lock = Arc::new(Says { process: Process::new(&a.disk), next: Mutex::default() });
    let line = Arc::new(Line(a.http.clone(), Arc::default()));
    let app = YoClient::open_db(line, a.disk.db(), vec![7; 32], false, Some(lock.clone())).unwrap();
    app.set_trust_roots(vec![yo_tests::trust_root().to_vec()]).unwrap();
    app.set_zk_params(yo_tests::zk_params()).unwrap();
    app.sync(0).unwrap();
    let kept = yo::YoUndelivered::new(None, app.user_id(), Arc::new(Paper), 0);
    let to = || SendTarget::Contact { id: b.client.user_id() };
    let save = |kind: &str| YoError::Save { message: kind.into() };
    let mut wrong = Vec::new();
    let mut sent = 0;
    for left in 0..2 {
        for error in [busy(), YoError::Closed, save("Busy"), save("Full"), save("Io/5386")] {
            let (said, number) = (format!("{error:?}"), format!("{left} {error:?}"));
            *lock.next.lock().unwrap() = Some((left, error));
            let went = kept.send_numbered(to(), MessageKind::Yo, number.clone(), app.clone());
            *lock.next.lock().unwrap() = None;
            match went {
                Err(error) if format!("{error:?}") != said => wrong.push(format!("{number}: {error:?}")),
                Ok(_) if left == 0 => wrong.push(format!("{number}: gone")),
                _ => {}
            }
            _ = kept.send_numbered(to(), MessageKind::Yo, number, app.clone()).unwrap();
            app.deliver().unwrap();
            sent += 1;
        }
    }
    assert!(wrong.is_empty(), "{wrong:#?}");
    let got: usize = (0..3).map(|_| yos(&b.client.sync(0).unwrap())).sum();
    assert_eq!(got, sent, "each once");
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

/// A turn whose hold is lost before the `left`th write from now: for that one, or (`all`) for the rest of the turn.
struct Lost {
    process: Arc<Process>,
    left: std::sync::atomic::AtomicI64,
    all: std::sync::atomic::AtomicBool,
    lost: std::sync::atomic::AtomicBool,
}

impl yo::StateLock for Lost {
    fn doing(&self, _: String) {}
    fn lock(&self) -> Result<(), yo::YoError> {
        self.process.hold();
        Ok(())
    }

    fn held(&self) -> bool {
        use std::sync::atomic::Ordering::SeqCst;
        assert!(yo::StateLock::held(self.process.as_ref()));
        let now = self.left.fetch_sub(1, SeqCst) == 0;
        self.lost.fetch_or(now && self.all.load(SeqCst), SeqCst);
        !now && !self.lost.load(SeqCst)
    }

    fn unlock(&self, _: bool) {
        self.lost.store(false, std::sync::atomic::Ordering::SeqCst);
        self.process.release();
    }
}

/// The app's client on `who`'s state whose saves can fail.
fn losing(who: &Watched) -> (Arc<YoClient>, Arc<Asked>, Arc<Lost>) {
    let lock =
        Arc::new(Lost { process: Process::new(&who.disk), left: NEVER.into(), all: false.into(), lost: false.into() });
    let line = Arc::new(Asked {
        http: who.http.clone(),
        left: NEVER.into(),
        then: Mutex::new(Box::new(|| None)),
        caller: std::thread::current().id(),
        own: false.into(),
        missed: false.into(),
    });
    let turn: Arc<dyn yo::StateLock> = lock.clone();
    let client = YoClient::open_db(line.clone(), who.disk.db(), vec![7; 32], false, Some(turn)).unwrap();
    client.set_trust_roots(vec![yo_tests::trust_root().to_vec()]).unwrap();
    client.set_zk_params(yo_tests::zk_params()).unwrap();
    (client, line, lock)
}

/// A look failed after a delivery that brought a Yo. Then a save fails, whichever of the next call; the app takes note
/// of what it got, and lives on or starts anew: the Yo shows, once.
#[test]
fn a_save_that_fails_after_a_failed_look_hides_no_yo() {
    use std::sync::atomic::Ordering::SeqCst;
    in_time(|at| {
        let hub = TestHub::start();
        let (a, mut b) = friends(&hub);
        let (mut app, mut line, mut lock) = losing(&a);
        app.sync(0).unwrap();
        app.acknowledge_events();
        let mut wrong = Vec::new();
        for call in ["sync", "maintenance", "saved", "send"] {
            for all in [false, true] {
                for left in 0..8 {
                    for anew in [false, true] {
                        let case = format!("{call}, all {all}, from the {left}th, anew {anew}");
                        *at.lock().unwrap() = case.clone();
                        b = delivery_that_reads(&hub, &app, &a, &b);
                        *line.then.lock().unwrap() = Box::new(|| Some(500));
                        line.own.store(true, SeqCst);
                        line.left.store(0, SeqCst);
                        assert!(app.sync(0).is_err(), "{case}: the look failed");
                        line.left.store(NEVER, SeqCst);
                        lock.all.store(all, SeqCst);
                        lock.left.store(left, SeqCst);
                        let came = match call {
                            "sync" => app.sync(0),
                            "maintenance" => app.maintenance(),
                            "saved" => app.saved_events(),
                            _ => app.send(SendTarget::Contact { id: b.client.user_id() }, MessageKind::Yo),
                        };
                        lock.left.store(NEVER, SeqCst);
                        let mut shown = came.map_or(0, |events| yos(&events));
                        app.acknowledge_events();
                        if anew {
                            (app, line, lock) = losing(&a);
                        }
                        shown += yos(&app.saved_events().unwrap());
                        for _ in 0..3 {
                            shown += yos(&app.sync(0).unwrap());
                        }
                        if shown != 1 {
                            wrong.push(format!("{case}: {shown} of 1"));
                        }
                        app.acknowledge_events();
                        b.client.maintenance().unwrap();
                    }
                }
            }
        }
        assert!(wrong.is_empty(), "{} wrong: {wrong:#?}", wrong.len());
    });
}

/// One more process that may send, as the app sees it: always ours to take.
struct Ours;

impl yo::OneSend for Ours {
    fn take(&self) -> bool {
        true
    }

    fn put_back(&self) {}

    fn queued(&self) {}
}

struct Paper;

impl yo::UndeliveredFile for Paper {
    fn write(&self, _: Vec<u8>) -> bool {
        true
    }
}

/// The notification service left a Yo for the app, and the next call of the app takes it in on its way. Refused the
/// turn, or losing it before a write, at any later step of that call: the Yo shows, once.
#[test]
fn a_call_that_fails_late_hides_no_yo() {
    use std::sync::atomic::Ordering::SeqCst;
    in_time(|at| {
        let hub = TestHub::start();
        let (a, b) = friends(&hub);
        let (service, _) = service_of(&a);
        let (refusing, line, refused) = troubled(&a, false);
        let (losing, _, lost) = losing(&a);
        let kept = yo::YoUndelivered::new(None, a.client.user_id(), Arc::new(Paper), 0);
        let group = refusing.create_group("G".into(), Vec::new()).unwrap().id;
        let photo = yo::seal_media(vec![1; 50], 1, 1).unwrap();
        let mut wrong = Vec::new();
        for call in ["send once", "upload", "numbered", "leave"] {
            for (app, saves) in [(&refusing, false), (&losing, true)] {
                for left in 0..6 {
                    let case = format!("{call}, saves {saves}, the {left}th");
                    *at.lock().unwrap() = case.clone();
                    app.sync(0).unwrap();
                    yo_to(&b, &a);
                    assert_eq!(yos(&service.sync(0).unwrap()), 1);
                    // Nobody written to before: a chat is opened on the way.
                    let to = SendTarget::Contact { id: watched(&hub).client.user_id() };
                    match saves {
                        true => lost.left.store(left, SeqCst),
                        false => refused.from(left, NEVER),
                    }
                    let came = match call {
                        "send once" => {
                            app.send_once(to, MessageKind::Yo, Arc::new(Ours)).map(|came| came.unwrap_or_default())
                        }
                        "upload" => app.upload_media_to(to, photo.media.clone(), photo.ciphertext.clone()),
                        "numbered" => {
                            let number = case.clone();
                            kept.send_numbered(to, MessageKind::Yo, number, app.clone())
                                .map(|came| came.unwrap_or_default())
                        }
                        _ => app.leaving_group(group.clone()).map(|leaving| leaving.events),
                    };
                    lost.left.store(NEVER, SeqCst);
                    refused.from(NEVER, 0);
                    let mut shown = came.map_or(0, |events| yos(&events));
                    app.acknowledge_events();
                    for _ in 0..3 {
                        shown += yos(&app.sync(0).unwrap());
                    }
                    if shown != 1 {
                        wrong.push(format!("{case}: {shown} of 1"));
                    }
                    app.acknowledge_events();
                }
            }
        }
        drop(line);
        assert!(wrong.is_empty(), "{} wrong: {wrong:#?}", wrong.len());
    });
}

/// A line each request takes `ms` on, as a slow phone network.
struct Slow(Arc<Http>, u64);

impl HttpTransport for Slow {
    fn opened(&self, _: String, _: String, _: u16) {}

    fn request(&self, method: String, path: String, headers: Vec<yo::Header>, body: Vec<u8>) -> HttpResult {
        std::thread::sleep(std::time::Duration::from_millis(self.1));
        plain(&self.0, &method, &path, headers, &body)
    }
}

fn plain(http: &Http, method: &str, path: &str, headers: Vec<yo::Header>, body: &[u8]) -> HttpResult {
    let headers: Vec<(String, String)> = headers.into_iter().map(|h| (h.name, h.value)).collect();
    match yo_core::Transport::request_headers(http, method, path, &headers, body) {
        Ok((r, said)) => {
            let headers = said.into_iter().map(|(name, value)| yo::Header { name, value }).collect();
            HttpResult { status: r.status, body: r.body, error: None, headers }
        }
        Err(e) => HttpResult { status: 0, body: Vec::new(), error: Some(e), headers: Vec::new() },
    }
}

/// A line that fails now and then (the request lost, or its answer), and ends with the process.
struct Chance {
    http: Arc<Http>,
    disk: Arc<Disk>,
    owner: Owner,
    seed: Mutex<u64>,
    /// Requests until the process dies.
    left: std::sync::atomic::AtomicI64,
    calm: Calm,
}

type Owner = Arc<Mutex<Option<ThreadId>>>;

/// A process's turn, and which thread has it. Refused now and then, once or for a while, as iOS does with the
/// background time over or the other process at it too long; the process lives on. Before any write it may turn out
/// lost, for that write or for the rest of it: nothing is saved then.
struct Owned {
    process: Arc<Process>,
    owner: Owner,
    seed: Mutex<u64>,
    /// How often it is refused still.
    refused: std::sync::atomic::AtomicI64,
    lost: std::sync::atomic::AtomicBool,
    calm: Calm,
}

/// While set, nothing fails.
type Calm = Arc<std::sync::atomic::AtomicBool>;

impl yo::StateLock for Owned {
    fn doing(&self, _: String) {}
    fn lock(&self) -> Result<(), yo::YoError> {
        use std::sync::atomic::Ordering::SeqCst;
        if !self.calm.load(SeqCst) {
            if self.refused.fetch_sub(1, SeqCst) > 0 {
                return Err(busy());
            }
            let chance = next(&self.seed) % 100;
            self.refused.store(if chance < 8 { chance as i64 } else { 0 }, SeqCst);
            if chance < 8 {
                return Err(busy());
            }
        }
        self.process.hold();
        *self.owner.lock().unwrap() = Some(std::thread::current().id());
        Ok(())
    }

    fn held(&self) -> bool {
        use std::sync::atomic::Ordering::SeqCst;
        assert!(yo::StateLock::held(self.process.as_ref()));
        if self.calm.load(SeqCst) {
            return true;
        }
        let chance = next(&self.seed) % 100;
        self.lost.fetch_or(chance < 2, SeqCst);
        chance >= 4 && !self.lost.load(SeqCst)
    }

    fn unlock(&self, _: bool) {
        self.lost.store(false, std::sync::atomic::Ordering::SeqCst);
        *self.owner.lock().unwrap() = None;
        self.process.release();
    }
}

impl Chance {
    /// Both processes die now: nothing they write or ask from here on is known after it. The files are whole then:
    /// taken in a turn.
    fn dies(&self) {
        if *self.owner.lock().unwrap() == Some(std::thread::current().id()) {
            return self.disk.freeze();
        }
        // A delivery in the turn asks from threads of its own, and the turn's holder waits for them: it writes nothing
        // meanwhile.
        let turn = Process::new(&self.disk);
        let held = turn.hold_within(std::time::Duration::from_secs(2));
        self.disk.freeze();
        if held {
            turn.release();
        }
    }
}

fn next(seed: &Mutex<u64>) -> u64 {
    let mut s = seed.lock().unwrap();
    *s ^= *s << 13;
    *s ^= *s >> 7;
    *s ^= *s << 17;
    *s
}

impl HttpTransport for Chance {
    fn opened(&self, _: String, _: String, _: u16) {}

    fn request(&self, method: String, path: String, headers: Vec<yo::Header>, body: Vec<u8>) -> HttpResult {
        let none = |why: &str| HttpResult { status: 0, body: Vec::new(), error: Some(why.into()), headers: Vec::new() };
        if self.disk.is_frozen() {
            return none("dead");
        }
        if self.calm.load(std::sync::atomic::Ordering::SeqCst) {
            return plain(&self.http, &method, &path, headers, &body);
        }
        let left = self.left.fetch_sub(1, std::sync::atomic::Ordering::SeqCst);
        let chance = next(&self.seed) % 100;
        if left <= 0 {
            // Before or after the hub had it.
            if left == 0 && chance.is_multiple_of(2) {
                plain(&self.http, &method, &path, headers, &body);
            }
            self.dies();
            return none("the process died");
        }
        std::thread::sleep(std::time::Duration::from_millis(chance % 7));
        match chance {
            0..4 => none("lost"),
            4..8 => {
                plain(&self.http, &method, &path, headers, &body);
                none("its answer lost")
            }
            _ => plain(&self.http, &method, &path, headers, &body),
        }
    }
}

/// Chance decides: strangers, friends and groups write; the app and its notification service read on one database,
/// their line fails, the turn is refused at any step and lost before any write, and both
/// processes die in the middle of anything, again and again; an app that does not die goes on, sending too. Every Yo is shown once and only once.
#[test]
fn whatever_ends_when_every_yo_comes_once() {
    let runs = std::env::var("YO_TURN_RUNS").ok().and_then(|n| n.parse().ok()).unwrap_or(3u64);
    for run in 0..runs {
        let seed = std::env::var("YO_TURN_SEED").ok().and_then(|n| n.parse().ok()).unwrap_or_else(random_u64) + run;
        let seed = seed.wrapping_mul(2) | 1;
        println!("seed {seed}");
        chance(seed);
    }
}

fn chance(seed: u64) {
    use std::collections::BTreeMap;
    use std::sync::atomic::Ordering::SeqCst;
    let hub = TestHub::start();
    let disk = Disk::new();
    let dice = Mutex::new(seed);
    let owner = Owner::default();
    let open = |guest: bool, left: i64| {
        let calm = Calm::new(true.into());
        let line = Arc::new(Chance {
            http: Http::unrecorded(hub.url()),
            disk: disk.clone(),
            owner: owner.clone(),
            seed: Mutex::new(next(&dice) | 1),
            left: left.into(),
            calm: calm.clone(),
        });
        let turn = Arc::new(Owned {
            process: Process::new(&disk),
            owner: owner.clone(),
            seed: Mutex::new(next(&dice) | 1),
            refused: 0.into(),
            lost: false.into(),
            calm: calm.clone(),
        });
        let client = YoClient::open_db(line, disk.db(), vec![7; 32], guest, Some(turn)).unwrap();
        client.set_trust_roots(vec![yo_tests::trust_root().to_vec()]).unwrap();
        client.set_zk_params(yo_tests::zk_params()).unwrap();
        calm.store(false, SeqCst);
        (client, calm)
    };
    let me = {
        let line = Arc::new(Slow(Http::new(hub.url()), 0));
        let (name, key, lock) = (username(random_u64() % 1_000_000_000), vec![7; 32], Process::new(&disk));
        let token = String::new();
        let a = YoClient::register_username_db(
            line,
            disk.db(),
            key,
            Some(lock),
            name,
            None,
            None,
            None,
            None,
            0,
            token,
            None,
        );
        a.unwrap().user_id()
    };
    let (mut sent, mut deaths) = (0, 0);
    let mut groups = 0;
    let mut writers: Vec<(Watched, Option<String>)> = Vec::new();
    // By sender, group and time: how often shown.
    let mut shown: BTreeMap<(String, String, u64), usize> = BTreeMap::new();
    // Shown by an app that died as it said so: they come once more, and it knows them by their time.
    let mut unsure = std::collections::BTreeSet::new();
    let mut show = |events: Vec<YoEvent>, died: bool| {
        for event in events {
            let yo = match event {
                YoEvent::Message { user, sent_at_ms, .. } => (user, String::new(), sent_at_ms),
                YoEvent::GroupMessage { group, user, sent_at_ms, .. } => (user, group, sent_at_ms),
                _ => continue,
            };
            if !unsure.remove(&yo) {
                *shown.entry(yo.clone()).or_default() += 1;
            }
            if died {
                unsure.insert(yo);
            }
        }
    };
    let mut living = None;
    for _ in 0..14 {
        for _ in 0..next(&dice) % 5 {
            if writers.len() < 7 && (writers.is_empty() || next(&dice).is_multiple_of(2)) {
                writers.push((watched(&hub), None));
            }
            let at = next(&dice) as usize % writers.len();
            let (writer, group) = &mut writers[at];
            writer.client.maintenance().unwrap();
            if group.is_none() && groups < 4 && next(&dice).is_multiple_of(3) {
                *group = Some(writer.client.create_group("G".into(), vec![me.clone()]).unwrap().id);
                groups += 1;
            }
            let target = match group {
                Some(id) if next(&dice).is_multiple_of(2) => SendTarget::Group { id: id.clone() },
                _ => SendTarget::Contact { id: me.clone() },
            };
            // A stranger may send only so many before an answer.
            if writer.client.send(target, MessageKind::Yo).is_ok() {
                sent += 1;
            }
        }
        let dies = match next(&dice) % 3 {
            0 => i64::MAX / 2,
            _ => 1 + (next(&dice) % 60) as i64,
        };
        let service_dies = 1 + (next(&dice) % 30) as i64;
        let (app, calm) = living.take().unwrap_or_else(|| open(false, dies));
        let (service, _) = open(true, service_dies);
        let front = next(&dice).is_multiple_of(2);
        let to: Vec<String> = writers.iter().map(|(writer, _)| writer.client.user_id()).collect();
        let sends: Vec<Option<String>> =
            (0..5).map(|_| to.get(next(&dice) as usize % (to.len() + 2)).cloned()).collect();
        let events = std::thread::scope(|s| {
            s.spawn(|| {
                service.read_inbox_for(20_000);
                _ = service.sync(0);
            });
            let app = s.spawn(|| {
                let mut events = Vec::new();
                // Shown, the core not told so yet: dying now, the app gets them once more. Living on, it does not.
                let mut untold = Vec::new();
                let tell = |untold: &mut Vec<_>, events: &mut Vec<_>| {
                    calm.store(true, SeqCst);
                    app.acknowledge_events();
                    calm.store(false, SeqCst);
                    let died = disk.is_frozen();
                    events.extend(untold.drain(..).map(|got| (got, died)));
                };
                for (round, to) in sends.into_iter().enumerate() {
                    let sent = to.map(|id| app.send(SendTarget::Contact { id }, MessageKind::Yo));
                    if let (Some(Ok(got)), false) = (sent, disk.is_frozen()) {
                        untold.push(got);
                    }
                    let got = if front && round == 0 { app.maintenance() } else { app.sync(0) };
                    // Shown only while it lives.
                    let Ok(got) = got else { continue };
                    if !disk.is_frozen() {
                        untold.push(got);
                        tell(&mut untold, &mut events);
                    }
                }
                match disk.is_frozen() {
                    true => events.extend(untold.into_iter().map(|got| (got, true))),
                    false => tell(&mut untold, &mut events),
                }
                events
            });
            app.join().unwrap()
        });
        events.into_iter().for_each(|(events, died)| show(events, died));
        drop(service);
        match disk.is_frozen() {
            true => {
                deaths += 1;
                // Before the files are put back: closing, its connection writes what its log has into the database.
                drop(app);
            }
            false => living = Some((app, calm)),
        }
        disk.thaw();
    }
    // Quiet: all that is still on its way comes, to the app that lives still, if one does.
    let (app, calm) = living.unwrap_or_else(|| open(false, i64::MAX / 2));
    calm.store(true, SeqCst);
    for _ in 0..8 {
        writers.iter().for_each(|(writer, _)| _ = writer.client.maintenance().unwrap());
        show(app.maintenance().unwrap(), false);
        app.acknowledge_events();
    }
    let twice: Vec<_> = shown.iter().filter(|(_, times)| **times > 1).collect();
    assert!(twice.is_empty(), "seed {seed}: twice: {twice:?}");
    assert_eq!(shown.len(), sent, "seed {seed}: each of them");
    println!("seed {seed}: {sent} Yos, {deaths} deaths");
}

/// An inbox at the hub in two halves whose second one hangs until `go`: a bad network in the middle of a step.
struct Stuck {
    line: Line,
    armed: std::sync::atomic::AtomicBool,
    hangs: Mutex<Option<std::sync::mpsc::Sender<()>>>,
    go: Mutex<std::sync::mpsc::Receiver<()>>,
}

impl HttpTransport for Stuck {
    fn opened(&self, _: String, _: String, _: u16) {}

    fn request(&self, method: String, path: String, headers: Vec<yo::Header>, body: Vec<u8>) -> HttpResult {
        use std::sync::atomic::Ordering::SeqCst;
        let inbox = method == "GET" && path.trim_start_matches('/').starts_with("v1/inbox?");
        if inbox && self.armed.swap(false, SeqCst) {
            let mut half = self.line.request(method, path, headers, body);
            assert_eq!(half.status, 200);
            half.status = 206;
            return half;
        }
        if let Some(hangs) = self.hangs.lock().unwrap().take_if(|_| inbox) {
            hangs.send(()).unwrap();
            self.go.lock().unwrap().recv().unwrap();
        }
        self.line.request(method, path, headers, body)
    }
}

/// A push's pass asks whose device it is on the main thread while another pass waits for the hub: answered at once, or
/// iOS ends the app (0x8BADF00D). The same answers as before, during and after the step, and once closed.
#[test]
fn whose_device_it_is_never_waits_for_the_network() {
    in_time(|_| {
        let hub = TestHub::start();
        let (a, b) = friends(&hub);
        yo_to(&b, &a);
        let (hangs, hung) = std::sync::mpsc::channel();
        let (go, wait) = std::sync::mpsc::channel();
        let line = Arc::new(Stuck {
            line: Line(a.http.clone(), a.turns.clone()),
            armed: true.into(),
            hangs: Mutex::new(Some(hangs)),
            go: Mutex::new(wait),
        });
        let lock: Arc<dyn yo::StateLock> = Arc::new(Turn(Process::new(&a.disk), a.turns.clone()));
        let app = YoClient::open_db(line, a.disk.db(), vec![7; 32], false, Some(lock)).unwrap();
        app.set_trust_roots(vec![yo_tests::trust_root().to_vec()]).unwrap();
        let whose = |c: &YoClient| (c.user_id(), c.device_key(), c.removed_as_inactive(), c.username());
        // The Yo that made them friends, never acknowledged: handed out again, once.
        assert_eq!(yos(&app.saved_events().unwrap()), 1);
        let before = whose(&a.client);
        assert_eq!((before.0.len(), before.1.len(), before.2, before.3.is_some()), (32, 64, false, true));

        let step = app.clone();
        let step = std::thread::spawn(move || step.sync(0));
        hung.recv_timeout(std::time::Duration::from_secs(20)).unwrap();
        let (said, answer) = std::sync::mpsc::channel();
        let asked = app.clone();
        std::thread::spawn(move || said.send(whose(&asked)));
        let answer = answer.recv_timeout(std::time::Duration::from_secs(1));
        assert!(!step.is_finished(), "the step still waits for the hub");
        go.send(()).unwrap();
        assert_eq!(answer.expect("it waited for the step's request"), before);
        assert_eq!(yos(&step.join().unwrap().unwrap()), 1);
        assert_eq!(whose(&app), before);
        app.close();
        assert_eq!(whose(&app), before, "closed, it says so still");

        // A new phone in this one's place, with its own key; this one's stays what it was.
        let new = account(&hub, &Disk::new(), a.client.username().unwrap(), Some(a.client.account_secret()));
        assert_eq!(new.client.user_id(), before.0);
        assert_ne!(new.client.device_key(), before.1);
        assert_eq!(whose(&a.client), before);
    });
}
