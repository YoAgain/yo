//! A machine that only ever runs `yo send`: once an hour it reads its inbox before it sends, so a friend who could not
//! read its Yos gets them again. What else came waits for `yo sync`, and nothing of it holds up the Yo.

mod common;

use common::*;
use serde_json::{json, Value};
use std::io::{Read, Write};
use std::net::{Shutdown, TcpListener, TcpStream};
use std::sync::atomic::{AtomicU64, AtomicUsize, Ordering::SeqCst};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use yo_core::{Client, Connections, Content, Event};

/// How the core names a session among its records.
const SESSIONS: &str = "s/";

/// The way to the hub: counts the requests, and may keep the hub's answers back.
struct Way {
    url: String,
    requests: AtomicUsize,
    /// Each answer is this late (ms).
    late: AtomicU64,
    /// From the next connection on, those of so long a time get no answer at all.
    hangs: Mutex<Option<(Option<Instant>, Duration)>>,
}

impl Way {
    fn to(hub: &TestHub) -> Arc<Way> {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let way = Arc::new(Way {
            url: format!("http://{}", listener.local_addr().unwrap()),
            requests: AtomicUsize::new(0),
            late: AtomicU64::new(0),
            hangs: Mutex::new(None),
        });
        let (served, hub) = (way.clone(), hub.url().trim_start_matches("http://").trim_end_matches('/').to_owned());
        std::thread::spawn(move || {
            for stream in listener.incoming().flatten() {
                let (way, hub) = (served.clone(), hub.clone());
                std::thread::spawn(move || way.carry(stream, &hub));
            }
        });
        way
    }

    fn hangs(&self) -> bool {
        let mut hangs = self.hangs.lock().unwrap();
        let Some((since, time)) = hangs.as_mut() else { return false };
        since.get_or_insert_with(Instant::now).elapsed() < *time
    }

    fn carry(&self, mut client: TcpStream, hub: &str) {
        if self.hangs() {
            std::thread::sleep(Duration::from_secs(90));
            return;
        }
        let mut hub = TcpStream::connect(hub).unwrap();
        let (mut from, mut to) = (client.try_clone().unwrap(), hub.try_clone().unwrap());
        std::thread::scope(|scope| {
            scope.spawn(move || {
                let mut bytes = [0u8; 65536];
                let mut asks = true;
                while let Ok(n @ 1..) = from.read(&mut bytes) {
                    // A request a connection at a time (HTTP/1.1): its head begins with the method.
                    asks |= bytes.starts_with(b"POST ") || bytes.starts_with(b"GET ");
                    self.requests.fetch_add(usize::from(std::mem::take(&mut asks)), SeqCst);
                    if to.write_all(&bytes[..n]).is_err() {
                        break;
                    }
                }
                let _ = to.shutdown(Shutdown::Both);
            });
            let mut bytes = [0u8; 65536];
            while let Ok(n @ 1..) = hub.read(&mut bytes) {
                std::thread::sleep(Duration::from_millis(self.late.load(SeqCst)));
                if client.write_all(&bytes[..n]).is_err() {
                    break;
                }
            }
            let _ = client.shutdown(Shutdown::Both);
        });
    }
}

struct Machine {
    yo: Yo,
    me: String,
    way: Arc<Way>,
    alice: Client,
    _hub: TestHub,
}

impl Drop for Machine {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.yo.state);
    }
}

impl Machine {
    /// An account and a friend, each with the other's key.
    fn new() -> Machine {
        let hub = TestHub::start();
        let way = Way::to(&hub);
        let mut yo = Yo::new(&hub);
        yo.hub = way.url.clone();
        let me = yo.ok(&["register", &format!("Mac{}", name_number())])["user"].as_str().unwrap().to_owned();
        let alice = someone(&hub);
        let mut machine = Machine { yo, me, way, alice, _hub: hub };
        machine.yo.ok(&["friends", "add", machine.alice.user_id()]);
        machine.yo.ok(&["send", machine.alice.user_id()]);
        assert_eq!(machine.shown().len(), 1);
        machine.alice.accept(&machine.me).unwrap();
        for _ in 0..3 {
            machine.alice.after_sync().unwrap();
            machine.yo.ok(&["sync"]);
            assert_eq!(machine.shown().len(), 0);
        }
        machine
    }

    /// The times of the Yos that came to the friend.
    fn shown(&mut self) -> Vec<u64> {
        let mut times = Vec::new();
        for _ in 0..3 {
            for event in self.alice.sync(0).unwrap() {
                if let Event::Message { sent_at_ms, content: Content::Yo, .. } = event {
                    times.push(sent_at_ms);
                }
            }
            self.alice.after_sync().unwrap();
        }
        self.alice.acknowledge_events();
        times
    }

