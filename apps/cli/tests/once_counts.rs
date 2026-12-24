//! How often one `yo send` is shown to whom it goes: the hub's answer lost at each of its requests, its process ended,
//! the caller gone after it was taken, two at once; by the CLI alone, by a listener, and by `yo serve`.

mod common;

use common::*;
use serde_json::{json, Value};
use std::io::{BufRead, BufReader, Read, Write};
use std::net::{Shutdown, TcpListener, TcpStream};
use std::os::unix::net::UnixStream;
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering::SeqCst};
use std::sync::Arc;
use std::time::{Duration, Instant};
use yo_core::Client;

const QUIET: Duration = Duration::from_millis(800);
/// The requests of a command that are cut, one after the other: more than a Yo makes.
const REQUESTS: usize = 4;

/// The way to the hub, which loses one request: its answer (the hub has done what it asks), or all of it.
#[derive(Clone)]
struct Way(Arc<Cut>);

struct Cut {
    url: String,
    hub: String,
    seen: AtomicUsize,
    /// Which one from now on (0: none), and whether the hub gets it.
    at: AtomicUsize,
    done: AtomicBool,
}

impl Way {
    fn to(hub: &TestHub) -> Way {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let way = Way(Arc::new(Cut {
            url: format!("http://{}", listener.local_addr().unwrap()),
            hub: hub.url().trim_start_matches("http://").trim_end_matches('/').to_owned(),
            seen: AtomicUsize::new(0),
            at: AtomicUsize::new(0),
            done: AtomicBool::new(true),
        }));
        let served = way.clone();
        std::thread::spawn(move || {
            for stream in listener.incoming().flatten() {
                let way = served.clone();
                std::thread::spawn(move || way.carry(stream));
            }
        });
        way
    }

    fn cut(&self, at: usize, done: bool) {
        self.0.seen.store(0, SeqCst);
        self.0.done.store(done, SeqCst);
        self.0.at.store(at, SeqCst);
    }

    fn carry(&self, client: TcpStream) {
        let Ok(hub) = TcpStream::connect(&self.0.hub) else { return };
        let (mut from, mut to) = (client.try_clone().unwrap(), hub.try_clone().unwrap());
        // Whether what the client says next is a new request, and whether the answer now is lost.
        let (fresh, lost) = (Arc::new(AtomicBool::new(true)), Arc::new(AtomicBool::new(false)));
        let (way, asked, loses) = (self.clone(), fresh.clone(), lost.clone());
        std::thread::spawn(move || {
            let mut bytes = [0u8; 65536];
            while let Ok(n @ 1..) = from.read(&mut bytes) {
                if asked.swap(false, SeqCst) && way.0.seen.fetch_add(1, SeqCst) + 1 == way.0.at.load(SeqCst) {
                    if !way.0.done.load(SeqCst) {
                        break;
                    }
                    loses.store(true, SeqCst);
                }
                if to.write_all(&bytes[..n]).is_err() {
                    break;
                }
            }
            let _ = (from.shutdown(Shutdown::Both), to.shutdown(Shutdown::Both));
        });
        let (mut hub, mut client) = (hub, client);
        let mut bytes = [0u8; 65536];
        while let Ok(n @ 1..) = hub.read(&mut bytes) {
            if lost.load(SeqCst) {
                break;
            }
            fresh.store(true, SeqCst);
            if client.write_all(&bytes[..n]).is_err() {
                break;
            }
        }
        let _ = (hub.shutdown(Shutdown::Both), client.shutdown(Shutdown::Both));
    }
}

/// How a command is run.
#[derive(Clone, Copy, Debug, PartialEq)]
enum By {
    Alone,
    Listener,
    Serve,
}

struct Case {
    hub: TestHub,
    way: Way,
    yo: Yo,
    me: String,
    alice: Client,
    root: PathBuf,
}

impl Case {
    fn new() -> Case {
        let mut config = oy_hub::config::Config::for_tests();
        config.limits.requests_per_pair = 1000;
        let hub = TestHub::start_with(config, "127.0.0.1:0");
        let way = Way::to(&hub);
        let mut yo = Yo::new(&hub);
        yo.hub = way.0.url.clone();
        let root = std::env::temp_dir().join(format!("yo-once-{}", random_u64() % 1_000_000));
        yo.state = root.join("bot/account");
        std::fs::create_dir_all(root.join("bot")).unwrap();
        let name = format!("Cnt{}", random_u64() % 1_000_000);
        let me = yo.ok(&["register", &name])["user"].as_str().unwrap().to_owned();
        let mut alice = someone(&hub);
        yo.ok(&["send", alice.user_id()]);
        assert_eq!(echoed(&mut alice, &me, None, QUIET).len(), 1);
        Case { hub, way, yo, me, alice, root }
    }

    /// How many come, the first waited for however long a loaded machine takes.
    fn shown(&mut self) -> usize {
        echoed(&mut self.alice, &self.me, None, QUIET).len()
    }

    /// How many come where none may be right.
    fn shown_if_any(&mut self) -> usize {
        echoes(&mut self.alice, &self.me, None, 3 * QUIET).len()
    }

