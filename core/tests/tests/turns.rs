//! What goes to the hub while a step holds the turn (`StateLock`): on a slow network the other process on the state (the
//! notification service) and every other step wait as long.

use std::sync::{Arc, Mutex};
use std::thread::ThreadId;
use yo::{HttpResult, HttpTransport, MessageKind, SendTarget, YoClient, YoEvent};
use yo_tests::{random_u64, username, Disk, Fault, Http, Process, TestHub};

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
    let (http, turns, disk) = (Http::new(hub.url()), Arc::new(Turns::default()), disk.clone());
    let line = Arc::new(Line(http.clone(), turns.clone()));
    let lock: Arc<dyn yo::StateLock> = Arc::new(Turn(Process::new(&disk), turns.clone()));
    let name = username(random_u64() % 1_000_000_000);
    let (key, token) = (vec![7; 32], String::new());
    let client =
        YoClient::register_username_db(line, disk.db(), key, Some(lock), name, None, None, None, None, 0, token, None);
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