    /// Nothing read the inbox for longer than an hour.
    fn an_hour_later(&self) {
        let _ = std::fs::write(self.yo.state.join("fetched"), "1000\n");
    }

    fn send(&self) -> Value {
        self.yo.ok(&["send", self.alice.user_id()])
    }

    /// `send` an hour later: it read the inbox.
    fn send_that_reads(&self) {
        self.an_hour_later();
        assert_eq!(self.send(), json!({ "sent": true }), "nothing of it is said");
        assert_ne!(std::fs::read_to_string(self.yo.state.join("fetched")).unwrap(), "1000\n", "it read the inbox");
    }

    /// `send`, and how many requests it made.
    fn requests(&self) -> usize {
        let before = self.way.requests.load(SeqCst);
        assert_eq!(self.send(), json!({ "sent": true }));
        self.way.requests.load(SeqCst) - before
    }

    /// The messages the next `yo sync` shows: their times.
    fn synced(&self) -> Vec<u64> {
        messages(&self.yo.ok(&["sync"]))
    }

    fn write(&mut self, n: usize) {
        let me = self.me.clone();
        for _ in 0..n {
            self.alice.send(&me, Content::Yo).unwrap();
        }
    }
}

fn messages(events: &Value) -> Vec<u64> {
    let messages = events.as_array().unwrap().iter().filter(|e| e["type"] == "message");
    messages.map(|e| e["sent_at_ms"].as_u64().unwrap()).collect()
}

/// The friend's app lost its session with this machine: its request to send again is served by the next `yo send` after
/// an hour, with no `yo sync` ever.
#[test]
fn a_friends_request_to_send_again_is_served_by_the_next_send() {
    let mut machine = Machine::new();
    let http = Http::new(machine._hub.url());
    let mut saved = machine.alice.saved();
    let all = saved.records.len();
    saved.records.retain(|key, _| !key.starts_with(SESSIONS));
    assert!(saved.records.len() < all, "it had one");
    machine.alice = Client::restore(http, &saved).unwrap();
    machine.send();
    assert_eq!(machine.shown().len(), 0, "it does not open");
    machine.an_hour_later();
    assert_eq!(machine.send(), json!({ "sent": true }));
    assert_eq!(machine.shown().len(), 2, "the one before too");
}

/// Read once an hour, before the Yo; not with the next one. `yo sync` counts, too.
#[test]
fn a_send_reads_the_inbox_once_an_hour() {
    let machine = Machine::new();
    let alone = machine.requests();
    machine.an_hour_later();
    let first = machine.requests();
    assert!(first > alone, "{first} requests, {alone} without");
    assert_eq!(machine.requests(), alone, "soon after");
    machine.an_hour_later();
    machine.yo.ok(&["sync"]);
    assert_eq!(machine.requests(), alone, "after a sync");
}

/// What came is there for the next `yo sync`: all of it, in order, once, however many sends were between.
#[test]
fn what_a_send_read_waits_for_sync_once_and_in_order() {
    let mut machine = Machine::new();
    machine.write(3);
    machine.send_that_reads();
    machine.write(2);
    machine.send_that_reads();
    machine.send();
    machine.write(1);
    let times = machine.synced();
    assert_eq!(times.len(), 6);
    assert!(times.is_sorted(), "{times:?}");
    assert_eq!(machine.synced(), [0u64; 0], "once");
}

/// A listener gives them too, and what a service is asked for (a connect), which the core keeps for nobody.
#[test]
fn a_connect_a_send_read_is_kept() {
    let mut machine = Machine::new();
    machine.yo.ok(&["bot", "on"]);
    let connect = |machine: &mut Machine, code: u8| {
        let me = machine.me.clone();
        machine.alice.connect_service(&me, [code; 32]).unwrap();
        machine.send_that_reads();
    };
    let asked = |events: &Value| events.as_array().unwrap().iter().filter(|e| e["type"] == "connect").count();
    connect(&mut machine, 7);
    let events = machine.yo.ok(&["sync"]);
    assert_eq!(asked(&events), 1, "{events}");
    assert_eq!(asked(&machine.yo.ok(&["sync"])), 0, "once");
    connect(&mut machine, 8);
    machine.write(1);
    let mut command = machine.yo.command();
    command.arg("listen");
    let (_listen, mut out) = Process::spawn_piped(command);
    let kinds: Vec<Value> = (0..3).map(|_| next_line(&mut out)["type"].clone()).collect();
    assert!(kinds.contains(&json!("connect")) && kinds.contains(&json!("message")), "{kinds:?}");
}