    /// What waits goes with the next command; a listener sends it by itself, and a service's host asks again.
    fn next_command(&self, by: By, id: &str) {
        match by {
            By::Alone => _ = self.yo.ok(&["sync"]),
            By::Listener => {}
            By::Serve => assert!(self.send(by, id)),
        }
    }

    fn socket(&self, by: By) -> PathBuf {
        match by {
            By::Serve => self.root.join("serve.sock"),
            _ => control_socket(&self.yo.state),
        }
    }

    /// The process that has the account, if any, ending at `step`.
    fn host(&self, by: By, step: Option<&str>) -> Option<Process> {
        let mut command = self.yo.command();
        if let Some(step) = step {
            command.env("YO_DIE_AT", step);
        }
        match by {
            By::Alone => return None,
            By::Listener => command.arg("listen"),
            By::Serve => command.arg("serve").arg(self.socket(by)).arg("--root").arg(&self.root),
        };
        let socket = (by == By::Serve).then(|| self.socket(by));
        if let Some(socket) = &socket {
            let _ = std::fs::remove_file(socket);
        }
        let (process, mut out) = Process::spawn_piped(command);
        match socket {
            None => assert_eq!(next_line(&mut out)["type"], "ready"),
            Some(socket) => {
                let begun = Instant::now();
                while UnixStream::connect(&socket).is_err() {
                    assert!(begun.elapsed() < Duration::from_secs(20), "yo serve did not start");
                    std::thread::sleep(Duration::from_millis(20));
                }
            }
        }
        std::thread::spawn(move || out.lines().for_each(drop));
        Some(process)
    }

    /// A request on the socket of a listener or of `yo serve`, not read yet.
    fn hand(&self, by: By, id: &str) -> UnixStream {
        self.hand_words(by, Some(&format!("{by:?}-{id}")), &["send", self.alice.user_id()])
    }

    fn hand_words(&self, by: By, id: Option<&str>, words: &[&str]) -> UnixStream {
        let mut request = json!({ "id": id, "command": words });
        if by == By::Serve {
            let env: serde_json::Map<String, Value> = (self.yo.command().get_envs())
                .filter_map(|(k, v)| Some((k.to_str()?.to_owned(), json!(v?.to_str()?))))
                .filter(|(k, _)| k != "YO_STATE" && k != "YO_BIN")
                .collect();
            request["state"] = json!(self.yo.state);
            request["env"] = json!(env);
        }
        let stream = UnixStream::connect(self.socket(by)).unwrap();
        writeln!(&stream, "{request}").unwrap();
        stream
    }

    /// Two Yos, each begun before the other has its answer. Whether both were taken.
    fn two_at_once(&self, by: By, round: usize) -> bool {
        if by == By::Serve {
            let two = [self.hand(by, &format!("two-{round}-a")), self.hand(by, &format!("two-{round}-b"))];
            return two.iter().all(|stream| answer(stream)["code"] == 0);
        }
        let begin = || {
            let mut command = self.yo.command();
            command.args(["send", self.alice.user_id()]).stdout(Stdio::null()).stderr(Stdio::null());
            command.spawn().unwrap()
        };
        let mut two = [begin(), begin()];
        two.iter_mut().all(|child| child.wait().unwrap().success())
    }

    /// One Yo as this way's caller sends it: `yo send`, or a service's host with an id. Whether it was taken.
    fn send(&self, by: By, id: &str) -> bool {
        match by {
            By::Serve => answer(&self.hand(by, id))["code"] == 0,
            _ => self.yo.run(&["send", self.alice.user_id()]).0 == 0,
        }
    }
}

impl Drop for Case {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.root);
    }
}

fn answer(stream: &UnixStream) -> Value {
    let mut line = String::new();
    let _ = BufReader::new(stream).read_line(&mut line);
    serde_json::from_str(&line).unwrap_or(Value::Null)
}

/// Each request of a send in turn gets no answer, once done by the hub and once never there: one Yo.
#[test]
fn a_yo_whose_answer_is_lost_is_shown_once() {
    let mut case = Case::new();
    for by in [By::Alone, By::Listener, By::Serve] {
        let host = case.host(by, None);
        for done in [true, false] {
            let mut counts = Vec::new();
            for at in 1..=REQUESTS {
                let id = format!("lost-{done}-{at}");
                case.way.cut(at, done);
                let taken = case.send(by, &id);
                let cut = case.way.0.seen.load(SeqCst) >= at;
                case.way.cut(0, true);
                case.next_command(by, &id);
                let shown = if taken { case.shown() } else { case.shown_if_any() };
                counts.push((at, cut, taken, shown));
            }
            println!("COUNT answer lost, hub has it {done}, {by:?}: (request, cut, taken, shown) {counts:?}");
            assert!(
                counts.iter().all(|(_, _, taken, shown)| *shown == 1 || !taken && *shown == 0),
                "{by:?} {counts:?}"
            );
        }
        drop(host);
    }
}

