//! What goes to the hub while a step holds the turn (`StateLock`): on a slow network the other process on the state (the
//! notification service) and every other step wait as long.

use std::sync::{Arc, Mutex};
use std::thread::ThreadId;
use yo::{HttpResult, HttpTransport, MessageKind, SendTarget, YoClient, YoEvent};
use yo_tests::{name_number, random_u64, username, AppClient, Disk, Fault, Http, Process, TestHub};

/// The way of each Yo in a run of chance, in the order it was: a seed does not make the same run twice.
#[derive(Default)]
struct Trace {
    lines: Mutex<Vec<String>>,
    /// The database's files as an inbox was acknowledged, by the trace's line: what was saved by then.
    saved: Mutex<Vec<(usize, yo_tests::Files)>>,
    /// Whose inbox: the path a delivery to them has.
    to: Mutex<String>,
}

impl Trace {
    fn note(&self, line: String) -> usize {
        let mut lines = self.lines.lock().unwrap();
        let at = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_millis();
        lines.push(format!("{at} {line}"));
        lines.len()
    }

    /// One request with its answer, if it is about the inbox watched. `lost`: whoever asked does not get the answer.
    fn request(&self, who: &str, method: &str, path: &str, body: &[u8], answer: &HttpResult, lost: bool) {
        use oyip::net::api;
        let hash = |envelope: &[u8]| oyip::b64(&oyip::sha256(envelope)[..6]);
        let lost = if lost { " LOST" } else { "" };
        let status = answer.status;
        if method == "POST" && *path == *self.to.lock().unwrap() {
            let copies = oyip::decode::<api::Copies>(body).map_or(Vec::new(), |c| c.copies);
            let copies: Vec<String> =
                copies.iter().map(|c| format!("{}:{}", c.device, hash(c.envelope.as_slice()))).collect();
            self.note(format!("{who} POSTED {status}{lost} {copies:?}"));
        } else if method == "GET" && path.starts_with("/v1/inbox?") {
            let items = oyip::decode::<api::Inbox>(&answer.body).map_or(Vec::new(), |inbox| inbox.items);
            let items: Vec<String> =
                items.iter().map(|i| format!("{}:{}", i.id, hash(i.envelope.as_slice()))).collect();
            self.note(format!("{who} FETCHED {status}{lost} {path} {items:?}"));
        } else if method == "POST" && path == api::INBOX_ACK {
            let ids = oyip::decode::<api::Ack>(body).map_or(Vec::new(), |ack| ack.ids);
            self.note(format!("{who} ACKED {status}{lost} {ids:?}"));
        }
    }

    /// All of it into a folder of its own, with what each acknowledged state holds.
    fn keep(&self, seed: u64, more: &str) {
        let dir = std::env::var("YO_TRACE_DIR").map_or_else(|_| std::env::temp_dir(), Into::into);
        let dir: std::path::PathBuf = dir.join(format!("chance-{seed}-{}", random_u64()));
        std::fs::create_dir_all(&dir).unwrap();
        let mut held = String::new();
        for (line, files) in self.saved.lock().unwrap().drain(..) {
            let disk = Disk::new();
            // Into a folder of its own, not over the run's.
            disk.put_back(
                files.into_iter().map(|(path, bytes)| (disk.dir().join(path.file_name().unwrap()), bytes)).collect(),
            );
            let client = YoClient::open_db(
                Arc::new(Slow(Http::unrecorded(String::new()), 0)),
                disk.db(),
                vec![7; 32],
                true,
                None,
            );
            held += &format!("at line {line}: {}\n", client.map_or_else(|e| format!("{e:?}"), |c| what_is_held(&c)));
        }
        std::fs::write(dir.join("trace.txt"), self.lines.lock().unwrap().join("\n")).unwrap();
        std::fs::write(dir.join("held.txt"), held).unwrap();
        std::fs::write(dir.join("end.txt"), more).unwrap();
        println!("KEPT {}", dir.display());
    }
}

/// The Yos a state holds for the app, handed out or not yet, and the count of what it saw.
fn what_is_held(client: &YoClient) -> String {
    client.core_for_tests(|c| {
        let state = c.saved().state;
        let yos = |events: &[yo_core::Event]| -> Vec<String> {
            events
                .iter()
                .filter_map(|event| match event {
                    yo_core::Event::Message { user, sent_at_ms, .. } => Some(format!("{user}@{sent_at_ms}")),
                    yo_core::Event::GroupMessage { user, sent_at_ms, .. } => Some(format!("{user}@{sent_at_ms}g")),
                    _ => None,
                })
                .collect()
        };
        let (events, handed) = (yos(&state.events), yos(&state.handed));
        format!("seen {} deferred {} events {events:?} handed {handed:?}", state.seen.len(), state.deferred.len())
    })
}

/// What two clients have of each other, for a run that fails.
fn between(one: &YoClient, app: &YoClient) -> String {
    let user = one.user_id();
    let theirs = one.core_for_tests(|c| {
        let state = c.saved().state;
        let of = state
            .contacts
            .get(&app.user_id())
            .map(|c| (c.profile_key.is_some(), c.key_held_gen, c.key_gen, c.key_refused_at, c.accepted, c.written_to));
        let out: Vec<_> = state
            .outbox
            .iter()
            .map(|o| (o.user == app.user_id(), o.audience.len(), o.as_request, o.device.is_some(), o.refused))
            .collect();
        format!("{of:?} waiting {} out {out:?} groups {}", c.waiting(), state.groups.len())
    });
    let ours = app.core_for_tests(|c| {
        let state = c.saved().state;
        let of = state.contacts.get(&user).map(|c| {
            let given = (c.key_due, c.key_given, c.key_given_gen, c.key_tries, c.key_unheard.len());
            (given, c.accepted, c.blocked, c.chat, c.devices.len(), c.outdated_at, c.written_to, c.gone)
        });
        let own = (state.profile_key_gen, state.access_key_told, state.block_access_due, state.key_walk.clone());
        let out = state.outbox.iter().filter(|o| o.user == user).count();
        let key = state.contacts.get(&user).map(|c| (c.profile_key.is_some(), c.key_refused_at, c.keys_aside.len()));
        let listed = state.lists.friend(&user).map(|f| (f.removed.value, f.blocked.value));
        let stored = state.lists.key(&user).map(|k| k.value.is_some());
        let whose = (state.profile_key_taken, state.key_walk_gen, state.storage.profile_key_delivered.value.0);
        format!(
            "own {own:?} {whose:?} of them {of:?} their key {key:?} listed {listed:?} stored {stored:?} for them {out} of {}",
            state.outbox.len()
        )
    });
    format!("they hold {theirs}; app {ours}")
}

/// What a client's steps left in memory as under way, though none is.
fn under_way(client: &YoClient) -> Vec<String> {
    client.core_for_tests(|c| c.under_way())
}

/// Pauses and work it still has after its time to do it all.
fn still_waits(client: &YoClient) -> Vec<String> {
    client.core_for_tests(|c| c.still_waits(120_000))
}