/// A hub that hangs, or is slow: the Yo goes, a few seconds later at most.
#[test]
fn a_hub_that_hangs_or_is_slow_holds_up_no_yo() {
    let mut machine = Machine::new();
    machine.write(2);
    *machine.way.hangs.lock().unwrap() = Some((None, Duration::from_millis(1500)));
    machine.an_hour_later();
    let begun = Instant::now();
    assert_eq!(machine.send(), json!({ "sent": true }));
    assert!(begun.elapsed() < Duration::from_secs(12), "{:?}", begun.elapsed());
    *machine.way.hangs.lock().unwrap() = None;
    assert_eq!(machine.shown().len(), 1);
    // Not tried again with each Yo.
    let begun = Instant::now();
    machine.send();
    assert!(begun.elapsed() < Duration::from_secs(3), "{:?}", begun.elapsed());
    assert_eq!(machine.shown().len(), 1);

    machine.way.late.store(700, SeqCst);
    machine.an_hour_later();
    let begun = Instant::now();
    assert_eq!(machine.send(), json!({ "sent": true }));
    assert!(begun.elapsed() < Duration::from_secs(20), "{:?}", begun.elapsed());
    machine.way.late.store(0, SeqCst);
    assert_eq!(machine.shown().len(), 1);
    assert_eq!(machine.synced().len(), 2, "nothing lost by it");
}

/// No hub at all: what `yo send` says and its exit code are those of a send that reads nothing.
#[test]
fn without_a_network_a_send_says_what_it_said() {
    let mut machine = Machine::new();
    let there = std::mem::replace(&mut machine.yo.hub, "http://127.0.0.1:9".to_owned());
    let alice = machine.alice.user_id().to_owned();
    let as_before = machine.yo.run(&["send", &alice]);
    machine.an_hour_later();
    assert_eq!(machine.yo.run(&["send", &alice]), as_before);
    machine.yo.hub = there;
    machine.yo.ok(&["sync"]);
    assert_eq!(machine.shown().len(), 2);
}

/// Nobody ever reads here: past the bound a send reads no more. What is held stays, the rest waits at the hub, and a
/// `yo sync` gives all of it. The send says so once an hour, beside its answer.
#[test]
fn a_send_holds_no_more_than_so_many() {
    let mut machine = Machine::new();
    let alice = machine.alice.user_id().to_owned();
    let send = |machine: &Machine| {
        machine.an_hour_later();
        let before = machine.way.requests.load(SeqCst);
        let mut command = machine.yo.command();
        command.args(["send", &alice]).env("YO_HELD", "3");
        let out = command.output().unwrap();
        assert!(out.status.success());
        assert_eq!(serde_json::from_slice::<Value>(&out.stdout).unwrap(), json!({ "sent": true }));
        (machine.way.requests.load(SeqCst) - before, String::from_utf8(out.stderr).unwrap())
    };
    let alone = machine.requests();
    machine.write(3);
    let (requests, said) = send(&machine);
    assert!(requests > alone && said.is_empty(), "{said}");
    machine.write(2);
    let (requests, said) = send(&machine);
    assert_eq!(requests, alone, "three are held: nothing is read");
    assert_eq!(said, "yo: 3 messages wait here unread, so yo send fetches no more: run yo sync\n");
    let again = machine.yo.command().args(["send", &alice]).env("YO_HELD", "3").output().unwrap();
    assert!(again.status.success() && again.stderr.is_empty(), "not with every Yo");
    machine.an_hour_later();
    let quiet = machine.yo.command().args(["-q", "send", &alice]).env("YO_HELD", "3").output().unwrap();
    assert!(quiet.status.success() && quiet.stderr.is_empty(), "nothing with --quiet");
    let times = machine.synced();
    assert_eq!(times.len(), 5);
    assert!(times.is_sorted());
    machine.write(1);
    let (requests, said) = send(&machine);
    assert!(requests > alone && said.is_empty(), "read again: {said}");
    assert_eq!(machine.synced().len(), 1);
}

/// A listener takes the command: it reads by itself, and the send reads nothing.
#[test]
fn a_send_a_listener_takes_reads_nothing() {
    let mut machine = Machine::new();
    let mut command = machine.yo.command();
    command.arg("listen");
    let (_listen, mut out) = Process::spawn_piped(command);
    assert_eq!(next_line(&mut out)["type"], "ready");
    std::thread::sleep(Duration::from_secs(2));
    machine.an_hour_later();
    machine.send();
    assert_eq!(std::fs::read_to_string(machine.yo.state.join("fetched")).unwrap(), "1000\n");
    machine.write(1);
    assert_eq!(next_line(&mut out)["type"], "message");
}