/// The process of the command itself ends, at each step, with nobody who runs it again: at most one Yo, and one as soon
/// as it was saved.
#[test]
fn a_yo_whose_own_process_ends_is_shown_once_at_most() {
    let mut case = Case::new();
    for step in ["begun", "before the save", "after the save", "the hub has it", "carried out"] {
        let mut command = case.yo.command();
        command.env("YO_DIE_AT", step).args(["send", case.alice.user_id()]).stdout(Stdio::null()).stderr(Stdio::null());
        assert!(!command.status().unwrap().success(), "{step}: not ended");
        case.next_command(By::Alone, "");
        let shown = case.shown_if_any();
        println!("COUNT own process ended at {step:?}: {shown}");
        assert_eq!(shown, usize::from(!matches!(step, "begun" | "before the save")), "{step}");
    }
    // The caller is ended while a listener has it.
    let _listener = case.host(By::Listener, None);
    for ms in [0, 2, 5, 10, 20, 50, 100] {
        let mut command = case.yo.command();
        command.args(["send", case.alice.user_id()]).stdout(Stdio::null()).stderr(Stdio::null());
        let mut child = command.spawn().unwrap();
        std::thread::sleep(Duration::from_millis(ms));
        let _ = child.kill();
        let _ = child.wait();
        let shown = case.shown_if_any();
        println!("COUNT caller ended after {ms} ms, listener goes on: {shown}");
        assert!(shown <= 1, "{ms}");
    }
}

/// The caller hangs up as soon as its request is there, and asks again under its id: once. So also when the process
/// that had it is ended and the answer to its Yo was lost besides.
#[test]
fn a_yo_taken_from_a_caller_that_hangs_up_is_shown_once() {
    let mut case = Case::new();
    for by in [By::Listener, By::Serve] {
        let host = case.host(by, None);
        for again in [0, 1, 3] {
            let id = format!("hung-{again}");
            drop(case.hand(by, &id));
            for _ in 0..again {
                assert_eq!(answer(&case.hand(by, &id))["code"], 0);
            }
            let shown = case.shown();
            println!("COUNT hung up, asked again {again} times, {by:?}: {shown}");
            assert_eq!(shown, 1, "{by:?} {again}");
        }
        drop(host);
        for at in 1..=4 {
            let id = format!("both-{at}");
            let killed = case.host(by, Some("carried out"));
            case.way.cut(at, true);
            let _ = answer(&case.hand(by, &id));
            case.way.cut(0, true);
            drop(killed);
            let next = case.host(by, None);
            let mut shown = 0;
            for _ in 0..2 {
                assert_eq!(answer(&case.hand(by, &id))["code"], 0);
                shown += case.shown_if_any();
            }
            println!("COUNT answer {at} lost and its process ended, asked again, {by:?}: {shown}");
            assert_eq!(shown, 1, "{by:?} {at}");
            drop(next);
        }
    }
}

/// Two sends are two Yos, also at the same moment; two of one id are one.
#[test]
fn two_yos_at_once_are_two_and_one_id_is_one() {
    let mut case = Case::new();
    for by in [By::Alone, By::Listener, By::Serve] {
        let host = case.host(by, None);
        for round in 0..5 {
            let sent = case.two_at_once(by, round);
            let shown = case.shown();
            println!("COUNT two at once, {by:?}: {shown}");
            assert_eq!((sent, shown), (true, 2), "{by:?}");
            if by != By::Alone {
                let two = [case.hand(by, &format!("one-{round}")), case.hand(by, &format!("one-{round}"))];
                assert!(two.iter().all(|s| answer(s)["code"] == 0));
                let shown = case.shown();
                println!("COUNT two of one id at once, {by:?}: {shown}");
                assert_eq!(shown, 1, "{by:?}");
            }
        }
        assert!(case.send(by, "after-a") && case.send(by, "after-b"));
        assert_eq!(case.shown(), 2, "one after the other, {by:?}");
        drop(host);
    }
}

/// By hand, `YO_OLD` a CLI of before the ids: it opens the account between a command and its second try, and drops the
/// ids it does not know with its save. Then two come; nothing here can keep an older CLI from it.
#[test]
#[ignore = "needs an old CLI: YO_OLD=path"]
fn an_older_cli_in_between() {
    let old = std::env::var("YO_OLD").unwrap();
    let mut case = Case::new();
    for between in [None, Some(Path::new(&old))] {
        let id = format!("old-{}", between.is_some());
        let killed = case.host(By::Listener, Some("the hub has it"));
        assert_eq!(answer(&case.hand(By::Listener, &id)), Value::Null);
        drop(killed);
        if let Some(old) = between {
            let mut command = std::process::Command::new(old);
            command.envs(case.yo.command().get_envs().filter_map(|(k, v)| Some((k, v?)))).arg("whoami");
            let out = command.output().unwrap();
            println!("old whoami: {} {}", out.status, String::from_utf8_lossy(&out.stdout).trim().len());
        }
        let next = case.host(By::Listener, None);
        println!("again: {}", answer(&case.hand(By::Listener, &id)));
        println!("COUNT an older CLI in between {}: {}", between.is_some(), case.shown());
        drop(next);
    }
    let _ = &case.hub;
}