/// The turns taken so far, each with the requests made in it ("POST v1/inbox/ack").
#[derive(Default)]
pub struct Turns {
    owner: Mutex<Option<ThreadId>>,
    taken: Mutex<Vec<Vec<String>>>,
    outside: Mutex<Vec<String>>,
    /// In a run of chance: who this is there.
    trace: Mutex<Option<(String, Arc<Trace>)>>,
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
    fn front(&self) -> bool {
        true
    }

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
        let answer = plain(&self.0, &method, &path, headers, &body);
        if let Some((who, trace)) = &*self.1.trace.lock().unwrap() {
            trace.request(who, &method, &path, &body, &answer, false);
        }
        answer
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
    account(hub, disk, username(name_number()), None)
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

/// The other process on the state never waits for a look at the bots: only one not kept yet takes a turn. (A phone in the
/// background held a turn with nothing to do in it for 10 s.) The storage's own look at what is due takes one either way.
#[test]
fn bots_kept_already_take_no_turn() {
    let hub = TestHub::start();
    let (a, b) = friends(&hub);
    let turns = || {
        a.client.write_storage().unwrap();
        a.turns.since().0.len()
    };
    turns();
    let none = turns();
    a.client.core_for_tests(|c| c.note_bot(&b.client.user_id(), true)).unwrap();
    let new = turns();
    assert!(new > none, "a new bot is written: {new} turns, {none} without one");
    assert_eq!((none, turns()), (1, 1), "nothing to keep: the storage's turn only, before and after");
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
    fn front(&self) -> bool {
        true
    }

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
    fn front(&self) -> bool {
        true
    }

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
    fn front(&self) -> bool {
        true
    }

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

/// A save fails, once or for the rest of the turn, whichever of a call with more than one: another device changed the
/// storage, so did this one, and a Yo came. The step goes on without the storage; the call may fail, the Yo shows once.
#[test]
fn a_save_that_fails_within_a_step_hides_no_yo() {
    use std::sync::atomic::Ordering::SeqCst;
    let hub = linking();
    let (a, friend) = friends(&hub);
    let line = || Arc::new(Slow(a.http.clone(), 0));
    let request = yo::link_start(line()).unwrap();
    a.client.link_approve(yo::link_offer(request.text.clone()).unwrap()).unwrap();
    let linked = yo::link_wait(line(), request, 5).unwrap().expect("the bundle");
    let theirs = Disk::new();
    let (name, secret) = (linked.username, Some(linked.account_secret));
    let key = linked.legacy_storage_key;
    let other = YoClient::register_username_db(
        line(),
        theirs.db(),
        vec![7; 32],
        None,
        name,
        secret,
        key,
        None,
        None,
        0,
        String::new(),
        None,
    )
    .unwrap();
    other.set_trust_roots(vec![yo_tests::trust_root().to_vec()]).unwrap();
    other.set_zk_params(yo_tests::zk_params()).unwrap();
    for _ in 0..3 {
        a.client.maintenance().unwrap();
        other.maintenance().unwrap();
        friend.client.maintenance().unwrap();
    }
    a.client.acknowledge_events();
    let (app, _, lock) = losing(&a);
    let (mut wrong, mut failed, mut hand) = (Vec::new(), 0, false);
    for call in ["sync", "maintenance"] {
        for all in [false, true] {
            for left in 0..16 {
                let case = format!("{call}, all {all}, the {left}th save");
                hand = !hand;
                other.set_left_handed(hand);
                other.maintenance().unwrap();
                // Its word that the storage changed is in, the storage not asked for yet.
                app.sync(0).unwrap();
                app.acknowledge_events();
                app.set_left_handed(!hand);
                yo_to(&friend, &a);
                lock.all.store(all, SeqCst);
                lock.left.store(left, SeqCst);
                let came = if call == "sync" { app.sync(0) } else { app.maintenance() };
                lock.left.store(NEVER, SeqCst);
                failed += usize::from(came.is_err());
                let told = came.as_ref().map(Vec::len).map_err(|error| format!("{error:?}"));
                let mut shown = came.map_or(0, |events| yos(&events));
                for _ in 0..4 {
                    shown += yos(&app.sync(0).unwrap());
                    // The app takes note of all it got so far.
                    app.acknowledge_events();
                }
                if shown != 1 {
                    wrong.push(format!("{case}: {shown} of 1, {told:?}"));
                }
            }
        }
    }
    println!("{failed} calls failed, {} wrong", wrong.len());
    assert!(failed > 0, "a save failed");
    assert!(wrong.is_empty(), "{wrong:#?}");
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

/// What goes wrong at one place of a call.
#[derive(Clone, Copy, Debug, PartialEq)]
enum Wrong {
    /// That once: the turn refused, the save not made, the request not sent.
    Once,
    /// From there on: the turn refused, lost for the rest of it, no network.
    On,
    /// The hub had the request, its answer is lost.
    Unanswered,
    /// The process ends there: before the save, before the request.
    Dies,
    /// The process ends there: the hub had the request.
    DiesAfter,
}

/// The places of a call where something can fail, counted: each turn taken, each look whether it is held still (three in
/// a save, the last right before the commit), each request.
struct Places {
    disk: Arc<Disk>,
    owner: Owner,
    /// Places until something goes wrong.
    left: std::sync::atomic::AtomicI64,
    how: Mutex<Wrong>,
    /// Went wrong at: what it was.
    at: Mutex<Option<String>>,
    /// The turn taken now is lost.
    lost: std::sync::atomic::AtomicBool,
    /// Requests of threads without the turn while it was held.
    strays: Mutex<Vec<String>>,
}

impl Places {
    fn new(disk: &Arc<Disk>) -> Arc<Places> {
        Arc::new(Places {
            disk: disk.clone(),
            owner: Default::default(),
            left: NEVER.into(),
            how: Mutex::new(Wrong::Once),
            at: Mutex::default(),
            lost: false.into(),
            strays: Mutex::default(),
        })
    }

    fn wrong_at(&self, left: i64, how: Wrong) {
        *self.how.lock().unwrap() = how;
        *self.at.lock().unwrap() = None;
        self.left.store(left, std::sync::atomic::Ordering::SeqCst);
    }

    /// All goes well again; where it did not.
    fn over(&self) -> Option<String> {
        let strays = std::mem::take(&mut *self.strays.lock().unwrap());
        assert!(strays.is_empty(), "asked by another thread than the turn's: {strays:?}");
        self.left.store(NEVER, std::sync::atomic::Ordering::SeqCst);
        self.at.lock().unwrap().take()
    }

    /// What goes wrong here, if something does.
    fn here(&self, what: impl FnOnce() -> String) -> Option<Wrong> {
        let how = *self.how.lock().unwrap();
        match self.left.fetch_sub(1, std::sync::atomic::Ordering::SeqCst) {
            0 => *self.at.lock().unwrap() = Some(what()),
            left if left < 0 && how == Wrong::On => {}
            _ => return None,
        }
        Some(how)
    }

    /// The files are whole then: taken in a turn.
    fn dies(&self) {
        if *self.owner.lock().unwrap() == Some(std::thread::current().id()) {
            return self.disk.freeze();
        }
        let turn = Process::new(&self.disk);
        let held = turn.hold_within(std::time::Duration::from_millis(500));
        self.disk.freeze();
        if held {
            turn.release();
        }
    }
}

struct EveryTurn(Arc<Process>, Arc<Places>);

impl yo::StateLock for EveryTurn {
    fn front(&self) -> bool {
        true
    }

    fn doing(&self, _: String) {}

    fn lock(&self) -> Result<(), yo::YoError> {
        let wrong = if self.1.disk.is_frozen() { None } else { self.1.here(|| "turn".into()) };
        match wrong {
            Some(Wrong::Dies | Wrong::DiesAfter) => self.1.dies(),
            Some(_) => return Err(busy()),
            None => {}
        }
        self.0.hold();
        *self.1.owner.lock().unwrap() = Some(std::thread::current().id());
        Ok(())
    }

    fn held(&self) -> bool {
        use std::sync::atomic::Ordering::SeqCst;
        assert!(yo::StateLock::held(self.0.as_ref()));
        if self.1.disk.is_frozen() {
            return true;
        }
        match self.1.here(|| "save".into()) {
            Some(Wrong::Dies | Wrong::DiesAfter) => self.1.dies(),
            Some(Wrong::On) => self.1.lost.store(true, SeqCst),
            Some(_) => return false,
            None => {}
        }
        !self.1.lost.load(SeqCst)
    }

    fn unlock(&self, _: bool) {
        self.1.lost.store(false, std::sync::atomic::Ordering::SeqCst);
        *self.1.owner.lock().unwrap() = None;
        self.0.release();
    }
}

struct EveryLine(Arc<Http>, Arc<Places>);

impl HttpTransport for EveryLine {
    fn opened(&self, _: String, _: String, _: u16) {}

    fn request(&self, method: String, path: String, headers: Vec<yo::Header>, body: Vec<u8>) -> HttpResult {
        let none = |why: &str| HttpResult { status: 0, body: Vec::new(), error: Some(why.into()), headers: Vec::new() };
        if self.1.disk.is_frozen() {
            return none("dead");
        }
        // The turn's time, and its end by iOS, hold for its own thread's requests only. The inbox is asked beside the
        // deliveries, on no turn's behalf.
        let owner = *self.1.owner.lock().unwrap();
        if owner.is_some_and(|owner| owner != std::thread::current().id()) && !path.starts_with("/v1/inbox?") {
            self.1.strays.lock().unwrap().push(format!("{method} {path}"));
        }
        let route = || format!("{method} {}", path.chars().take(24).collect::<String>());
        match self.1.here(route) {
            Some(Wrong::Once | Wrong::On) => none("lost"),
            Some(Wrong::Dies) => {
                self.1.dies();
                none("dead")
            }
            Some(how) => {
                plain(&self.0, &method, &path, headers, &body);
                if how == Wrong::DiesAfter {
                    self.1.dies();
                }
                none("its answer lost")
            }
            None => plain(&self.0, &method, &path, headers, &body),
        }
    }
}

/// A client on `who`'s state that can fail at every place; without a turn, as Android's.
fn everywhere(disk: &Arc<Disk>, http: &Arc<Http>, guest: bool, turn: bool) -> (Arc<YoClient>, Arc<Places>) {
    let places = Places::new(disk);
    let lock: Arc<dyn yo::StateLock> = Arc::new(EveryTurn(Process::new(disk), places.clone()));
    let line = Arc::new(EveryLine(http.clone(), places.clone()));
    let client = YoClient::open_db(line, disk.db(), vec![7; 32], guest, turn.then_some(lock)).unwrap();
    client.set_trust_roots(vec![yo_tests::trust_root().to_vec()]).unwrap();
    client.set_zk_params(yo_tests::zk_params()).unwrap();
    (client, places)
}

/// A hub that links devices, with no limit in the way.
fn linking() -> TestHub {
    let mut config = oy_hub::config::Config::for_tests();
    config.yo_mut().add_devices = true;
    TestHub::start_with(config, "127.0.0.1:0")
}

/// The same with the vault enforced.
fn vaulted() -> TestHub {
    vaulting(true)
}

/// The same with the vault, the old path off or not yet.
fn vaulting(enforced: bool) -> TestHub {
    let mut config = oy_hub::config::Config::for_tests();
    config.yo_mut().add_devices = true;
    config.yo_mut().vault = true;
    config.yo_mut().vault_enforce = enforced;
    yo::set_vault_scope("127.0.0.1".into(), "yo".into()).unwrap();
    TestHub::start_with(config, "127.0.0.1:0")
}

/// Another device of `a`'s account, let into its vault.
fn vault_sibling(a: &Watched) -> (Arc<YoClient>, Arc<Disk>) {
    let line = || Arc::new(Slow(a.http.clone(), 0));
    let request = yo::link_start(line()).unwrap();
    a.client.link_approve(yo::link_offer(request.text.clone()).unwrap()).unwrap();
    let linked = yo::link_wait(line(), request, 5).unwrap().expect("the bundle");
    let theirs = Disk::new();
    let other = YoClient::register_linked_db(line(), theirs.db(), vec![7; 32], None, linked, 0, String::new()).unwrap();
    other.set_trust_roots(vec![yo_tests::trust_root().to_vec()]).unwrap();
    other.set_zk_params(yo_tests::zk_params()).unwrap();
    (other, theirs)
}

/// The account's other device: of this build, or a real command line of an older one.
enum Other {
    New((Arc<YoClient>, Arc<Disk>)),
    Old(OldCli),
}

impl Other {
    fn settles(&self) {
        match self {
            Other::New((other, _)) => _ = other.maintenance().unwrap(),
            Other::Old(cli) => _ = cli.run(&["sync", "--wait", "0"]),
        }
    }

    /// It writes into the storage both share.
    fn changes(&self, hand: bool, new: String) {
        match self {
            Other::New((other, _)) => {
                other.set_left_handed(hand);
                other.accept(new).ok();
                other.maintenance().unwrap();
            }
            Other::Old(cli) => {
                cli.run(&["friends", "add", &new]);
                self.settles();
            }
        }
    }
}

struct OldCli {
    dir: Arc<Disk>,
    flags: Vec<String>,
}

impl OldCli {
    fn command(&self, args: &[&str]) -> std::process::Command {
        let mut command = std::process::Command::new(std::env::var_os("YO_OLD_CLI").unwrap());
        command.args(&self.flags).args(args).env("HOME", self.dir.dir()).stdin(std::process::Stdio::null());
        command
    }

    /// What it said; it must have worked.
    fn run(&self, args: &[&str]) -> String {
        let out = self.command(args).output().unwrap();
        let said = String::from_utf8_lossy(&out.stdout).into_owned();
        assert!(out.status.success(), "the old one: {args:?}: {said} {}", String::from_utf8_lossy(&out.stderr));
        println!("OLD {} {}", args[0], said.trim().replace('\n', " "));
        said
    }

    fn linked(hub: &TestHub, a: &Watched) -> OldCli {
        let dir = Disk::new();
        let state = dir.dir().join("old").to_string_lossy().into_owned();
        let keys = [
            oyip::b64(&yo_tests::trust_root()),
            oyip::b64(&yo_tests::zk_params()),
            oyip::b64(&yo_tests::ohttp_config()),
        ];
        let [root, zk, ohttp] = keys;
        let flags =
            ["--state", &state, "--hub", &hub.url(), "--trust-root", &root, "--zk-params", &zk, "--ohttp-key", &ohttp];
        let flags = flags.into_iter().map(str::to_owned).chain(["--json".to_owned()]).collect();
        let cli = OldCli { dir, flags };
        let said = cli.dir.dir().join("said");
        let file = std::fs::File::create(&said).unwrap();
        let mut signs_in =
            cli.command(&["signin", "--link"]).stdout(file.try_clone().unwrap()).stderr(file).spawn().unwrap();
        let code = (0..200).find_map(|_| {
            std::thread::sleep(std::time::Duration::from_millis(100));
            let text = std::fs::read_to_string(&said).unwrap();
            let at = text.find("yo-link")?;
            let ends = |c: char| !(c.is_ascii_alphanumeric() || "_.:-".contains(c));
            let code = &text[at..];
            code.find(ends).map(|end| code[..end].to_owned())
        });
        let code = code.unwrap_or_else(|| panic!("no code: {}", std::fs::read_to_string(&said).unwrap()));
        a.client.link_approve(yo::link_offer(code).unwrap()).unwrap();
        assert!(signs_in.wait().unwrap().success(), "{}", std::fs::read_to_string(&said).unwrap());
        cli
    }
}

/// Another device of `a`'s account.
fn sibling(a: &Watched) -> (Arc<YoClient>, Arc<Disk>) {
    let line = || Arc::new(Slow(a.http.clone(), 0));
    let request = yo::link_start(line()).unwrap();
    a.client.link_approve(yo::link_offer(request.text.clone()).unwrap()).unwrap();
    let linked = yo::link_wait(line(), request, 5).unwrap().expect("the bundle");
    let (name, secret, storage) = (linked.username, Some(linked.account_secret), linked.legacy_storage_key);
    let theirs = Disk::new();
    let (db, key, token) = (theirs.db(), vec![7; 32], String::new());
    let other =
        YoClient::register_username_db(line(), db, key, None, name, secret, storage, None, None, 0, token, None)
            .unwrap();
    other.set_trust_roots(vec![yo_tests::trust_root().to_vec()]).unwrap();
    other.set_zk_params(yo_tests::zk_params()).unwrap();
    (other, theirs)
}

/// A Yo as the app knows it: from whom, of when, in which group.
type Known = (String, u64, String);

fn known(events: &[YoEvent]) -> Vec<Known> {
    let of = |event: &YoEvent| match event {
        YoEvent::Message { user, sent_at_ms, .. } => Some((user.clone(), *sent_at_ms, String::new())),
        YoEvent::GroupMessage { user, sent_at_ms, group, .. } => Some((user.clone(), *sent_at_ms, group.clone())),
        _ => None,
    };
    events.iter().filter_map(of).collect()
}

/// `call` with something wrong at its first place, its second, and so on until it has no more: once, from there on, the
/// answer lost, the process ending. Before it a friend, a group and a stranger wrote, another device changed the storage
/// and so did this one. After it all goes well: each Yo shows once, whether the call failed or not, without a restart if
/// the process lives. What the app got it takes note of by name, as the apps do. Nothing is left for a restart.
fn at_every_place(call: &str, kind: &str) {
    let vault = kind == "vault";
    if kind == "old" && std::env::var_os("YO_OLD_CLI").is_none() {
        return println!("no YO_OLD_CLI: left out");
    }
    let hub = if vault { vaulted() } else { linking() };
    let (a, friend) = friends(&hub);
    if vault {
        a.client.set_vault_mode(yo::vault_mode(Arc::new(Slow(a.http.clone(), 0))).unwrap()).unwrap();
        a.client.migrate_to_vault(None).unwrap();
    }
    let group = friend.client.create_group("G".into(), vec![a.client.user_id()]).unwrap().id;
    let other = match kind {
        "old" => Other::Old(OldCli::linked(&hub, &a)),
        "vault" => Other::New(vault_sibling(&a)),
        _ => Other::New(sibling(&a)),
    };
    for _ in 0..3 {
        let events = a.client.maintenance().unwrap();
        a.client.acknowledge(events);
        other.settles();
        friend.client.maintenance().unwrap();
    }
    a.client.accept_group(group.clone()).unwrap();
    // Closed: a process that ended has nothing open as the next one starts.
    let Watched { disk, client, http, .. } = a;
    let me = client.user_id();
    drop(client);
    let service_first = call == "saved" || call == "notified";
    let turn = call != "unsaved";
    let open = |guest| everywhere(&disk, &http, guest, turn);
    let (mut app, mut places) = open(false);
    let (mut wrong, mut most, mut hand) = (Vec::new(), 0, false);
    let settle = |app: &YoClient, shown: &mut Vec<Known>| {
        for _ in 0..4 {
            friend.client.maintenance().unwrap();
            let events = app.sync(0).unwrap();
            shown.extend(known(&events));
            app.acknowledge(events);
        }
    };
    for how in [Wrong::Once, Wrong::On, Wrong::Unanswered, Wrong::Dies, Wrong::DiesAfter] {
        for left in 0.. {
            settle(&app, &mut Vec::new());
            assert_eq!(under_way(&app), Vec::<String>::new(), "{how:?} at {left}: left behind");
            hand = !hand;
            let (stranger, new) = (watched(&hub), watched(&hub));
            other.changes(hand, new.client.user_id());
            app.set_left_handed(!hand);
            for from in [&friend, &stranger] {
                from.client.send(SendTarget::Contact { id: me.clone() }, MessageKind::Yo).unwrap();
            }
            friend.client.send(SendTarget::Group { id: group.clone() }, MessageKind::Yo).unwrap();
            let mut service = service_first.then(|| open(true));
            if call == "saved" {
                let (service, _) = service.as_ref().unwrap();
                service.sync(0).unwrap();
            }
            let faults = service.as_ref().filter(|_| call == "notified").map_or(&places, |(_, places)| places).clone();
            let to = |who: &Watched| SendTarget::Contact { id: who.client.user_id() };
            // A Yo of the app's own waits: telling what was seen takes it along.
            if call == "seen" {
                let theirs = yo_tests::user_id(&new.client.user_id());
                http.fault(&oyip::net::api::deliver_path(&theirs), Fault::Answer(500));
                _ = app.send(to(&new), MessageKind::Yo);
                http.faults.lock().unwrap().clear();
                assert!(app.waiting() > 0, "{call}: {how:?} at the {left}th: it waits");
            }
            faults.wrong_at(left, how);
            let went = match call {
                "sync" => app.sync(0),
                "maintenance" => app.maintenance(),
                "saved" => app.saved_events(),
                "notified" => service.as_ref().unwrap().0.sync(0),
                "unsaved" => app.sync_unsaved(0).and_then(|events| {
                    if disk.is_frozen() {
                        Ok(events)
                    } else {
                        app.save_received().map(|()| events)
                    }
                }),
                "seen" => app.mark_seen(vec![friend.client.user_id(), format!("group:{group}")]).map(|_| Vec::new()),
                "send" => app.send(to(&friend), MessageKind::Yo),
                "send to somebody new" => app.send(to(&new), MessageKind::Yo),
                "send to a group" => app.send(SendTarget::Group { id: group.clone() }, MessageKind::Yo),
                "contact" => app.set_blocked(new.client.user_id(), true).map(|()| Vec::new()),
                "a new group" => app.create_group("N".into(), vec![friend.client.user_id()]).map(|made| made.events),
                "a group renamed" => app.rename_group(group.clone(), "Other".into()),
                "somebody added" => app.add_to_group(group.clone(), vec![new.client.user_id()]),
                call => panic!("{call}"),
            };
            let at = faults.over();
            let case = format!("{call}: {how:?} at the {left}th, {at:?}, {:?}", went.as_ref().map(Vec::len));
            let died = disk.is_frozen();
            let failed = went.is_err();
            let mut shown = Vec::new();
            if !died && call != "notified" {
                let events = went.unwrap_or_default();
                shown.extend(known(&events));
                app.acknowledge(events);
            }
            service = None;
            drop(service);
            if died {
                drop(app);
                disk.thaw();
                (app, places) = open(false);
            }
            settle(&app, &mut shown);
            // What the app sent: once, or not at all if it was told so.
            if let Some(to) = [("send", &friend), ("send to somebody new", &new)].iter().find(|(c, _)| *c == call) {
                let came = known(&to.1.client.sync(0).unwrap()).len();
                if came > 1 || came == 0 && !failed && !died {
                    // The friend's inbox was read in `settle`: only somebody new is counted here.
                    if call != "send" || came > 1 {
                        wrong.push(format!("{case}: the Yo sent came {came} times"));
                    }
                }
            }
            if call == "seen" {
                let came = known(&new.client.sync(0).unwrap()).len();
                if came != 1 {
                    wrong.push(format!("{case}: the Yo that waited came {came} times"));
                }
            }
            // Nothing waits for a restart.
            if left % 4 == 0 {
                drop(app);
                (app, places) = open(false);
                let events = app.saved_events().unwrap();
                if !known(&events).is_empty() {
                    wrong.push(format!("{case}: {} came only after a restart", known(&events).len()));
                }
                shown.extend(known(&events));
                app.acknowledge(events);
            }
            let all = shown.len();
            shown.sort();
            shown.dedup();
            if all != 3 || shown.len() != 3 {
                wrong.push(format!("{case}: {} of 3 shown, {all} times", shown.len()));
            }
            most = most.max(left);
            if at.is_none() {
                break;
            }
            assert!(left < 400, "{case}: no end");
        }
    }
    app.core_for_tests(|c| {
        let state = c.saved().state;
        println!(
            "{call}: vault {}, locked {}, unread {}",
            state.vault.is_some(),
            state.storage_locked,
            state.storage_unread.len()
        );
        assert_eq!((state.vault.is_some(), state.storage_locked), (vault, false));
    });
    println!("{call}, {kind}: {most} places, {} wrong", wrong.len());
    assert!(most > 1, "{call}: something can go wrong");
    assert!(wrong.is_empty(), "{call}: {} wrong: {wrong:#?}", wrong.len());
}

macro_rules! at_every_place {
    ($($name:ident: $call:literal, $kind:literal);* $(;)?) => {
        $(#[test]
        fn $name() {
            at_every_place($call, $kind);
        })*
    };
}

at_every_place! {
    a_sync_that_fails_anywhere_hides_no_yo: "sync", "plain";
    a_maintenance_that_fails_anywhere_hides_no_yo: "maintenance", "plain";
    a_look_at_what_is_saved_that_fails_anywhere_hides_no_yo: "saved", "plain";
    a_notification_that_fails_anywhere_hides_no_yo: "notified", "plain";
    a_sync_shown_before_its_save_that_fails_anywhere_hides_no_yo: "unsaved", "plain";
    a_send_that_fails_anywhere_hides_no_yo: "send", "plain";
    a_send_to_somebody_new_that_fails_anywhere_hides_no_yo: "send to somebody new", "plain";
    a_send_to_a_group_that_fails_anywhere_hides_no_yo: "send to a group", "plain";
    what_was_seen_told_as_it_fails_anywhere_hides_no_yo: "seen", "plain";
    a_contact_changed_as_it_fails_anywhere_hides_no_yo: "contact", "plain";
    a_new_group_that_fails_anywhere_hides_no_yo: "a new group", "plain";
    a_group_renamed_as_it_fails_anywhere_hides_no_yo: "a group renamed", "plain";
    somebody_added_as_it_fails_anywhere_hides_no_yo: "somebody added", "plain";
    a_sync_that_fails_anywhere_with_a_vault_hides_no_yo: "sync", "vault";
    a_maintenance_that_fails_anywhere_with_a_vault_hides_no_yo: "maintenance", "vault";
    a_look_at_what_is_saved_that_fails_anywhere_with_a_vault_hides_no_yo: "saved", "vault";
    a_notification_that_fails_anywhere_with_a_vault_hides_no_yo: "notified", "vault";
    a_sync_shown_before_its_save_that_fails_anywhere_with_a_vault_hides_no_yo: "unsaved", "vault";
    a_send_that_fails_anywhere_with_a_vault_hides_no_yo: "send", "vault";
    a_send_to_somebody_new_that_fails_anywhere_with_a_vault_hides_no_yo: "send to somebody new", "vault";
    a_send_to_a_group_that_fails_anywhere_with_a_vault_hides_no_yo: "send to a group", "vault";
    what_was_seen_told_as_it_fails_anywhere_with_a_vault_hides_no_yo: "seen", "vault";
    a_contact_changed_as_it_fails_anywhere_with_a_vault_hides_no_yo: "contact", "vault";
    a_new_group_that_fails_anywhere_with_a_vault_hides_no_yo: "a new group", "vault";
    a_group_renamed_as_it_fails_anywhere_with_a_vault_hides_no_yo: "a group renamed", "vault";
    somebody_added_as_it_fails_anywhere_with_a_vault_hides_no_yo: "somebody added", "vault";
    a_sync_that_fails_anywhere_with_an_old_device_hides_no_yo: "sync", "old";
    a_maintenance_that_fails_anywhere_with_an_old_device_hides_no_yo: "maintenance", "old";
    a_look_at_what_is_saved_that_fails_anywhere_with_an_old_device_hides_no_yo: "saved", "old";
    a_notification_that_fails_anywhere_with_an_old_device_hides_no_yo: "notified", "old";
    a_sync_shown_before_its_save_that_fails_anywhere_with_an_old_device_hides_no_yo: "unsaved", "old";
    a_send_that_fails_anywhere_with_an_old_device_hides_no_yo: "send", "old";
    a_send_to_somebody_new_that_fails_anywhere_with_an_old_device_hides_no_yo: "send to somebody new", "old";
    a_send_to_a_group_that_fails_anywhere_with_an_old_device_hides_no_yo: "send to a group", "old";
    what_was_seen_told_as_it_fails_anywhere_with_an_old_device_hides_no_yo: "seen", "old";
    a_contact_changed_as_it_fails_anywhere_with_an_old_device_hides_no_yo: "contact", "old";
    a_new_group_that_fails_anywhere_with_an_old_device_hides_no_yo: "a new group", "old";
    a_group_renamed_as_it_fails_anywhere_with_an_old_device_hides_no_yo: "a group renamed", "old";
    somebody_added_as_it_fails_anywhere_with_an_old_device_hides_no_yo: "somebody added", "old";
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
    /// In how many of a hundred requests the hub names a time an hour off.
    wrong_time: u64,
    meddler: Arc<Meddler>,
    http: Arc<Http>,
    disk: Arc<Disk>,
    owner: Owner,
    seed: Mutex<u64>,
    /// Requests until the process dies.
    left: std::sync::atomic::AtomicI64,
    calm: Calm,
    who: String,
    trace: Arc<Trace>,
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
    fn front(&self) -> bool {
        true
    }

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
    /// Asks the hub, noted.
    fn asks(&self, method: &str, path: &str, headers: Vec<yo::Header>, body: &[u8], lost: bool) -> HttpResult {
        if method == "POST" && path == oyip::net::api::INBOX_ACK {
            let files = self.disk.snapshot();
            let line = self.trace.note(format!("{} acknowledges", self.who));
            self.trace.saved.lock().unwrap().push((line, files));
        }
        let answer = plain(&self.http, method, path, headers, body);
        self.trace.request(&self.who, method, path, body, &answer, lost);
        answer
    }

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
            return self.asks(&method, &path, headers, &body, false);
        }
        let left = self.left.fetch_sub(1, std::sync::atomic::Ordering::SeqCst);
        let chance = next(&self.seed) % 100;
        if left <= 0 {
            // Before or after the hub had it.
            if left == 0 && chance.is_multiple_of(2) {
                self.asks(&method, &path, headers, &body, true);
            }
            self.trace.note(format!("{} DIES at {method} {path}", self.who));
            self.dies();
            return none("the process died");
        }
        std::thread::sleep(std::time::Duration::from_millis(chance % 7));
        match chance {
            0..4 => none("lost"),
            4..8 => {
                self.asks(&method, &path, headers, &body, true);
                none("its answer lost")
            }
            // The phone's clock is off, or the hub's: refused with a time, a wrong one now and then.
            at if (8..10 + self.wrong_time).contains(&at)
                && headers.iter().any(|h| h.name.eq_ignore_ascii_case(oyip::net::request::HEADER_SIGNATURE)) =>
            {
                let off = if chance < 8 + self.wrong_time { 3_600_000 } else { 0 };
                let body = oyip::net::request::clock_body(yo_core::wall_ms() + off);
                HttpResult { status: 401, body, error: None, headers: Vec::new() }
            }
            _ => {
                let inbox = method == "GET" && path.trim_start_matches('/').starts_with("v1/inbox?");
                let mut answer = self.asks(&method, &path, headers, &body, false);
                let asked = path.trim_start_matches('/');
                let about = ["v1/lookup", "v1/group"].iter().any(|kind| asked.starts_with(kind))
                    || inbox && chance.is_multiple_of(4);
                // Under a turn nobody else could change anything.
                if about && *self.owner.lock().unwrap() != Some(std::thread::current().id()) {
                    self.meddler.now();
                }
                // An inbox in two halves, the second one with what the first had.
                if inbox && answer.status == 200 && chance.is_multiple_of(3) && !path.contains("split=2") {
                    answer.status = 206;
                }
                answer
            }
        }
    }
}

/// While a question is on its way, its answer waits until somebody changed what it is about.
#[derive(Default)]
struct Meddler {
    at: Mutex<Option<std::sync::mpsc::SyncSender<std::sync::mpsc::SyncSender<()>>>>,
    /// How often a change was made before the answer was here, by what changed.
    done: Mutex<std::collections::BTreeMap<&'static str, usize>>,
}

impl Meddler {
    /// Called with an answer in hand: whoever meddles does it now, unless they are at it already.
    fn now(&self) {
        let Some(at) = self.at.lock().unwrap().clone() else { return };
        let (done, wait) = std::sync::mpsc::sync_channel(1);
        if at.try_send(done).is_ok() {
            _ = wait.recv_timeout(std::time::Duration::from_millis(700));
        }
    }
}

/// Somebody whose devices, groups and place on A's list change in the middle of A's questions. Their Yos are not
/// counted meanwhile; at the end each comes through both ways.
struct Pal {
    who: Watched,
    second: Mutex<Option<Watched>>,
    group: Mutex<Option<String>>,
}

impl Pal {
    fn new(hub: &TestHub) -> Pal {
        Pal { who: watched(hub), second: Mutex::default(), group: Mutex::default() }
    }

    fn id(&self) -> String {
        self.who.client.user_id()
    }

    /// Each of their devices reads, answers and writes to `me`, alone and in their group.
    fn writes(&self, hub: &TestHub, me: &str, dice: u64) {
        let second = self.second.lock().unwrap();
        for one in [Some(&self.who), second.as_ref()].into_iter().flatten() {
            _ = one.client.maintenance();
            _ = one.client.send(SendTarget::Contact { id: me.to_owned() }, MessageKind::Yo);
        }
        let mut group = self.group.lock().unwrap();
        match &*group {
            None if dice.is_multiple_of(2) => {
                *group = self.who.client.create_group("P".into(), vec![me.to_owned()]).ok().map(|g| g.id);
            }
            // Whoever left comes back.
            Some(id) => _ = self.who.client.add_to_group(id.clone(), vec![me.to_owned()]),
            None => {}
        }
        if let Some(id) = &*group {
            _ = self.who.client.send(SendTarget::Group { id: id.clone() }, MessageKind::Yo);
        }
        _ = hub;
    }

    /// One change, of what A's question may be about.
    fn changes(
        &self,
        hub: &TestHub,
        app: &YoClient,
        writers: &[(Watched, Option<String>)],
        dice: u64,
        came: &mut dyn FnMut(Vec<YoEvent>),
    ) -> &'static str {
        let (id, at) = (self.id(), (dice >> 8) as usize);
        let group = writers.iter().filter_map(|(w, g)| Some((w, g.clone()?))).nth(at % 3);
        match dice % 12 {
            0 | 1 => app.set_blocked(id, true).map_or("not set aside", |()| "set aside"),
            2 | 3 => app.set_blocked(id, false).map_or("not taken back", |()| "taken back"),
            4 => app.remove_friend(id).map_or("no removal", |()| "off the list"),
            5 => match app.accept(id) {
                Ok(got) => {
                    came(got);
                    "accepted"
                }
                Err(_) => "no yes",
            },
            6 | 7 => {
                let mut second = self.second.lock().unwrap();
                match second.take() {
                    Some(old) => {
                        let out = self.who.client.remove_device_by_key(old.client.device_key()).is_ok();
                        *second = (!out).then_some(old);
                        if out {
                            "a device out"
                        } else {
                            "no device out"
                        }
                    }
                    None => {
                        let c = &self.who.client;
                        *second = Some(account(hub, &Disk::new(), c.username().unwrap(), Some(c.account_secret())));
                        "a device in"
                    }
                }
            }
            8 | 9 => match group {
                Some((writer, group)) => match writer.client.add_to_group(group, vec![id]) {
                    Ok(_) => "into a group",
                    Err(_) => "no way into a group",
                },
                None => "no group",
            },
            10 => match group {
                Some((writer, group)) => match writer.client.remove_from_group(group, vec![id]) {
                    Ok(_) => "out of a group",
                    Err(_) => "no way out of a group",
                },
                None => "no group",
            },
            _ => match self.group.lock().unwrap().clone().map(|group| app.leave_group(group)) {
                Some(Ok(got)) => {
                    came(got);
                    "this account left"
                }
                _ => "no group left",
            },
        }
    }
}

/// Chance decides: strangers, friends and groups write; the app and its notification service read on one database,
/// their line fails, the turn is refused at any step and lost before any write, and both
/// processes die in the middle of anything, again and again; an app that does not die goes on, sending too. The hub
/// refuses the time, answers the inbox in halves, and has it full; another device of the account comes, writes into its
/// storage and is removed, which gives the vault a new key. Every Yo is shown once and only once.
#[test]
fn whatever_ends_when_every_yo_comes_once() {
    chances(1);
}

/// The same with a hub that often names a wrong time: nothing noted by it (the end of a block) may take a Yo of later.
#[test]
fn whatever_ends_when_the_hub_names_a_wrong_time() {
    chances(16);
}

fn chances(wrong_time: u64) {
    let runs = std::env::var("YO_TURN_RUNS").ok().and_then(|n| n.parse().ok()).unwrap_or(3u64);
    for run in 0..runs {
        let seed = std::env::var("YO_TURN_SEED").ok().and_then(|n| n.parse().ok()).unwrap_or_else(random_u64) + run;
        let seed = seed.wrapping_mul(2) | 1;
        println!("seed {seed}");
        chance(seed, wrong_time);
    }
}

fn chance(seed: u64, wrong_time: u64) {
    use std::collections::BTreeMap;
    use std::sync::atomic::Ordering::SeqCst;
    let mut config = oy_hub::config::Config::for_tests();
    let vault = seed & 2 == 0;
    // Into its vault in the middle of a question, or before all of it.
    let late = vault && seed & 4 == 0;
    config.yo_mut().add_devices = true;
    config.yo_mut().vault = vault;
    config.yo_mut().vault_enforce = vault;
    yo::set_vault_scope("127.0.0.1".into(), "yo".into()).unwrap();
    let hub = TestHub::start_with(config, "127.0.0.1:0");
    let disk = Disk::new();
    let dice = Mutex::new(seed);
    let owner = Owner::default();
    let trace = Arc::new(Trace::default());
    let opened = std::sync::atomic::AtomicUsize::new(0);
    let meddler = Arc::new(Meddler::default());
    let open = |guest: bool, left: i64| {
        let who = format!("{}{}", if guest { "service" } else { "app" }, opened.fetch_add(1, SeqCst));
        trace.note(format!("{who} opens, dies after {left}"));
        let calm = Calm::new(true.into());
        let line = Arc::new(Chance {
            wrong_time,
            meddler: meddler.clone(),
            http: Http::unrecorded(hub.url()),
            disk: disk.clone(),
            owner: owner.clone(),
            seed: Mutex::new(next(&dice) | 1),
            left: left.into(),
            calm: calm.clone(),
            who,
            trace: trace.clone(),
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
        let (name, key, lock) = (username(name_number()), vec![7; 32], Process::new(&disk));
        let token = String::new();
        let a = YoClient::register_username_db(
            line.clone(),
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
        let a = a.unwrap();
        if vault && !late {
            a.set_vault_mode(yo::vault_mode(line).unwrap()).unwrap();
            a.migrate_to_vault(None).unwrap();
        }
        a.user_id()
    };
    let moves = |app: &YoClient| {
        let mode = yo::vault_mode(Arc::new(Slow(Http::unrecorded(hub.url()), 0))).unwrap();
        app.set_vault_mode(mode)?;
        app.migrate_to_vault(None)
    };
    let moved = std::sync::atomic::AtomicBool::new(!late);
    let pals: Vec<Pal> = (0..2).map(|_| Pal::new(&hub)).collect();
    let theirs: Vec<String> = pals.iter().map(Pal::id).collect();
    *trace.to.lock().unwrap() = oyip::net::api::deliver_path(&yo_tests::user_id(&me));
    // The account's other device, on a line that works: what it showed.
    let mut other: Option<Arc<YoClient>> = None;
    let (mut joined, mut removed) = (0, 0);
    // Their files stay as long as they may be written.
    let mut others = Vec::new();
    let (mut sent, mut deaths) = (0, 0);
    let mut groups = 0;
    let mut writers: Vec<(Watched, Option<String>)> = Vec::new();
    // By sender and whether to a group: how many were sent.
    let mut wrote: BTreeMap<(String, bool), usize> = BTreeMap::new();
    let mut said = Vec::new();
    // By sender, group and time: how often shown.
    let mut shown: BTreeMap<(String, String, u64), usize> = BTreeMap::new();
    // Shown by an app that died as it said so: they come once more, and it knows them by their time.
    let mut unsure = std::collections::BTreeSet::new();
    let told = trace.clone();
    let mut show = |events: Vec<YoEvent>, died: bool| {
        for event in events {
            let yo = match event {
                YoEvent::Message { user, sent_at_ms, .. } => (user, String::new(), sent_at_ms),
                YoEvent::GroupMessage { group, user, sent_at_ms, .. } => (user, group, sent_at_ms),
                _ => continue,
            };
            told.note(format!("SHOWN {}@{}{} died {died}", yo.0, yo.2, if yo.1.is_empty() { "" } else { "g" }));
            if !unsure.remove(&yo) {
                *shown.entry(yo.clone()).or_default() += 1;
            }
            if died {
                unsure.insert(yo);
            }
        }
    };
    let mut living = None;
    let full = next(&dice) % 40;
    for step in 0..14 {
        // Full once in some runs: more than one page of the hub's.
        if full == step && !writers.is_empty() {
            for _ in 0..oyip::net::limits::MAX_INBOX_FETCH + 20 {
                let (writer, _) = &writers[0];
                let to = SendTarget::Contact { id: me.clone() };
                let went = writer.client.send(to, MessageKind::Yo).is_ok();
                trace.note(format!("{} SENT {went}", writer.client.user_id()));
                sent += usize::from(went);
                *wrote.entry((writer.client.user_id(), false)).or_default() += usize::from(went);
            }
        }
        if other.is_none() && next(&dice).is_multiple_of(4) {
            let (app, calm) = living.take().unwrap_or_else(|| open(false, i64::MAX / 2));
            calm.store(true, SeqCst);
            if !moved.swap(true, SeqCst) {
                moves(&app).unwrap();
            }
            let line = || Arc::new(Slow(Http::unrecorded(hub.url()), 0));
            let request = yo::link_start(line()).unwrap();
            app.link_approve(yo::link_offer(request.text.clone()).unwrap()).unwrap();
            let linked = yo::link_wait(line(), request, 5).unwrap().expect("the bundle");
            let theirs = Disk::new();
            let (db, key) = (theirs.db(), vec![7; 32]);
            others.push(theirs);
            let new = match vault {
                true => YoClient::register_linked_db(line(), db, key, None, linked, 0, String::new()),
                false => {
                    let (name, secret) = (linked.username, Some(linked.account_secret));
                    YoClient::register_username_db(
                        line(),
                        db,
                        key,
                        None,
                        name,
                        secret,
                        linked.legacy_storage_key,
                        None,
                        None,
                        0,
                        String::new(),
                        None,
                    )
                }
            };
            let new = new.unwrap();
            new.set_trust_roots(vec![yo_tests::trust_root().to_vec()]).unwrap();
            new.set_zk_params(yo_tests::zk_params()).unwrap();
            other = Some(new);
            joined += 1;
            trace.note("the other device is there".into());
            calm.store(false, SeqCst);
            living = Some((app, calm));
        }
        for _ in 0..next(&dice) % 5 {
            if writers.len() < 7 && (writers.is_empty() || next(&dice).is_multiple_of(2)) {
                let writer = watched(&hub);
                *writer.turns.trace.lock().unwrap() = Some((writer.client.user_id(), trace.clone()));
                writers.push((writer, None));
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
            let in_group = matches!(target, SendTarget::Group { .. });
            trace.note(format!("{} sends, group {in_group}", writer.client.user_id()));
            let went = writer.client.send(target, MessageKind::Yo);
            trace.note(format!("{} SENT {:?}", writer.client.user_id(), went.as_ref().map(Vec::len)));
            if went.is_ok() {
                sent += 1;
                *wrote.entry((writer.client.user_id(), in_group)).or_default() += 1;
            }
        }
        pals.iter().for_each(|pal| pal.writes(&hub, &me, next(&dice)));
        let dies = match next(&dice) % 3 {
            0 => i64::MAX / 2,
            _ => 1 + (next(&dice) % 60) as i64,
        };
        let service_dies = 1 + (next(&dice) % 30) as i64;
        let (app, calm) = living.take().unwrap_or_else(|| open(false, dies));
        let (service, service_calm) = open(true, service_dies);
        let front = next(&dice).is_multiple_of(2);
        let to: Vec<String> = writers.iter().map(|(writer, _)| writer.client.user_id()).collect();
        let sends: Vec<Option<String>> =
            (0..5).map(|_| to.get(next(&dice) as usize % (to.len() + 2)).cloned()).collect();
        let removes = other.as_ref().filter(|_| next(&dice).is_multiple_of(3)).map(|other| other.device_key());
        let remove_at = next(&dice) as usize % 5;
        let taken_out = std::sync::atomic::AtomicBool::new(false);
        let accepts = to.get(next(&dice) as usize % (to.len() + 1)).cloned();
        let (go, comes) = std::sync::mpsc::sync_channel::<std::sync::mpsc::SyncSender<()>>(0);
        *meddler.at.lock().unwrap() = Some(go);
        let comes = Mutex::new(comes);
        let (busy, brought) = (Mutex::new(()), Mutex::new(Vec::new()));
        let ways = next(&dice) | 1;
        let events = std::thread::scope(|s| {
            s.spawn(|| {
                let ways = Mutex::new(ways);
                while let Ok(done) = comes.lock().unwrap().recv() {
                    let way = next(&ways);
                    // Until what it brings is noted, nothing is told to be shown.
                    let at_it = busy.lock().unwrap();
                    let what = match way.is_multiple_of(3) && !moved.load(SeqCst) {
                        true => match moves(&app) {
                            Ok(_) => {
                                moved.store(!disk.is_frozen(), SeqCst);
                                "into the vault"
                            }
                            Err(_) => "no way into the vault",
                        },
                        false => {
                            pals[(way >> 4) as usize % pals.len()].changes(&hub, &app, &writers, way >> 6, &mut |got| {
                                if !disk.is_frozen() {
                                    brought.lock().unwrap().push(got);
                                }
                            })
                        }
                    };
                    drop(at_it);
                    let what = if done.try_send(()).is_ok() { what } else { "too late" };
                    trace.note(format!("MEANWHILE {what}"));
                    *meddler.done.lock().unwrap().entry(what).or_default() += 1;
                }
            });
            // The other device writes into the same storage meanwhile; removed in the middle of it, it fails.
            if let Some(other) = &other {
                s.spawn(|| {
                    for _ in 0..3 {
                        _ = other.sync(0);
                        if let Some(id) = &accepts {
                            let yes = other.accept(id.clone());
                            trace.note(format!("the other device says yes to {id}: {:?}", yes.map(|e| e.len())));
                        }
                        let went = other.maintenance();
                        trace.note(format!("the other device's round: {:?}", went.map(|e| e.len())));
                    }
                });
            }
            s.spawn(|| {
                service.read_inbox_for(20_000);
                _ = service.sync(0);
            });
            let app = s.spawn(|| {
                let mut events = Vec::new();
                // Shown, the core not told so yet: dying now, the app gets them once more. Living on, it does not.
                let mut untold = Vec::new();
                let tell = |untold: &mut Vec<_>, events: &mut Vec<_>| {
                    let _all = busy.lock().unwrap();
                    untold.append(&mut brought.lock().unwrap());
                    calm.store(true, SeqCst);
                    app.acknowledge_events();
                    calm.store(false, SeqCst);
                    let died = disk.is_frozen();
                    events.extend(untold.drain(..).map(|got| (got, died)));
                };
                for (round, to) in sends.into_iter().enumerate() {
                    if let Some(key) = removes.as_ref().filter(|_| round >= remove_at) {
                        if !taken_out.load(SeqCst) && app.remove_device_by_key(key.clone()).is_ok() {
                            taken_out.store(!disk.is_frozen(), SeqCst);
                        }
                    }
                    let sent = to.map(|id| app.send(SendTarget::Contact { id }, MessageKind::Yo));
                    if let (Some(Ok(got)), false) = (sent, disk.is_frozen()) {
                        untold.push(got);
                    }
                    let got = if front && round == 0 { app.maintenance() } else { app.sync(0) };
                    // Shown only while it lives.
                    let Ok(got) = got else { continue };
                    if !disk.is_frozen() {
                        let threads = got.iter().filter_map(|event| match event {
                            YoEvent::Message { user, .. } => Some(user.clone()),
                            YoEvent::GroupMessage { group, .. } => Some(group.clone()),
                            _ => None,
                        });
                        let threads: Vec<String> = threads.collect();
                        untold.push(got);
                        tell(&mut untold, &mut events);
                        if !threads.is_empty() {
                            _ = app.mark_seen(threads);
                        }
                    }
                }
                {
                    let _all = busy.lock().unwrap();
                    untold.append(&mut brought.lock().unwrap());
                }
                match disk.is_frozen() {
                    true => events.extend(untold.into_iter().map(|got| (got, true))),
                    false => tell(&mut untold, &mut events),
                }
                events
            });
            let events = app.join();
            // Whoever meddles ends with the last who can ask.
            *meddler.at.lock().unwrap() = None;
            events.unwrap()
        });
        events.into_iter().for_each(|(events, died)| show(events, died));
        // By a call that was still under way then.
        let rest = brought.into_inner().unwrap();
        rest.into_iter().for_each(|got| show(got, disk.is_frozen()));
        if taken_out.load(SeqCst) {
            other = None;
            removed += 1;
            trace.note("the other device is out".into());
        }
        // Why either gave something up, if one did.
        if !disk.is_frozen() {
            for (name, client, calm) in [("app", &app, &calm), ("service", &service, &service_calm)] {
                let was = calm.swap(true, SeqCst);
                said.push(client.core_for_tests(|c| format!("{step} {name}: {} {:?}", c.dropped(), c.drop_reasons())));
                // Envelopes of a save that failed are unsaved in truth, until the next one.
                let left: Vec<String> = under_way(client)
                    .into_iter()
                    .filter(|what| what != "envelopes unsaved" && what != "a save due")
                    .collect();
                if !left.is_empty() {
                    trace.keep(seed, &format!("left behind by {name} in step {step}: {left:?}\n{}", said.join("\n")));
                    panic!("seed {seed}: left behind by {name} in step {step}: {left:?}");
                }
                calm.store(was, SeqCst);
            }
        }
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
        trace.note(format!("step {step} over"));
    }
    // Quiet: all that is still on its way comes, to the app that lives still, if one does.
    let (app, calm) = living.unwrap_or_else(|| open(false, i64::MAX / 2));
    calm.store(true, SeqCst);
    let mut stuck = Vec::new();
    for round in 0..8 {
        writers.iter().for_each(|(writer, _)| _ = writer.client.maintenance().unwrap());
        match app.maintenance() {
            Ok(events) => show(events, false),
            Err(error) => {
                println!("STUCK in quiet round {round}: {error:?}, {}", what_is_held(&app));
                trace.note(format!("STUCK in quiet round {round}: {error:?}"));
                stuck.push(round);
            }
        }
        app.acknowledge_events();
    }
    if stuck.contains(&7) {
        // What the apps do now and then: whether that frees it.
        let synced = app.vault_sync();
        let after = app.maintenance();
        println!("STUCK to the end; a vault sync {synced:?}, then {:?}", after.as_ref().map(Vec::len));
        show(after.unwrap_or_default(), false);
    }
    // Who was refused meanwhile waits its minute, then sends again; what waits for a friend's key alone is told nobody.
    let waits = |c: &YoClient| c.core_for_tests(|c| c.waiting().max(c.unsent_for_tests())) > 0;
    // Both of its clocks.
    let later_by = |c: &YoClient, minutes: u64| {
        let later = move || yo_core::wall_ms() + minutes * 61_000;
        c.core_for_tests(|c| {
            c.pass_time_for_tests(61_000);
            c.set_clock(Arc::new(later));
        });
    };
    // The app's from the third on: a new key goes to the hub up to two minutes after it went to friends, and who was
    // refused just before tries again a minute later.
    for minute in 1..=5 {
        let late: Vec<&YoClient> = writers.iter().map(|(w, _)| &*w.client).filter(|c| waits(c)).collect();
        if late.is_empty() {
            break;
        }
        println!("WAITS seed {seed}: {} senders, minute {minute}", late.len());
        for one in &late {
            let user = one.user_id();
            println!("WAITS FOR {user}: {}", between(one, &app));
        }
        for _ in 0..3 {
            for one in &late {
                later_by(one, minute);
                _ = one.maintenance();
            }
            if minute >= 3 {
                later_by(&app, minute);
            }
            show(app.maintenance().unwrap(), false);
            app.acknowledge_events();
        }
    }
    // Whatever changed, in the end each of theirs comes through, both ways, to and from every device they have.
    for pal in &pals {
        app.set_blocked(pal.id(), false).unwrap();
        show(app.accept(pal.id()).unwrap(), false);
    }
    let settle = |show: &mut dyn FnMut(Vec<YoEvent>, bool)| {
        let mut came = Vec::new();
        for _ in 0..4 {
            show(app.maintenance().unwrap(), false);
            app.acknowledge_events();
            for (n, pal) in pals.iter().enumerate() {
                let second = pal.second.lock().unwrap();
                for (at, one) in [Some(&pal.who), second.as_ref()].into_iter().enumerate() {
                    let Some(one) = one else { continue };
                    let got = one.client.maintenance().unwrap();
                    came.extend(got.into_iter().filter_map(|e| match e {
                        YoEvent::Message { user, sent_at_ms, .. } if user == me => Some((n, at, sent_at_ms)),
                        _ => None,
                    }));
                    one.client.acknowledge_events();
                }
            }
        }
        came
    };
    settle(&mut show);
    let begun = yo_core::wall_ms();
    let (mut writes, mut on_the_way) = (Vec::new(), Vec::new());
    for (n, pal) in pals.iter().enumerate() {
        show(app.send(SendTarget::Contact { id: pal.id() }, MessageKind::Yo).unwrap(), false);
        let second = pal.second.lock().unwrap();
        for (at, one) in [Some(&pal.who), second.as_ref()].into_iter().enumerate() {
            if let Some(one) = one {
                let got = one.client.send(SendTarget::Contact { id: me.clone() }, MessageKind::Yo).unwrap();
                on_the_way.extend(got.into_iter().filter_map(|e| match e {
                    YoEvent::Message { user, sent_at_ms, .. } if user == me => Some((n, at, sent_at_ms)),
                    _ => None,
                }));
                writes.push((n, at));
            }
        }
    }
    let mut came = settle(&mut show);
    came.extend(on_the_way);
    let counted = |came: &[(usize, usize, u64)]| {
        let mut reached: Vec<(usize, usize)> = came.iter().map(|(n, at, _)| (*n, *at)).collect();
        reached.sort_unstable();
        let new = shown_now(&trace);
        let of = |id: &String| {
            let at = |l: &String| l.split_once(&format!("SHOWN {id}@"))?.1.split(' ').next()?.parse::<u64>().ok();
            new.iter().filter_map(at).filter(|at| *at >= begun).count()
        };
        (reached, theirs.iter().map(of).collect::<Vec<usize>>())
    };
    let due: Vec<usize> = (0..pals.len()).map(|n| writes.iter().filter(|(pal, _)| *pal == n).count()).collect();
    let mut end = counted(&came);
    for minute in 1..=3 {
        let all = pals.iter().flat_map(|pal| {
            let second = pal.second.lock().unwrap().as_ref().map(|one| one.client.clone());
            [Some(pal.who.client.clone()), second].into_iter().flatten()
        });
        // What came of a device not known yet waits there for its next question, one a minute (`deferred_due`).
        let parked = |c: &YoClient| c.core_for_tests(|c| c.saved().state.deferred.len());
        let late: Vec<Arc<YoClient>> = all.chain([app.clone()]).filter(|c| waits(c) || parked(c) > 0).collect();
        if end == (writes.clone(), due.clone()) || late.is_empty() {
            break;
        }
        let held: usize = late.iter().map(|c| parked(c)).sum();
        println!("WAITS seed {seed}: {} of those who changed, {held} parked, minute {minute}, {end:?}", late.len());
        late.iter().for_each(|c| later_by(c, 3 + minute));
        // The time passes for the app too, though nothing waits there: it may have something to finish for the account's
        // other device.
        if !waits(&app) {
            later_by(&app, 3 + minute);
        }
        came.extend(settle(&mut show));
        end = counted(&came);
    }
    // Devices nobody here knows are looked up so many times a day only: with the next day, what waited for that comes.
    let (spent, parked) = app.core_for_tests(|c| {
        let state = c.saved().state;
        (state.recovery_lookups.1, state.deferred.len())
    });
    if end != (writes.clone(), due.clone()) && (parked > 0 || spent >= yo_core::RECOVERY_LOOKUPS_PER_DAY / 2) {
        println!("LIMIT seed {seed}: {spent} lookups, {end:?} of {writes:?} {due:?}, {}", what_is_held(&app));
        app.core_for_tests(|c| c.reset_recovery_limits_for_tests());
        came.extend(settle(&mut show));
        end = counted(&came);
    }
    let (reached, from) = end;
    let meanwhile = std::mem::take(&mut *meddler.done.lock().unwrap());
    if reached != writes || from != due {
        for pal in &pals {
            let second = pal.second.lock().unwrap();
            for one in [Some(&pal.who), second.as_ref()].into_iter().flatten() {
                let more = one.client.core_for_tests(|c| {
                    let state = c.saved().state;
                    let of = state.contacts.get(&me).map(|c| (c.accepted, c.blocked, c.devices.len(), c.unconfirmed));
                    let pin = state.identities.get(&me).map(|pin| (pin.serial, pin.devices.len()));
                    format!(
                        "{of:?} {pin:?} {:?} waiting {} {:?}",
                        state.recovery_lookups,
                        c.waiting(),
                        c.drop_reasons()
                    )
                });
                println!("PAL HOLDS {}: {} {more}", pal.id(), what_is_held(&one.client));
                println!("PAL HAS {}: {}", pal.id(), between(&one.client, &app));
            }
        }
        let ours = app.core_for_tests(|c| {
            let state = c.saved().state;
            let of = |id: &String| state.contacts.get(id).map(|c| (c.accepted, c.blocked, c.gone, c.devices.len()));
            format!("{:?} waiting {} {:?}", theirs.iter().map(of).collect::<Vec<_>>(), c.waiting(), c.drop_reasons())
        });
        println!("PAL HOLDS app: {ours}");
        trace.keep(
            seed,
            &format!("pals: reached {reached:?} of {writes:?}, from them {from:?} of {due:?}, {meanwhile:?}"),
        );
    }
    assert_eq!((reached, from), (writes, due), "seed {seed}: whoever changed meanwhile, {meanwhile:?}");
    // What a call received the hub is told as the next one begins: what came with the last one above is told now.
    for _ in 0..4 {
        if !still_waits(&app).iter().any(|what| what.contains("not told to the hub")) {
            break;
        }
        println!("TOLD NEXT seed {seed}: {:?}", still_waits(&app));
        show(app.maintenance().unwrap(), false);
        app.acknowledge_events();
    }
    // Nobody's memory says that something is under way, and the app's has nothing left to do.
    let mut left: Vec<String> = under_way(&app).into_iter().map(|what| format!("app: {what}")).collect();
    left.extend(still_waits(&app).into_iter().map(|what| format!("app still: {what}")));
    for (writer, _) in &writers {
        left.extend(under_way(&writer.client).into_iter().map(|what| format!("{}: {what}", writer.client.user_id())));
    }
    for pal in &pals {
        let second = pal.second.lock().unwrap();
        for one in [Some(&pal.who), second.as_ref()].into_iter().flatten() {
            left.extend(under_way(&one.client).into_iter().map(|what| format!("{}, who changed: {what}", pal.id())));
        }
    }
    if !left.is_empty() {
        println!("LEFT seed {seed}: {left:?}");
        trace.keep(seed, &format!("left {left:?}\n{}", said.join("\n")));
    }
    let twice: Vec<_> = shown.iter().filter(|(_, times)| **times > 1).collect();
    if !twice.is_empty() {
        trace.keep(seed, &format!("twice {twice:?}"));
    }
    assert!(twice.is_empty(), "seed {seed}: twice: {twice:?}");
    shown.retain(|(user, _, _), _| !theirs.contains(user));
    if shown.len() != sent {
        let mut came: BTreeMap<(String, bool), usize> = BTreeMap::new();
        shown.keys().for_each(|(user, group, _)| *came.entry((user.clone(), !group.is_empty())).or_default() += 1);
        println!("sent {wrote:?}\nshown {came:?}");
        for (writer, group) in &writers {
            let state = writer
                .client
                .core_for_tests(|c| format!("waiting {} dropped {} {:?}", c.waiting(), c.dropped(), c.drop_reasons()));
            println!("{} group {group:?}: {state}", writer.client.user_id());
        }
        said.push(app.core_for_tests(|c| format!("end: {} {:?}", c.dropped(), c.drop_reasons())));
        println!("vault {vault}, {deaths} deaths, {joined} came, {removed} went\n{}", said.join("\n"));
        println!("still held: {}", what_is_held(&app));
        let out = |when: &str| {
            let view = app.core_for_tests(|c| c.outbox_view());
            println!("APP OUT {when}: {view:?}");
        };
        out("before");
        // Whether they come later, and when: looked for on, but wrong all the same.
        let before = shown.len();
        for minute in 1..=30u64 {
            let later = move || {
                let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap();
                now.as_millis() as u64 + minute * 61_000
            };
            writers.iter().for_each(|(writer, _)| {
                writer.client.core_for_tests(|c| {
                    c.pass_time_for_tests(61_000);
                    c.set_clock(Arc::new(later));
                });
                _ = writer.client.maintenance();
            });
            app.core_for_tests(|c| {
                c.pass_time_for_tests(61_000);
                c.set_clock(Arc::new(later));
            });
            for event in app.maintenance().unwrap_or_default() {
                let (user, at) = match event {
                    YoEvent::Message { user, sent_at_ms, .. } => (user, sent_at_ms),
                    YoEvent::GroupMessage { user, sent_at_ms, .. } => (user + " in a group", sent_at_ms),
                    _ => continue,
                };
                println!("LATER, after {minute} min: {user}@{at}");
            }
        }
        out("half an hour on");
        trace.keep(seed, &format!("sent {wrote:?}\nshown {before}: {came:?}\n{}", said.join("\n")));
    }
    if !stuck.is_empty() && shown.len() == sent {
        trace.keep(seed, &format!("stuck {stuck:?}\n{}", said.join("\n")));
    }
    assert_eq!(shown.len(), sent, "seed {seed}: each of them");
    assert!(left.is_empty(), "seed {seed}: left behind: {left:?}");
    assert!(stuck.is_empty(), "seed {seed}: all came, but the app's maintenance failed in quiet rounds {stuck:?}");
    println!(
        "seed {seed}: {sent} Yos, {deaths} deaths, vault {vault}, {joined} devices came, {removed} went, \
         meanwhile {meanwhile:?}"
    );
}

/// What was shown so far, by the trace.
fn shown_now(trace: &Trace) -> Vec<String> {
    trace.lines.lock().unwrap().iter().filter(|l| l.contains(" SHOWN ")).cloned().collect()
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

/// What a step asked under its turns: at most one request each, and that one changes something at the hub. What only
/// asks goes without the turn.
fn one_at_most(who: &Watched, step: &str) {
    let (turns, _) = who.turns.since();
    let asks = |r: &String| r.starts_with("GET") || r.ends_with("/lookup") || r.ends_with("/group-credential");
    for turn in &turns {
        assert!(turn.len() <= 1, "{step}: {} requests in one turn: {turn:?}", turn.len());
        assert!(!turn.iter().any(asks), "{step}: asked under a turn: {turn:?}");
    }
}

/// The rule for every look at the inbox and every time the app comes back in front, whatever waits there: no turn is
/// held for more than one request, so on a slow line nobody waits for more than one either.
#[test]
fn no_turn_is_held_for_more_than_one_request() {
    let hub = TestHub::start();
    let a = registered(&hub, &Disk::new());
    // The registration's own turn is not looked at: no other process knows the account before it ends.
    a.turns.since();
    a.client.maintenance().unwrap();
    one_at_most(&a, "the first time in front, after the registration");
    let others: Vec<Watched> = (0..5).map(|_| watched(&hub)).collect();
    others.iter().for_each(|other| yo_to(other, &a));
    a.turns.since();
    assert_eq!(yos(&a.client.sync(0).unwrap()), 5, "five strangers, all at once");
    one_at_most(&a, "Yos of five strangers");
    a.client.sync(0).unwrap();
    one_at_most(&a, "the work after them");
    for other in &others {
        a.client.accept(other.client.user_id()).unwrap();
    }
    for _ in 0..3 {
        a.client.maintenance().unwrap();
        others.iter().for_each(|other| _ = other.client.maintenance().unwrap());
    }
    a.turns.since();
    let mut groups = Vec::new();
    for (n, other) in others.iter().enumerate().take(4) {
        let group = other.client.create_group(format!("G{n}"), vec![a.client.user_id()]).unwrap().id;
        other.client.send(SendTarget::Group { id: group.clone() }, MessageKind::Yo).unwrap();
        groups.push(group);
    }
    a.turns.since();
    assert_eq!(group_yos(&a.client.sync(0).unwrap()), 4, "Yos of four new groups, with the very sync that read them");
    one_at_most(&a, "Yos of four new groups");
    a.client.maintenance().unwrap();
    one_at_most(&a, "the work after them");
    // Back after a while: Yos, and the groups changed meanwhile.
    for (n, other) in others.iter().enumerate().take(4) {
        other.client.maintenance().unwrap();
        (0..3).for_each(|_| yo_to(other, &a));
        other.client.rename_group(groups[n].clone(), format!("H{n}")).unwrap();
        other.client.send(SendTarget::Group { id: groups[n].clone() }, MessageKind::Yo).unwrap();
    }
    a.turns.since();
    let events = a.client.maintenance().unwrap();
    assert_eq!((yos(&events), group_yos(&events)), (12, 4));
    one_at_most(&a, "back in front");
    assert!(a.client.groups().unwrap().iter().all(|g| g.name.starts_with('H')), "the groups as they are now");
}

fn group_yos(events: &[YoEvent]) -> usize {
    events.iter().filter(|e| matches!(e, YoEvent::GroupMessage { .. })).count()
}

/// Yos of strangers and friends show in the order they were sent, though a stranger has to be looked up first.
#[test]
fn nobody_passes_a_stranger_who_wrote_first() {
    let hub = TestHub::start();
    let (a, friend) = friends(&hub);
    let strangers: Vec<Watched> = (0..3).map(|_| watched(&hub)).collect();
    let mut sent = Vec::new();
    for stranger in &strangers {
        for from in [stranger, &friend, stranger] {
            yo_to(from, &a);
            sent.push(from.client.user_id());
        }
    }
    let shown: Vec<String> = (a.client.sync(0).unwrap().into_iter())
        .filter_map(|e| match e {
            YoEvent::Message { user, .. } => Some(user),
            _ => None,
        })
        .collect();
    assert_eq!(shown, sent);
}

/// How long a process waited for its turns and held them (ms).
#[derive(Default)]
struct Times {
    longest: std::sync::atomic::AtomicU64,
    since: Mutex<Option<std::time::Instant>>,
}

struct Timed(Arc<Process>, Arc<Times>);

impl yo::StateLock for Timed {
    fn front(&self) -> bool {
        true
    }

    fn doing(&self, _: String) {}
    fn lock(&self) -> Result<(), yo::YoError> {
        self.0.hold();
        *self.1.since.lock().unwrap() = Some(std::time::Instant::now());
        Ok(())
    }

    fn held(&self) -> bool {
        yo::StateLock::held(self.0.as_ref())
    }

    fn unlock(&self, _: bool) {
        let held = self.1.since.lock().unwrap().take().unwrap().elapsed().as_millis() as u64;
        self.1.longest.fetch_max(held, std::sync::atomic::Ordering::SeqCst);
        self.0.release();
    }
}

/// A on `disk`, opened again over a line of `ms` a request; the longest of its turns.
fn slowly(hub: &TestHub, disk: &Arc<Disk>, ms: u64, guest: bool) -> (Arc<YoClient>, Arc<Times>) {
    let times = Arc::new(Times::default());
    let lock: Arc<dyn yo::StateLock> = Arc::new(Timed(Process::new(disk), times.clone()));
    let line = Arc::new(Slow(Http::new(hub.url()), ms));
    let client = YoClient::open_db(line, disk.db(), vec![7; 32], guest, Some(lock)).unwrap();
    client.set_trust_roots(vec![yo_tests::trust_root().to_vec()]).unwrap();
    client.set_zk_params(yo_tests::zk_params()).unwrap();
    (client, times)
}

/// A's database with Yos of five strangers and of four new groups waiting at the hub, and a friend of A's.
fn much_waits(hub: &TestHub) -> (Arc<Disk>, Vec<Watched>) {
    let disk = Disk::new();
    let a = {
        let lock: Arc<dyn yo::StateLock> = Process::new(&disk);
        let name = username(name_number());
        let line = Arc::new(Slow(Http::new(hub.url()), 0));
        let (key, token) = (vec![7; 32], String::new());
        YoClient::register_username_db(line, disk.db(), key, Some(lock), name, None, None, None, None, 0, token, None)
            .unwrap()
    };
    a.set_trust_roots(vec![yo_tests::trust_root().to_vec()]).unwrap();
    a.set_zk_params(yo_tests::zk_params()).unwrap();
    a.maintenance().unwrap();
    let others: Vec<Watched> = (0..10).map(|_| watched(hub)).collect();
    let to_a = |from: &Watched| {
        from.client.send(SendTarget::Contact { id: a.user_id() }, MessageKind::Yo).unwrap();
    };
    others[..5].iter().for_each(to_a);
    a.sync(0).unwrap();
    for friend in &others[..5] {
        a.accept(friend.client.user_id()).unwrap();
    }
    for _ in 0..3 {
        a.maintenance().unwrap();
        others[..5].iter().for_each(|friend| _ = friend.client.maintenance().unwrap());
    }
    a.acknowledge_events();
    let me = a.user_id();
    drop(a);
    for stranger in &others[5..] {
        stranger.client.send(SendTarget::Contact { id: me.clone() }, MessageKind::Yo).unwrap();
    }
    for (n, friend) in others.iter().enumerate().take(4) {
        let group = friend.client.create_group(format!("G{n}"), vec![me.clone()]).unwrap().id;
        friend.client.send(SendTarget::Group { id: group }, MessageKind::Yo).unwrap();
    }
    (disk, others)
}

/// Measured (`--ignored --nocapture`): the longest turn while much waits, how long a Yo sent meanwhile takes to be
/// queued and out, and how long the notification service takes for a Yo that comes meanwhile.
#[test]
#[ignore = "measures time"]
fn how_long_turns_are_held() {
    use std::time::{Duration, Instant};
    for ms in [50, 500, 2_000] {
        let hub = TestHub::start();
        let (disk, others) = much_waits(&hub);
        let (a, times) = slowly(&hub, &disk, ms, false);
        let me = a.user_id();
        let began = Instant::now();
        let (shown, all, sent, (read, notified)) = std::thread::scope(|s| {
            let app = s.spawn(|| {
                let first = a.maintenance().unwrap();
                (yos(&first) + group_yos(&first), began.elapsed())
            });
            std::thread::sleep(Duration::from_millis(ms + ms / 2));
            let sending = s.spawn(|| {
                let at = Instant::now();
                a.send(SendTarget::Contact { id: others[0].client.user_id() }, MessageKind::Yo).unwrap();
                at.elapsed()
            });
            others[1].client.send(SendTarget::Contact { id: me }, MessageKind::Yo).unwrap();
            let service = s.spawn(|| {
                let at = Instant::now();
                let (guest, _) = slowly(&hub, &disk, ms, true);
                guest.read_inbox_for(20_000);
                let came = guest.sync(0).unwrap();
                (yos(&came) + group_yos(&came), at.elapsed())
            });
            let (shown, all) = app.join().unwrap();
            (shown, all, sending.join().unwrap(), service.join().unwrap())
        });
        println!(
            "HELD {ms} ms a request: longest turn {} ms; all of it {} ms, {shown} Yos; a Yo sent meanwhile {} ms; the \
             notification service {} ms, {read} Yos",
            times.longest.load(std::sync::atomic::Ordering::SeqCst),
            all.as_millis(),
            sent.as_millis(),
            notified.as_millis()
        );
    }
}

/// A line on which the account is signed out by another process as the first sender is looked up.
struct SignedOut(Arc<Http>, Arc<Disk>, std::sync::atomic::AtomicUsize);

impl HttpTransport for SignedOut {
    fn opened(&self, _: String, _: String, _: u16) {}

    fn request(&self, method: String, path: String, headers: Vec<yo::Header>, body: Vec<u8>) -> HttpResult {
        use std::sync::atomic::Ordering::SeqCst;
        if path == "/v1/lookup" && self.2.fetch_add(1, SeqCst) == 0 {
            self.1.db().clear().unwrap();
        } else if self.2.load(SeqCst) > 0 {
            self.2.fetch_add(usize::from(path != "/v1/lookup"), SeqCst);
        }
        plain(&self.0, &method, &path, headers, &body)
    }
}

/// Signed out while a look at the inbox asks for what it needs without the turn: what is under way ends, nothing more
/// goes for that account, and nothing of it is saved.
#[test]
fn a_sync_stops_asking_once_its_account_went_away() {
    let hub = TestHub::start();
    let a = watched(&hub);
    a.client.sync(0).unwrap();
    let strangers: Vec<Watched> = (0..12).map(|_| watched(&hub)).collect();
    strangers.iter().for_each(|stranger| yo_to(stranger, &a));
    let line = Arc::new(SignedOut(a.http.clone(), a.disk.clone(), Default::default()));
    let lock = Process::new(&a.disk);
    let client = YoClient::open_db(line.clone(), a.disk.db(), vec![7; 32], false, Some(lock)).unwrap();
    client.set_trust_roots(vec![yo_tests::trust_root().to_vec()]).unwrap();
    let went = client.sync(0);
    assert!(matches!(went, Err(yo::YoError::Closed)), "{:?}", went.map(|e| e.len()));
    let asked = line.2.load(std::sync::atomic::Ordering::SeqCst);
    assert!((1..=8).contains(&asked), "only those asked together with the first: {asked}");
    assert_eq!(a.disk.word(), None, "nothing saved");
}

/// The turn is refused before any step of a look at the inbox, once or from then on (the background time is over). The
/// app lives on, and each Yo shows in it, once: what a step saved as handed out is handed out.
#[test]
fn a_turn_refused_between_two_rounds_hides_no_yo() {
    let hub = TestHub::start();
    let (a, friend) = friends(&hub);
    let (app, turn) = refusing(&a, false);
    // What `friends` left: shown before, to the client before this one.
    app.sync(0).unwrap();
    app.acknowledge_events();
    let mut wrong = Vec::new();
    for (front, by_guest) in [(false, false), (true, false), (false, true)] {
        for long in [1, NEVER] {
            for left in 0..10 {
                let stranger = watched(&hub);
                [&friend, &stranger, &friend].into_iter().for_each(|from| yo_to(from, &a));
                let mut shown = 0;
                if by_guest {
                    let (service, turn) = refusing(&a, true);
                    turn.from(left, long);
                    _ = service.sync(0);
                } else {
                    turn.from(left, long);
                    let came = if front { app.maintenance() } else { app.sync(0) };
                    shown += came.map_or(0, |events| yos(&events));
                    turn.from(NEVER, 0);
                }
                for _ in 0..4 {
                    shown += yos(&app.sync(0).unwrap());
                }
                if shown != 3 {
                    wrong.push(format!("front {front}, guest {by_guest}, {long} from the {left}th: {shown} of 3"));
                }
            }
        }
    }
    assert!(wrong.is_empty(), "{wrong:#?}");
}

/// The notification service took Yos in; the app's next step is a Yo of its own to somebody it has to ask about, which
/// hands them out, and the turn is refused at any step of it. Whether that Yo is told as failed or not, what came shows.
#[test]
fn a_yo_sent_as_the_turn_is_refused_hides_no_yo_that_came() {
    let hub = TestHub::start();
    let (a, friend) = friends(&hub);
    let (app, turn) = refusing(&a, false);
    app.sync(0).unwrap();
    app.acknowledge_events();
    let (service, _) = refusing(&a, true);
    let (mut wrong, mut failed) = (Vec::new(), 0);
    for long in [1, NEVER] {
        for left in 0..10 {
            let (stranger, new) = (watched(&hub), watched(&hub));
            [&friend, &stranger, &friend].into_iter().for_each(|from| yo_to(from, &a));
            service.sync(0).unwrap();
            turn.from(left, long);
            let sent = app.send(SendTarget::Contact { id: new.client.user_id() }, MessageKind::Yo);
            turn.from(NEVER, 0);
            failed += usize::from(sent.is_err());
            let error = sent.as_ref().err().map(|error| format!("{error:?}"));
            let mut shown = sent.map_or(0, |events| yos(&events));
            for _ in 0..4 {
                shown += yos(&app.sync(0).unwrap());
            }
            if shown != 3 {
                wrong.push(format!("{long} from the {left}th: {shown} of 3, {error:?}"));
            }
            app.acknowledge_events();
        }
    }
    assert!(failed > 0, "the turn was refused");
    assert!(wrong.is_empty(), "{wrong:#?}");
}

/// What happens to the account at the `left`th request after the inbox was read.
struct After(Arc<Http>, std::sync::atomic::AtomicI64, Box<dyn Fn() + Send + Sync>);

impl HttpTransport for After {
    fn opened(&self, _: String, _: String, _: u16) {}

    fn request(&self, method: String, path: String, headers: Vec<yo::Header>, body: Vec<u8>) -> HttpResult {
        use std::sync::atomic::Ordering::SeqCst;
        let inbox = method == "GET" && path.starts_with("/v1/inbox");
        if !inbox && self.1.load(SeqCst) < NEVER && self.1.fetch_sub(1, SeqCst) == 0 {
            self.2();
        }
        let answer = plain(&self.0, &method, &path, headers, &body);
        if inbox && self.1.load(SeqCst) >= NEVER {
            self.1.fetch_sub(NEVER, SeqCst);
        }
        answer
    }
}

/// Signed out by another process at any request after the inbox was read in front: the app is told `Closed`, though
/// Yos came before, and shows nothing of that account.
#[test]
fn an_account_that_went_away_in_front_is_told() {
    let hub = TestHub::start();
    let (mut wrong, mut gone) = (Vec::new(), 0);
    for left in 0..8 {
        let (a, friend) = friends(&hub);
        let stranger = watched(&hub);
        yo_to(&friend, &a);
        yo_to(&stranger, &a);
        let disk = a.disk.clone();
        let clear = Box::new(move || disk.db().clear().unwrap());
        let line = Arc::new(After(a.http.clone(), (NEVER + left).into(), clear));
        let lock = Process::new(&a.disk);
        let app = YoClient::open_db(line.clone(), a.disk.db(), vec![7; 32], false, Some(lock)).unwrap();
        app.set_trust_roots(vec![yo_tests::trust_root().to_vec()]).unwrap();
        app.set_zk_params(yo_tests::zk_params()).unwrap();
        let went = app.maintenance();
        if a.disk.word().is_some() {
            continue;
        }
        gone += 1;
        if !matches!(went, Err(yo::YoError::Closed)) {
            wrong.push(format!("at the {left}th request: {:?}", went.map(|events| events.len())));
        }
    }
    assert!(gone > 1, "{gone}");
    assert!(wrong.is_empty(), "{wrong:#?}");
}

/// This device is removed from its account after the inbox was read in front, while the app works on what came: the app
/// is told `Replaced`, though Yos came before.
#[test]
fn a_device_replaced_in_front_is_told() {
    let hub = TestHub::start();
    let (mut wrong, mut told) = (Vec::new(), 0);
    let signed = ["/v1/storage", "/v1/access-key", "/v1/prekeys", "/v1/certificate", "/v1/inbox/ack"];
    for left in 0..8 {
        let (a, friend) = friends(&hub);
        let stranger = watched(&hub);
        yo_to(&friend, &a);
        yo_to(&stranger, &a);
        let http = a.http.clone();
        let out = Box::new(move || {
            // Each as often as it may be asked.
            for path in signed.into_iter().cycle().take(20) {
                http.fault(path, Fault::Answer(410));
            }
        });
        let line = Arc::new(After(a.http.clone(), (NEVER + left).into(), out));
        let lock = Process::new(&a.disk);
        let app = YoClient::open_db(line.clone(), a.disk.db(), vec![7; 32], false, Some(lock)).unwrap();
        app.set_trust_roots(vec![yo_tests::trust_root().to_vec()]).unwrap();
        app.set_zk_params(yo_tests::zk_params()).unwrap();
        let went = app.maintenance();
        let faults = a.http.faults.lock().unwrap().len();
        if faults == 0 || faults == 20 {
            continue; // not come to, or nothing signed was asked after it
        }
        told += 1;
        if !matches!(went, Err(yo::YoError::Replaced)) {
            wrong.push(format!("at the {left}th request: {:?}", went.map(|events| events.len())));
        }
    }
    assert!(told > 0, "{told}");
    assert!(wrong.is_empty(), "{wrong:#?}");
}

/// A contact changed and a group made: the same rule. Who is told of what is as before.
#[test]
fn a_changed_contact_and_a_new_group_hold_no_turn_for_more_than_one_request() {
    let hub = TestHub::start();
    let a = watched(&hub);
    let others: Vec<Watched> = (0..6).map(|_| watched(&hub)).collect();
    for other in &others {
        yo_to(other, &a);
    }
    a.client.sync(0).unwrap();
    others.iter().for_each(|other| _ = a.client.accept(other.client.user_id()).unwrap());
    for _ in 0..3 {
        a.client.maintenance().unwrap();
        others.iter().for_each(|other| _ = other.client.maintenance().unwrap());
    }
    a.turns.since();
    let ids: Vec<String> = others.iter().map(|other| other.client.user_id()).collect();
    let group = a.client.create_group("G".into(), ids).unwrap().id;
    one_at_most(&a, "a new group of seven");
    for other in &others {
        other.client.maintenance().unwrap();
        assert_eq!(other.client.groups().unwrap().iter().filter(|g| g.id == group).count(), 1, "told at once");
    }
    a.turns.since();
    a.client.set_blocked(others[0].client.user_id(), true).unwrap();
    let (turns, _) = a.turns.since();
    assert!(turns.concat().iter().any(|r| r == "PUT v1/access-key"), "the hub knows the new key: {turns:?}");
    let asks = |r: &String| r.starts_with("GET") || r.ends_with("/lookup");
    assert!(turns.iter().all(|turn| turn.len() <= 1 && !turn.iter().any(asks)), "a contact: {turns:?}");
    yo_to(&others[0], &a);
    yo_to(&others[1], &a);
    assert_eq!(yos(&a.client.sync(0).unwrap()), 1, "nothing of the blocked one");
    a.client.set_blocked(others[0].client.user_id(), false).unwrap();
    one_at_most(&a, "unblocked");
}

/// The line of an app that does something else as the hub is asked about the first who is to come into a group.
struct AsAsked(Line, Mutex<Option<Box<dyn FnOnce() + Send>>>);

impl HttpTransport for AsAsked {
    fn opened(&self, _: String, _: String, _: u16) {}

    fn request(&self, method: String, path: String, headers: Vec<yo::Header>, body: Vec<u8>) -> HttpResult {
        // Out of its place first: it may ask the hub itself.
        let does = self.1.lock().unwrap().take_if(|_| path.ends_with("/group-credential"));
        if let Some(does) = does {
            does();
        }
        self.0.request(method, path, headers, body)
    }
}

/// A's app over such a line; B, in a group of A's; three more friends of A's.
struct Growing {
    a: Watched,
    line: Arc<AsAsked>,
    app: Arc<YoClient>,
    b: Watched,
    more: Vec<Watched>,
    group: String,
}

impl Growing {
    fn new(hub: &TestHub) -> Growing {
        let (a, b) = friends(hub);
        let more: Vec<Watched> = (0..3).map(|_| watched(hub)).collect();
        more.iter().for_each(|other| yo_to(other, &a));
        a.client.sync(0).unwrap();
        more.iter().for_each(|other| _ = a.client.accept(other.client.user_id()).unwrap());
        let group = a.client.create_group("G".into(), vec![b.client.user_id()]).unwrap().id;
        for _ in 0..3 {
            a.client.maintenance().unwrap();
            [&b].into_iter().chain(&more).for_each(|other| _ = other.client.maintenance().unwrap());
        }
        a.client.acknowledge_events();
        let line = Arc::new(AsAsked(Line(a.http.clone(), a.turns.clone()), Mutex::default()));
        let app = Growing::open(&a, line.clone());
        app.maintenance().unwrap();
        a.turns.since();
        Growing { a, line, app, b, more, group }
    }

    fn open(a: &Watched, line: Arc<dyn HttpTransport>) -> Arc<YoClient> {
        let lock: Arc<dyn yo::StateLock> = Arc::new(Turn(Process::new(&a.disk), a.turns.clone()));
        let app = YoClient::open_db(line, a.disk.db(), vec![7; 32], false, Some(lock)).unwrap();
        app.set_trust_roots(vec![yo_tests::trust_root().to_vec()]).unwrap();
        app.set_zk_params(yo_tests::zk_params()).unwrap();
        app
    }

    fn ids(&self) -> Vec<String> {
        self.more.iter().map(|other| other.client.user_id()).collect()
    }

    /// Adds the three, `does` done meanwhile.
    fn adds(&self, does: impl FnOnce() + Send + 'static) -> Result<yo::GroupAdded, yo::YoError> {
        *self.line.1.lock().unwrap() = Some(Box::new(does));
        let done = self.app.add_each_to_group(self.group.clone(), self.ids());
        assert!(self.line.1.lock().unwrap().is_none(), "nobody was asked about");
        done
    }

    /// The group as `client` has it: how many members, and its revision.
    fn seen(&self, client: &YoClient) -> (usize, u32) {
        let groups = client.groups().unwrap();
        groups.iter().find(|g| g.id == self.group).map_or((0, 0), |g| (g.members.len(), g.revision))
    }
}

/// While the hub is asked about who is to come into a group, a Yo goes out and one comes in; then all come in with one
/// change, and each is told.
#[test]
fn a_yo_goes_out_and_comes_in_while_several_are_added() {
    in_time(|at| {
        let hub = TestHub::start();
        let g = Growing::new(&hub);
        *at.lock().unwrap() = "a Yo while the add waits".into();
        let (app, b, me) = (g.app.clone(), g.b.client.clone(), g.a.client.user_id());
        let done = g.adds(move || {
            app.send(SendTarget::Contact { id: b.user_id() }, MessageKind::Yo).unwrap();
            assert_eq!(yos(&b.sync(0).unwrap()), 1, "it went out");
            b.send(SendTarget::Contact { id: me }, MessageKind::Yo).unwrap();
            assert_eq!(yos(&app.sync(0).unwrap()), 1, "one came in");
        });
        let done = done.unwrap();
        assert_eq!((done.added, done.left_out.len()), (g.ids(), 0));
        assert_eq!(g.seen(&g.app), (5, 2), "one change");
        one_at_most(&g.a, "several added");
        for other in &g.more {
            other.client.maintenance().unwrap();
            assert_eq!(g.seen(&other.client).0, 5, "told");
        }
    });
}

/// What may happen to the group, or to the app, while the hub is asked about who is to come in.
#[test]
fn whatever_happens_while_several_are_added_the_group_is_right() {
    in_time(|at| {
        let hub = TestHub::start();
        let here = |what: &str| *at.lock().unwrap() = what.to_owned();

        here("another member renames it");
        let g = Growing::new(&hub);
        let (b, group) = (g.b.client.clone(), g.group.clone());
        let done = g.adds(move || _ = b.rename_group(group, "H".into()).unwrap()).unwrap();
        assert_eq!((done.added, g.seen(&g.app)), (g.ids(), (5, 3)));
        assert_eq!(g.app.groups().unwrap()[0].name, "H", "theirs holds");

        here("another member adds one of them");
        let g = Growing::new(&hub);
        let (b, group, first) = (g.b.client.clone(), g.group.clone(), g.ids()[..1].to_vec());
        g.adds(move || _ = b.add_to_group(group, first).unwrap()).unwrap();
        assert_eq!(g.seen(&g.app), (5, 3), "nobody twice");

        here("added once more meanwhile");
        let g = Growing::new(&hub);
        let (app, group, two) = (g.app.clone(), g.group.clone(), g.ids()[..2].to_vec());
        g.adds(move || assert_eq!(app.add_each_to_group(group, two.clone()).unwrap().added, two)).unwrap();
        assert_eq!(g.seen(&g.app), (5, 3), "nobody twice");

        here("left meanwhile");
        let g = Growing::new(&hub);
        let (app, group) = (g.app.clone(), g.group.clone());
        assert!(g.adds(move || _ = app.leave_group(group).unwrap()).is_err());
        g.b.client.maintenance().unwrap();
        assert_eq!(g.seen(&g.b.client).0, 1, "nobody came in");

        here("closed meanwhile");
        let g = Growing::new(&hub);
        let app = g.app.clone();
        assert!(matches!(g.adds(move || app.close()), Err(yo::YoError::Closed)));
        let again = Growing::open(&g.a, Arc::new(Line(g.a.http.clone(), g.a.turns.clone())));
        again.maintenance().unwrap();
        assert_eq!(g.seen(&again), (2, 1), "nobody came in");
        assert_eq!(again.add_each_to_group(g.group.clone(), g.ids()).unwrap().added, g.ids(), "asked again they do");
        assert_eq!(g.seen(&again), (5, 2));
    });
}

/// The line of an app whose first lookup gets no answer; the app does something else while it waits for one.
struct NoLookup(Line, Mutex<Option<Box<dyn FnOnce() + Send>>>);

impl HttpTransport for NoLookup {
    fn opened(&self, _: String, _: String, _: u16) {}

    fn request(&self, method: String, path: String, headers: Vec<yo::Header>, body: Vec<u8>) -> HttpResult {
        // Out of its place first: it may ask the hub itself.
        let does = self.1.lock().unwrap().take_if(|_| path.starts_with("/v1/lookup"));
        if let Some(does) = does {
            does();
            return HttpResult { status: 0, body: Vec::new(), error: Some("no answer".into()), headers: Vec::new() };
        }
        self.0.request(method, path, headers, body)
    }
}

/// A page with the safety code open asks the hub again and again, also one that does not answer: a Yo goes out
/// meanwhile, and the code is the one known here.
#[test]
fn a_yo_goes_out_while_a_safety_code_is_looked_up() {
    in_time(|at| {
        let hub = TestHub::start();
        let (a, b) = friends(&hub);
        let known = a.client.safety_number(b.client.user_id()).unwrap();
        a.client.acknowledge_events();
        let line = Arc::new(NoLookup(Line(a.http.clone(), a.turns.clone()), Mutex::default()));
        let app = Growing::open(&a, line.clone());
        app.maintenance().unwrap();
        *at.lock().unwrap() = "a Yo while the lookup waits".into();
        let (sends, to) = (app.clone(), b.client.clone());
        *line.1.lock().unwrap() = Some(Box::new(move || {
            sends.send(SendTarget::Contact { id: to.user_id() }, MessageKind::Yo).unwrap();
            assert_eq!(yos(&to.sync(0).unwrap()), 1, "it went out");
        }));
        assert_eq!(app.safety_number(b.client.user_id()).unwrap(), known);
        assert!(line.1.lock().unwrap().is_none(), "nothing was looked up");
    });
}

/// Whichever answer is lost while a group is made or a contact changed: asked again there is one group, and the change
/// holds.
#[test]
fn an_answer_lost_in_a_changed_contact_or_a_new_group_is_made_up_for() {
    let hub = TestHub::start();
    let (a, b) = friends(&hub);
    let patterns = ["/v1/groups", "/v1/group", "/v1/lookup", "/v1/storage", "/v1/access-key", "/v1/envelopes", "/v1/"];
    for (n, pattern) in patterns.into_iter().enumerate() {
        for fault in [Fault::LoseAnswer, Fault::Answer(500)] {
            let name = format!("G{n}{}", matches!(fault, Fault::LoseAnswer));
            a.http.fault(pattern, fault);
            let made = a.client.create_group(name.clone(), vec![b.client.user_id()]);
            a.http.faults.lock().unwrap().clear();
            if made.is_err() {
                a.client.create_group(name.clone(), vec![b.client.user_id()]).unwrap();
            }
            for _ in 0..2 {
                a.client.maintenance().unwrap();
                b.client.maintenance().unwrap();
            }
            for who in [&a, &b] {
                let named = who.client.groups().unwrap().iter().filter(|g| g.name == name).count();
                assert_eq!(named, 1, "{pattern} {name}");
            }
        }
        for fault in [Fault::LoseAnswer, Fault::Answer(500)] {
            a.http.fault(pattern, fault);
            a.client.set_blocked(b.client.user_id(), true).unwrap();
            a.http.faults.lock().unwrap().clear();
            a.client.maintenance().unwrap();
            yo_to(&b, &a);
            assert_eq!(yos(&a.client.sync(0).unwrap()), 0, "{pattern}: blocked");
            a.client.set_blocked(b.client.user_id(), false).unwrap();
            for _ in 0..2 {
                a.client.maintenance().unwrap();
                b.client.maintenance().unwrap();
            }
        }
    }
}

/// A line that fails at once for what `cut` says, as a phone offline, or a hub that takes no storage now.
struct Cut {
    http: Arc<Http>,
    cut: Mutex<Option<&'static str>>,
    failed: std::sync::atomic::AtomicUsize,
}

impl HttpTransport for Cut {
    fn opened(&self, _: String, _: String, _: u16) {}

    fn request(&self, method: String, path: String, headers: Vec<yo::Header>, body: Vec<u8>) -> HttpResult {
        if self.cut.lock().unwrap().is_some_and(|cut| path.contains(cut)) {
            let failed = self.failed.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
            assert!(failed < 200, "asked {failed} times in one call: {method} {path}");
            return HttpResult { status: 0, body: Vec::new(), error: Some("offline".into()), headers: Vec::new() };
        }
        plain(&self.http, &method, &path, headers, &body)
    }
}

/// Offline, or with the storage out of reach, a changed contact and a new group come to an end: what does not go now goes
/// with a later sync. The change holds at once here.
#[test]
fn a_changed_contact_and_a_new_group_offline_come_to_an_end() {
    in_time(|at| {
        use std::sync::atomic::Ordering::SeqCst;
        let hub = TestHub::start();
        for cut in ["/v1/", "/v1/storage", "/v1/storage/pages", "/v1/inbox/"] {
            for group in [false, true] {
                *at.lock().unwrap() = format!("{cut}, group {group}");
                let (a, b) = friends(&hub);
                let c = watched(&hub);
                yo_to(&c, &a);
                assert_eq!(yos(&a.client.sync(0).unwrap()), 1);
                a.client.accept(c.client.user_id()).unwrap();
                a.client.maintenance().unwrap();
                a.client.acknowledge_events();
                let line = Arc::new(Cut { http: a.http.clone(), cut: Mutex::new(Some(cut)), failed: 0.into() });
                let lock: Arc<dyn yo::StateLock> = Process::new(&a.disk);
                let app = YoClient::open_db(line.clone(), a.disk.db(), vec![7; 32], false, Some(lock)).unwrap();
                app.set_trust_roots(vec![yo_tests::trust_root().to_vec()]).unwrap();
                app.set_zk_params(yo_tests::zk_params()).unwrap();
                _ = app.set_blocked(c.client.user_id(), true);
                if group {
                    _ = app.create_group("N".into(), vec![b.client.user_id()]);
                }
                println!("{cut}, group {group}: {} requests failed", line.failed.load(SeqCst));
                *line.cut.lock().unwrap() = None;
                yo_to(&b, &a);
                let mut shown = 0;
                for _ in 0..4 {
                    shown += yos(&app.maintenance().unwrap());
                    app.acknowledge_events();
                    b.client.maintenance().unwrap();
                }
                assert_eq!(shown, 1, "{cut}, group {group}: b's Yo");
                assert_eq!(app.waiting(), 0, "{cut}, group {group}");
                yo_to(&b, &a);
                assert_eq!(yos(&app.sync(0).unwrap()), 1, "{cut}, group {group}: b has the new key");
            }
        }
    });
}

/// Another device of `a`'s account, both settled.
fn second_device(a: &Watched) -> (Arc<YoClient>, Arc<Disk>) {
    let line = || Arc::new(Slow(a.http.clone(), 0));
    let request = yo::link_start(line()).unwrap();
    a.client.link_approve(yo::link_offer(request.text.clone()).unwrap()).unwrap();
    let linked = yo::link_wait(line(), request, 5).unwrap().expect("the bundle");
    let (name, secret, storage) = (linked.username, Some(linked.account_secret), linked.legacy_storage_key);
    let theirs = Disk::new();
    let (db, key, token) = (theirs.db(), vec![7; 32], String::new());
    let other =
        YoClient::register_username_db(line(), db, key, None, name, secret, storage, None, None, 0, token, None)
            .unwrap();
    other.set_trust_roots(vec![yo_tests::trust_root().to_vec()]).unwrap();
    other.set_zk_params(yo_tests::zk_params()).unwrap();
    for _ in 0..3 {
        a.client.maintenance().unwrap();
        other.maintenance().unwrap();
    }
    a.client.acknowledge_events();
    other.acknowledge_events();
    other.take_seen().unwrap();
    (other, theirs)
}

/// Each delivery tries to take the turn while it is on its way, as the notification service does; or the process ends
/// with it, before the hub has it or after.
struct Telling {
    http: Arc<Http>,
    disk: Arc<Disk>,
    free: Mutex<Vec<bool>>,
    dies: Mutex<Option<bool>>,
}

impl HttpTransport for Telling {
    fn opened(&self, _: String, _: String, _: u16) {}

    fn request(&self, method: String, path: String, headers: Vec<yo::Header>, body: Vec<u8>) -> HttpResult {
        let none = || HttpResult { status: 0, body: Vec::new(), error: Some("dead".into()), headers: Vec::new() };
        if self.disk.is_frozen() {
            return none();
        }
        if method == "POST" && path.starts_with("/v1/inbox/") && path != oyip::net::api::INBOX_ACK {
            if let Some(arrives) = self.dies.lock().unwrap().take() {
                if arrives {
                    plain(&self.http, &method, &path, headers, &body);
                }
                self.disk.freeze();
                return none();
            }
            let other = Process::new(&self.disk);
            let free = other.hold_within(std::time::Duration::from_millis(300));
            if free {
                other.release();
            }
            self.free.lock().unwrap().push(free);
        }
        plain(&self.http, &method, &path, headers, &body)
    }
}

fn telling(disk: &Arc<Disk>, http: &Arc<Http>) -> (Arc<YoClient>, Arc<Telling>) {
    let line =
        Arc::new(Telling { http: http.clone(), disk: disk.clone(), free: Mutex::default(), dies: Mutex::default() });
    let lock: Arc<dyn yo::StateLock> = Process::new(disk);
    let client = YoClient::open_db(line.clone(), disk.db(), vec![7; 32], false, Some(lock)).unwrap();
    client.set_trust_roots(vec![yo_tests::trust_root().to_vec()]).unwrap();
    client.set_zk_params(yo_tests::zk_params()).unwrap();
    (client, line)
}

/// What was shown is told to the account's other devices without the turn: on a slow network the notification service
/// waited for it, and iOS may suspend the app in a long turn. Told once.
#[test]
fn what_was_shown_is_told_without_the_turn() {
    let hub = linking();
    let (a, b) = friends(&hub);
    let (other, _theirs) = second_device(&a);
    let (app, line) = telling(&a.disk, &a.http);
    app.sync(0).unwrap();
    app.acknowledge_events();
    yo_to(&b, &a);
    assert_eq!(yos(&app.sync(0).unwrap()), 1);
    app.acknowledge_events();
    line.free.lock().unwrap().clear();
    app.mark_seen(vec![b.client.user_id()]).unwrap();
    let free = std::mem::take(&mut *line.free.lock().unwrap());
    assert_eq!(free, [true], "another process has the turn while it is on its way");
    assert_eq!(app.waiting(), 0);
    assert_eq!(yos(&other.sync(0).unwrap()), 1);
    let told = other.take_seen().unwrap();
    assert_eq!(told.iter().map(|t| t.thread.clone()).collect::<Vec<_>>(), [b.client.user_id()]);
    app.mark_seen(vec![b.client.user_id()]).unwrap();
    assert!(line.free.lock().unwrap().is_empty(), "told already");
    assert_eq!(yos(&app.sync(0).unwrap()), 0);
}

/// The process ends between the turn and the hub, or with the hub's answer on its way: the next one tells it, the other
/// device hears it once, and no Yo is lost or shown twice.
#[test]
fn a_process_that_ends_as_it_tells_what_was_shown_tells_it_when_it_runs_again() {
    let hub = linking();
    let (a, b) = friends(&hub);
    let (other, _theirs) = second_device(&a);
    // Closed: only the process that ends has the database open as its files are put back.
    let Watched { disk, client, http, .. } = a;
    let me = client.user_id();
    drop(client);
    let write = || b.client.send(SendTarget::Contact { id: me.clone() }, MessageKind::Yo).unwrap();
    let (mut app, mut line) = telling(&disk, &http);
    app.sync(0).unwrap();
    app.acknowledge_events();
    for arrives in [false, true, false, true] {
        write();
        assert_eq!(yos(&app.sync(0).unwrap()), 1, "{arrives}");
        app.acknowledge_events();
        write();
        *line.dies.lock().unwrap() = Some(arrives);
        _ = app.mark_seen(vec![b.client.user_id()]);
        assert!(disk.is_frozen(), "{arrives}: it told nobody");
        drop((app, line));
        disk.thaw();
        (app, line) = telling(&disk, &http);
        assert_eq!(app.unread(), 0, "{arrives}: what was shown stays so");
        let (mut shown, mut theirs, mut told) = (0, 0, 0);
        for _ in 0..4 {
            shown += yos(&app.sync(0).unwrap());
            app.acknowledge_events();
            theirs += yos(&other.sync(0).unwrap());
            other.acknowledge_events();
            told += other.take_seen().unwrap().len();
        }
        assert_eq!((shown, theirs, told, app.waiting()), (1, 2, 1, 0), "{arrives}");
        app.mark_seen(vec![b.client.user_id()]).unwrap();
        other.sync(0).unwrap();
        other.take_seen().unwrap();
    }
}

/// A Yo waits for a friend who has a new phone by now: the delivery reads the inbox. What it read shows, once, wherever
/// the turn is refused and whether the app lives on or starts anew.
#[test]
fn a_yo_read_as_what_was_shown_is_told_is_not_hidden() {
    in_time(|at| {
        let hub = linking();
        let (a, mut b) = friends(&hub);
        let _other = second_device(&a); // it and its files
        let (mut app, _, mut turn) = troubled(&a, false);
        app.sync(0).unwrap();
        app.acknowledge_events();
        let (mut wrong, mut read) = (Vec::new(), 0);
        for anew in [false, true] {
            for long in [1, NEVER] {
                // One delivery takes the turn for each round: past the last of them, too.
                for left in 0..24 {
                    let case = format!("anew {anew}, {long} from the {left}th");
                    *at.lock().unwrap() = case.clone();
                    yo_to(&b, &a);
                    assert_eq!(yos(&app.sync(0).unwrap()), 1, "{case}: before");
                    app.acknowledge_events();
                    let old = b.client.user_id();
                    let phone = b.client.device_key();
                    // The friend's own delivery fails, not the one beside it to this account's other device.
                    let to = oyip::net::api::deliver_path(&yo_tests::user_id(&old));
                    a.http.fault(&to, Fault::Answer(500));
                    _ = app.send(SendTarget::Contact { id: old.clone() }, MessageKind::Yo);
                    a.http.faults.lock().unwrap().clear();
                    assert_eq!(app.waiting(), 1, "{case}: it waits");
                    yo_to(&b, &a);
                    b = account(&hub, &Disk::new(), b.client.username().unwrap(), Some(b.client.account_secret()));
                    // In the old phone's place, not beside it.
                    b.client.remove_device_by_key(phone).unwrap();
                    turn.from(left, long);
                    _ = app.mark_seen(vec![old]);
                    turn.from(NEVER, 0);
                    if anew {
                        (app, _, turn) = troubled(&a, false);
                    }
                    let mut shown = yos(&app.saved_events().unwrap());
                    read += shown;
                    for _ in 0..4 {
                        shown += yos(&app.sync(0).unwrap());
                    }
                    app.acknowledge_events();
                    if shown != 1 {
                        wrong.push(format!("{case}: {shown} of 1"));
                    }
                    b.client.maintenance().unwrap();
                }
            }
        }
        assert!(wrong.is_empty(), "{wrong:#?}");
        assert!(read > 0, "no delivery read the inbox");
        println!("read by the delivery: {read} of 96");
    });
}

/// The one-time step into the vault and its upkeep ask the hub about ten things: none of them under a turn with another
/// one, in the dry run and with the old path off. On a slow network all of it was one turn.
#[test]
fn making_the_vault_holds_no_turn_for_more_than_one_request() {
    for enforced in [false, true] {
        let mut config = oy_hub::config::Config::for_tests();
        config.yo_mut().vault = true;
        config.yo_mut().vault_enforce = enforced;
        yo::set_vault_scope("127.0.0.1".into(), "yo".into()).unwrap();
        let hub = TestHub::start_with(config, "127.0.0.1:0");
        let (a, b) = friends(&hub);
        a.client.set_vault_mode(yo::vault_mode(Arc::new(Slow(a.http.clone(), 0))).unwrap()).unwrap();
        a.turns.since();
        let key = yo_tests::backup::recovery_key([8; 16]);
        assert!(matches!(a.client.migrate_to_vault(Some(key)).unwrap(), yo::YoMigrated::Made { .. }));
        let (turns, outside) = a.turns.since();
        let told = |requests: &[String]| requests.iter().filter(|r| r.contains("vault/report")).count();
        println!("VAULT enforced {enforced}: {} turns {turns:?}, outside {outside:?}", turns.len());
        assert!(turns.iter().all(|requests| requests.len() <= 1), "enforced {enforced}: {turns:?}");
        assert_eq!(told(&turns.concat()) + told(&outside), 1, "the operator hears of it once");
        a.client.keychain_door_saved().unwrap();
        a.turns.since();
        a.client.vault_sync().unwrap();
        one_at_most(&a, "keeping up with the vault");
        yo_to(&b, &a);
        assert_eq!(yos(&a.client.sync(0).unwrap()), 1);
    }
}

/// Making the vault with something wrong at its first place, its second, and so on: the next start ends it, the
/// keychain door handed out opens the account on a new phone, and the Yos before and after it come, once.
#[test]
fn a_vault_made_with_a_failure_anywhere_opens_and_hides_no_yo() {
    let hub = vaulted();
    let (mut wrong, mut most) = (Vec::new(), 0);
    for how in [Wrong::Once, Wrong::On, Wrong::Unanswered, Wrong::Dies, Wrong::DiesAfter] {
        for left in 0.. {
            let (a, friend) = friends(&hub);
            let Watched { disk, client, http, .. } = a;
            let me = client.user_id();
            drop(client);
            let (mut app, places) = everywhere(&disk, &http, false, true);
            app.sync(0).unwrap();
            app.acknowledge_events();
            app.set_vault_mode(yo::YoVaultMode::Enforced).unwrap();
            let write = || friend.client.send(SendTarget::Contact { id: me.clone() }, MessageKind::Yo).unwrap();
            write();
            places.wrong_at(left, how);
            let first = match app.migrate_to_vault(None) {
                Ok(yo::YoMigrated::Made { keychain }) => Some(keychain),
                _ => None,
            };
            let at = places.over();
            let case = format!("{how:?} at the {left}th, {at:?}, made {}", first.is_some());
            let died = disk.is_frozen();
            drop(app);
            if died {
                disk.thaw();
            }
            app = everywhere(&disk, &http, false, true).0;
            match app.migrate_to_vault(None) {
                Ok(yo::YoMigrated::Made { keychain }) => {
                    if !died && first.is_some_and(|first| first != keychain) {
                        wrong.push(format!("{case}: another door handed out"));
                    }
                    write();
                    let line = Arc::new(Slow(http.clone(), 0));
                    let door = yo::YoDoorSecret::Keychain { secret: keychain };
                    app.keychain_door_saved().unwrap();
                    app.vault_sync().unwrap();
                    let mut shown = 0;
                    for _ in 0..3 {
                        shown += yos(&app.sync(0).unwrap());
                        app.acknowledge_events();
                    }
                    if shown != 2 {
                        wrong.push(format!("{case}: {shown} of 2 Yos"));
                    }
                    if let Err(error) = YoClient::register_through_door_db(
                        line,
                        Disk::new().db(),
                        vec![7; 32],
                        None,
                        door,
                        0,
                        "".into(),
                    ) {
                        wrong.push(format!("{case}: the door does not open: {error:?}"));
                    }
                    if !matches!(app.migrate_to_vault(None), Ok(yo::YoMigrated::Done)) {
                        wrong.push(format!("{case}: not done"));
                    }
                }
                other => wrong.push(format!("{case}: the next start: {other:?}")),
            }
            most = most.max(left);
            if at.is_none() {
                break;
            }
            assert!(left < 200, "{case}: no end");
        }
    }
    println!("VAULT made: {most} places, {} wrong", wrong.len());
    assert!(most > 5);
    assert!(wrong.is_empty(), "{wrong:#?}");
}

/// The app and the notification service at work while the vault is made, and the app twice at it, Yos coming in all the
/// while: one vault, one keychain door, which opens it, and every Yo once.
#[test]
fn a_vault_made_beside_other_processes_is_one_and_hides_no_yo() {
    for enforced in [true, false] {
        let hub = vaulting(enforced);
        let mode = || if enforced { yo::YoVaultMode::Enforced } else { yo::YoVaultMode::DryRun };
        for round in 0..15 {
            let (a, friend) = friends(&hub);
            let me = a.client.user_id();
            a.client.acknowledge_events();
            let (twin, _) = everywhere(&a.disk, &a.http, false, true);
            let (service, _) = everywhere(&a.disk, &a.http, true, true);
            a.client.set_vault_mode(mode()).unwrap();
            twin.set_vault_mode(mode()).unwrap();
            let made = |app: &YoClient| match app.migrate_to_vault(None) {
                Ok(yo::YoMigrated::Made { keychain }) => Some(keychain),
                _ => None,
            };
            let mut came = Vec::new();
            let doors = std::thread::scope(|all| {
                all.spawn(|| (0..6).for_each(|_| drop(service.sync(0))));
                all.spawn(|| {
                    for _ in 0..5 {
                        friend.client.send(SendTarget::Contact { id: me.clone() }, MessageKind::Yo).unwrap();
                    }
                });
                let other = all.spawn(|| made(&twin));
                [made(&a.client), other.join().unwrap()]
            });
            let case = format!("enforced {enforced}, round {round}, made {:?}", doors.each_ref().map(Option::is_some));
            drop((twin, service));
            let yo::YoMigrated::Made { keychain } = a.client.migrate_to_vault(None).unwrap() else {
                panic!("{case}: no vault")
            };
            assert!(doors.iter().flatten().all(|door| *door == keychain), "{case}: two doors");
            a.client.keychain_door_saved().unwrap();
            a.client.vault_sync().unwrap();
            for _ in 0..3 {
                came.extend(known(&a.client.sync(0).unwrap()));
                a.client.acknowledge_events();
            }
            let all = came.len();
            came.sort();
            came.dedup();
            assert_eq!((came.len(), all), (5, 5), "{case}: the Yos");
            let door = yo::YoDoorSecret::Keychain { secret: keychain };
            let line = Arc::new(Slow(a.http.clone(), 0));
            let phone =
                YoClient::register_through_door_db(line, Disk::new().db(), vec![7; 32], None, door, 0, "".into());
            assert!(phone.is_ok(), "{case}: the door does not open: {:?}", phone.err());
            assert!(matches!(a.client.migrate_to_vault(None).unwrap(), yo::YoMigrated::Done), "{case}");
        }
    }
}

/// Both devices of an account from before the vault update at once: one makes it, the other is let in; the keychain door
/// opens it, and a Yo comes to both, once.
#[test]
fn two_devices_at_the_vault_at_once_end_up_in_one() {
    let hub = vaulting(false);
    for round in 0..12 {
        let case = format!("round {round}");
        let (a, friend) = friends(&hub);
        let (b, _theirs) = sibling(&a);
        for app in [&*a.client, &*b] {
            app.sync(0).unwrap();
            app.acknowledge_events();
            app.set_vault_mode(yo::YoVaultMode::DryRun).unwrap();
        }
        yo_to(&friend, &a);
        std::thread::scope(|all| {
            all.spawn(|| a.client.migrate_to_vault(None));
            b.migrate_to_vault(None)
        })
        .unwrap();
        let (mut doors, mut shown) = (Vec::new(), [0, 0]);
        for _ in 0..4 {
            for (app, shown) in [&*a.client, &*b].into_iter().zip(&mut shown) {
                if let yo::YoMigrated::Made { keychain } = app.migrate_to_vault(None).unwrap() {
                    app.keychain_door_saved().unwrap();
                    doors.push(keychain);
                }
                app.vault_sync().unwrap();
                *shown += yos(&app.sync(0).unwrap());
                app.acknowledge_events();
            }
        }
        assert_eq!(doors.len(), 1, "{case}: one made it");
        assert!(a.client.has_vault() && b.has_vault(), "{case}: both hold it");
        assert_eq!(shown, [1, 1], "{case}: the Yo");
        let door = yo::YoDoorSecret::Keychain { secret: doors.remove(0) };
        let line = Arc::new(Slow(a.http.clone(), 0));
        let phone = YoClient::register_through_door_db(line, Disk::new().db(), vec![7; 32], None, door, 0, "".into());
        assert!(phone.is_ok(), "{case}: the door does not open: {:?}", phone.err());
    }
}

/// A turn refused at once is tried again for a moment, in the middle of a delivery too: the Yo goes, once, and the call
/// does not end with it waiting.
#[test]
fn a_turn_refused_for_a_moment_holds_up_no_yo_and_sends_none_twice() {
    let hub = TestHub::start();
    let (a, b) = friends(&hub);
    let (app, _, turn) = troubled(&a, false);
    app.sync(0).unwrap();
    app.acknowledge_events();
    let path = oyip::net::api::deliver_path(&yo_tests::user_id(&b.client.user_id()));
    for long in 1..=3 {
        for left in 0..6 {
            let went = || a.http.sent.lock().unwrap().iter().filter(|(_, to, _)| *to == path).count();
            let before = went();
            turn.from(left, long);
            app.send(SendTarget::Contact { id: b.client.user_id() }, MessageKind::Yo).unwrap();
            turn.from(NEVER, 0);
            assert_eq!((went() - before, app.waiting()), (1, 0), "{long} from the {left}th");
            assert_eq!(yos(&b.client.sync(0).unwrap()), 1, "{long} from the {left}th");
        }
    }
}

/// A line that stops for good at one of its requests, before the hub has it or before its answer is given, and says so:
/// there its process is ended.
struct EndsAt {
    http: Arc<Http>,
    left: Mutex<usize>,
    heard: bool,
}

impl HttpTransport for EndsAt {
    fn opened(&self, _: String, _: String, _: u16) {}

    fn request(&self, method: String, path: String, headers: Vec<yo::Header>, body: Vec<u8>) -> HttpResult {
        let ends = {
            let mut left = self.left.lock().unwrap();
            *left = left.wrapping_sub(1);
            *left == usize::MAX
        };
        let stop = || {
            println!("\nENDS {method} {}", &path[..path.len().min(24)]);
            loop {
                std::thread::park();
            }
        };
        if ends && !self.heard {
            stop();
        }
        let answer = plain(&self.http, &method, &path, headers, &body);
        if ends {
            stop();
        }
        answer
    }
}

/// A Yo whose process is killed at any request of its call is there once: from the first request to a friend on it is
/// saved, and the app that starts next, which sends the number it kept again, sends no second one.
#[test]
fn a_yo_whose_process_is_killed_in_its_call_goes_once() {
    use std::io::BufRead;
    const NAME: &str = "turns::a_yo_whose_process_is_killed_in_its_call_goes_once";
    let open = |line: Arc<dyn HttpTransport>, db: Arc<yo::StateDb>| {
        let app = YoClient::open_db(line, db, vec![7; 32], false, None).unwrap();
        app.set_trust_roots(vec![yo_tests::trust_root().to_vec()]).unwrap();
        app.set_zk_params(yo_tests::zk_params()).unwrap();
        app
    };
    let send = |app: &Arc<YoClient>, to: &str| {
        let kept = yo::YoUndelivered::new(None, app.user_id(), Arc::new(Paper), 0);
        kept.send_numbered(SendTarget::Contact { id: to.into() }, MessageKind::Yo, "tap".into(), app.clone())
    };
    // The process that is killed: this test again.
    if let Ok(how) = std::env::var("YO_KILLED_IN_CALL") {
        let how: Vec<&str> = how.split('\n').collect();
        let line = EndsAt {
            http: Http::new(how[1].into()),
            left: Mutex::new(how[3].parse().unwrap()),
            heard: how[4] == "true",
        };
        let app = open(Arc::new(line), Disk::open_at(how[0]));
        let went = send(&app, how[2]);
        println!("\nBACK {}", went.is_ok());
        return;
    }
    let hub = TestHub::start();
    for stranger in [false, true] {
        let mut killed = 0;
        for at in 0.. {
            let mut over = false;
            for heard in [false, true] {
                let (a, b) = if stranger { (watched(&hub), watched(&hub)) } else { friends(&hub) };
                // Added by name: known from then on, without a session.
                let to = b.client.user_id();
                if stranger {
                    a.client.maintenance().unwrap();
                }
                let (path, disk) = (a.disk.path(), a.disk.clone());
                drop(a);
                let how = [path, hub.url(), to.clone(), at.to_string(), heard.to_string()].join("\n");
                let mut process = std::process::Command::new(std::env::current_exe().unwrap())
                    .args(["--exact", NAME, "--nocapture", "--test-threads", "1"])
                    .env("YO_KILLED_IN_CALL", how)
                    .stdout(std::process::Stdio::piped())
                    .spawn()
                    .unwrap();
                let lines = std::io::BufReader::new(process.stdout.take().unwrap()).lines();
                let said = lines.map_while(Result::ok).find(|l| l.starts_with("ENDS") || l.starts_with("BACK"));
                process.kill().unwrap();
                process.wait().unwrap();
                let said = said.expect("neither at a request nor back");
                let case = format!("stranger {stranger}, at the {at}th, heard {heard}: {said}");
                over |= said.starts_with("BACK");
                let app = open(Arc::new(Slow(Http::new(hub.url()), 0)), disk.db());
                let saved = app.waiting() > 0;
                println!("KILLED {case}; saved {saved}");
                assert!(saved || stranger || over, "{case}: not saved");
                killed += usize::from(!over);
                // As the app that starts next: what it kept under its number, then all that waits.
                _ = send(&app, &to).unwrap();
                app.deliver().unwrap();
                app.maintenance().unwrap();
                let got: usize = (0..3).map(|_| yos(&b.client.sync(0).unwrap())).sum();
                assert_eq!((got, app.waiting()), (1, 0), "{case}");
            }
            if over {
                break;
            }
        }
        assert!(killed > 0, "stranger {stranger}");
    }
}
