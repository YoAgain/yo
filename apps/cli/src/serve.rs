//! `yo serve SOCKET --root DIR`: the accounts of a node's services in one process (Oy spec 4.5, issue #37). An
//! account is opened when it is first used and closed a little after its last use: one that sleeps costs nothing here,
//! no state in memory and no thread. Oy wakes a service when mail for it is there; its host then listens here.
//!
//! One request per connection, a JSON line: `{"state": DIR, "env": {"YO_…": …}, "drain": bool, "command": [WORD…]}`
//! answered by one line `{"code", "out"}` as on a listener's control socket; or `{…, "listen": true}`, answered by
//! the listener's lines (`ready`, the events, each message with its claim id) for as long as the connection is open,
//! and `{"exit": CODE}` when the device is gone for good (3). A second listener of an account takes over from the
//! first. DIR is an account's directory inside `--root`; `env` gives its hub and pins (YO_HUB, YO_HUB_KEYS, …), never
//! anything else of the process's.

use crate::account::{self, Config, Open};
use crate::listen::{self, Listener, Out};
use crate::{Failure, GONE};
use serde_json::{json, Value};
use std::collections::{BTreeMap, HashMap};
use std::io::{BufRead, BufReader, Read, Write};
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering};
use std::sync::mpsc::{channel, sync_channel, Receiver, RecvTimeoutError, Sender};
use std::sync::{Arc, Mutex, PoisonError};
use std::time::{Duration, Instant};

pub const USAGE: &str = "usage: yo serve SOCKET --root DIR (the accounts of a node's services, Oy spec 4.5)";

/// A request line, at most.
const MAX_REQUEST: u64 = 64 * 1024;
/// Connections at once; more are told to come again.
const MAX_CONNECTIONS: usize = 1024;
/// How long an account stays open after its last use: a service woken again soon finds it ready.
const LINGER: Duration = Duration::from_secs(10);
/// How often an open account looks whether it is idle or lost.
const TICK: Duration = Duration::from_millis(200);
/// How long a request may take to arrive.
const REQUEST_TIME: Duration = Duration::from_secs(10);
/// The environment a request may give an account: the hub and its pins, as `yo` reads them (`Config::parse`).
const ENV: [&str; 7] = [
    "YO_HUB",
    "YO_HUB_KEYS",
    "YO_TRUST_ROOTS",
    "YO_ZK_PARAMS",
    "YO_OHTTP_KEYS",
    "YO_SMALL_ENVELOPES",
    "YO_RECOVERY_LOOKUPS",
];

/// What a connection asks of an account.
enum Job {
    Command(Vec<String>, UnixStream),
    Listen(UnixStream),
}

/// The open accounts, by directory: each a thread of its own while open, its jobs through this.
#[derive(Default)]
struct Table {
    open: Mutex<HashMap<PathBuf, Sender<Job>>>,
    /// When each account's maintenance ran last (spec 3: hourly): a short entry per account, kept across openings.
    maintained: Mutex<HashMap<PathBuf, Instant>>,
}

/// Why an account closed.
enum Closed {
    /// Nothing for it a while: out of the table.
    Idle,
    /// What it fetched went to nobody: dropped unsaved, to be opened again; the jobs that came meanwhile.
    Again(Vec<Job>),
    /// Its device is gone for good.
    Gone,
}

/// A request as it came.
struct Request {
    state: PathBuf,
    env: BTreeMap<String, String>,
    drain: bool,
    job: Job,
}

pub fn serve(args: &[String]) -> i32 {
    let (socket, root) = match args {
        [socket, flag, root] if flag == "--root" => (PathBuf::from(socket), PathBuf::from(root)),
        _ => return crate::print("", Err(Failure::usage(USAGE))),
    };
    let Ok(root) = root.canonicalize() else {
        return crate::print("", Err(Failure::usage(format!("{}: no such directory", root.display()))));
    };
    let _ = std::fs::remove_file(&socket);
    let listener = match UnixListener::bind(&socket) {
        Ok(listener) => listener,
        Err(error) => return crate::print("", Err(Failure::new(format!("{}: {error}", socket.display())))),
    };
    use std::os::unix::fs::PermissionsExt;
    if let Err(error) = std::fs::set_permissions(&socket, std::fs::Permissions::from_mode(0o600)) {
        return crate::print("", Err(Failure::new(format!("{}: {error}", socket.display()))));
    }
    eprintln!("yo serve: ready");
    let table = Arc::new(Table::default());
    let connections = Arc::new(AtomicUsize::new(0));
    for stream in listener.incoming().flatten() {
        if connections.fetch_add(1, Ordering::SeqCst) >= MAX_CONNECTIONS {
            connections.fetch_sub(1, Ordering::SeqCst);
            answer(&stream, Err(Failure { retryable: true, ..Failure::new("busy") }));
            continue;
        }
        let (table, root, counted) = (table.clone(), root.clone(), connections.clone());
        // No thread to be had (the tasks taken): this connection closes unanswered, nothing else goes.
        let started = std::thread::Builder::new().spawn(move || {
            match read_request(&stream, &root) {
                Ok(request) => table.hand(request),
                Err(failure) => answer(&stream, Err(failure)),
            }
            counted.fetch_sub(1, Ordering::SeqCst);
        });
        if started.is_err() {
            connections.fetch_sub(1, Ordering::SeqCst);
        }
    }
    1
}

/// One answer line on a connection.
fn answer(stream: &UnixStream, outcome: Result<Value, Failure>) {
    let line = match outcome {
        Ok(out) => json!({ "code": 0, "out": out }),
        Err(failure) => json!({ "code": failure.code, "out": failure.json() }),
    };
    let _ = (&*stream).write_all(format!("{line}\n").as_bytes());
}

/// The request line: its account's directory inside `root`, the environment it gives it, and what it asks.
fn read_request(stream: &UnixStream, root: &Path) -> Result<Request, Failure> {
    stream.set_read_timeout(Some(REQUEST_TIME)).map_err(|e| Failure::new(e.to_string()))?;
    let mut line = String::new();
    BufReader::new(stream.take(MAX_REQUEST)).read_line(&mut line).map_err(|e| Failure::new(e.to_string()))?;
    stream.set_read_timeout(None).map_err(|e| Failure::new(e.to_string()))?;
    let request: Value = serde_json::from_str(&line).map_err(|_| Failure::usage("a request: one JSON line"))?;
    parse_request(&request, root, stream)
}

fn parse_request(request: &Value, root: &Path, stream: &UnixStream) -> Result<Request, Failure> {
    let state = request["state"].as_str().ok_or_else(|| Failure::usage("state: an account's directory"))?;
    let state = inside(Path::new(state), root)?;
    let mut env = BTreeMap::new();
    for (key, value) in request["env"].as_object().into_iter().flatten() {
        let value = value.as_str().ok_or_else(|| Failure::usage("env: text values"))?;
        if !ENV.contains(&key.as_str()) {
            return Err(Failure::usage(format!("env: {key} is not given here")));
        }
        env.insert(key.clone(), value.to_owned());
    }
    let stream = stream.try_clone().map_err(|e| Failure::new(e.to_string()))?;
    let job = match (&request["command"], request["listen"] == true) {
        (Value::Null, true) => Job::Listen(stream),
        (Value::Array(words), false) => {
            let words: Option<Vec<String>> = words.iter().map(|w| w.as_str().map(str::to_owned)).collect();
            Job::Command(words.ok_or_else(|| Failure::usage("command: words"))?, stream)
        }
        _ => return Err(Failure::usage("a command, or listen")),
    };
    Ok(Request { state, env, drain: request["drain"] == true, job })
}

/// `state`, links resolved, a directory inside `root` (not `root` itself).
fn inside(state: &Path, root: &Path) -> Result<PathBuf, Failure> {
    let resolved = state.canonicalize().map_err(|_| Failure::usage("state: no such directory"))?;
    if resolved == root || !resolved.starts_with(root) || !resolved.is_dir() {
        return Err(Failure::usage("state: not an account's directory here"));
    }
    Ok(resolved)
}

impl Table {
    /// The job to its account's thread, which is started (the account opened) if it is not open.
    fn hand(self: &Arc<Self>, request: Request) {
        let Request { state, env, drain, job } = request;
        let mut open = self.open.lock().unwrap_or_else(PoisonError::into_inner);
        let job = match open.get(&state) {
            Some(jobs) => match jobs.send(job) {
                Ok(()) => return,
                // Its thread ended a moment ago (closed): opened anew.
                Err(back) => back.0,
            },
            None => job,
        };
        let (jobs, queue) = channel();
        let _ = jobs.send(job);
        open.insert(state.clone(), jobs);
        drop(open);
        let table = self.clone();
        let account = state.clone();
        let started = std::thread::Builder::new().spawn(move || {
            let mut carried = Vec::new();
            let why = loop {
                match table.run_account(&state, &env, drain, &queue, std::mem::take(&mut carried)) {
                    // Dropped unsaved (what it fetched went to nobody): opened again from what was saved, with the
                    // jobs that came meanwhile.
                    Ok(Closed::Again(jobs)) => carried = jobs,
                    // Out of the table already, idle: what it held goes back to the system (a thousand accounts
                    // opened once each leave nothing behind).
                    Ok(Closed::Idle) => {
                        // SAFETY: glibc's malloc_trim takes no pointers; it only returns free memory.
                        unsafe { libc::malloc_trim(0) };
                        return;
                    }
                    Ok(Closed::Gone) => break Failure { code: GONE, ..Failure::new("this device was replaced") },
                    Err(failure) => break failure,
                }
            };
            // Out of the table first, then what came meanwhile is told why (the next one opens it anew).
            table.open.lock().unwrap_or_else(PoisonError::into_inner).remove(&state);
            for job in carried.into_iter().chain(queue.try_iter()) {
                let (Job::Command(_, stream) | Job::Listen(stream)) = job;
                answer(&stream, Err(why.clone_failure()));
            }
        });
        // No thread for it (the tasks taken): out of the table, its jobs' connections close unanswered.
        if started.is_err() {
            self.open.lock().unwrap_or_else(PoisonError::into_inner).remove(&account);
        }
    }

    /// An account, open: its jobs until none came for `LINGER` and nobody listens, or its device is gone.
    fn run_account(
        &self,
        state: &Path,
        env: &BTreeMap<String, String>,
        drain: bool,
        jobs: &Receiver<Job>,
        carried: Vec<Job>,
    ) -> Result<Closed, Failure> {
        let args = vec!["--state".to_owned(), state.to_string_lossy().into_owned()];
        let (config, _) = Config::parse_with(&args, &|name| env.get(name).cloned())?;
        let opened = match account::open(&config)? {
            Open::Opened(opened) => *opened,
            Open::Busy => {
                return Err(Failure { retryable: true, ..Failure::new("busy: another yo command has this account") })
            }
        };
        let account::Opened { mut client, _lock } = opened;
        if drain {
            client.forget_media_keys();
        }
        let transport = client.transport();
        let claims = Some(client.account_secret());
        let (user, username) = (client.user_id().to_owned(), client.username().map(str::to_owned));
        let client = Mutex::new(client);
        let out: Out = Mutex::new(None);
        let (to_drain, drained) = sync_channel(64);
        let listener = Listener {
            client: &client,
            config: &config,
            out: &out,
            exit_on_close: false,
            manual_ack: false,
            drain: drain.then_some(to_drain),
            running: AtomicUsize::new(0),
            begun: AtomicUsize::new(0),
            claims,
        };
        // Which listener is the one now (a second takes over), and whether the long poll runs.
        let generation = AtomicU64::new(0);
        let receiving = AtomicBool::new(false);
        let gone = AtomicBool::new(false);
        let lost = AtomicBool::new(false);
        // Every listener's connection, let go when the account closes.
        let readers: Mutex<Vec<UnixStream>> = Mutex::default();
        let maintained = self.maintained.lock().unwrap_or_else(PoisonError::into_inner).get(state).copied();
        let maintained = Mutex::new(maintained);
        let closed = std::thread::scope(|scope| {
            if drain {
                let transport = transport.clone();
                spawn_in(scope, move || listen::drainer(transport.as_ref(), &drained));
            }
            let (listener, out, generation, receiving, gone, maintained, readers, lost) =
                (&listener, &out, &generation, &receiving, &gone, &maintained, &readers, &lost);
            let mut carried = carried.into_iter();
            let mut pending = Vec::new();
            let mut last = Instant::now();
            let closed = loop {
                if gone.load(Ordering::SeqCst) {
                    break Closed::Gone;
                }
                // Lost (and its long poll ended): dropped unsaved, opened again with what waits.
                if lost.load(Ordering::SeqCst) && !receiving.load(Ordering::SeqCst) {
                    break Closed::Again(std::mem::take(&mut pending));
                }
                let job = match carried.next().map(Ok).unwrap_or_else(|| jobs.recv_timeout(TICK)) {
                    Ok(job) => job,
                    Err(RecvTimeoutError::Timeout) => {
                        let idle = last.elapsed() >= LINGER
                            && !receiving.load(Ordering::SeqCst)
                            && listener.running.load(Ordering::SeqCst) == 0
                            && out.lock().unwrap_or_else(PoisonError::into_inner).is_none();
                        if !idle {
                            continue;
                        }
                        // Out of the table under its lock (`hand` sends under it): nothing is handed to a closed one.
                        let mut open = self.open.lock().unwrap_or_else(PoisonError::into_inner);
                        match jobs.try_recv() {
                            Ok(job) => job,
                            Err(_) => {
                                open.remove(state);
                                break Closed::Idle;
                            }
                        }
                    }
                    Err(RecvTimeoutError::Disconnected) => break Closed::Idle,
                };
                last = Instant::now();
                match job {
                    // Not on a client that is to be dropped: on the one opened again.
                    job if lost.load(Ordering::SeqCst) => {
                        pending.push(job);
                        continue;
                    }
                    Job::Command(command, stream) => {
                        spawn_in(scope, move || {
                            let line = listener.run(Some(command));
                            let _ = (&stream).write_all(format!("{line}\n").as_bytes());
                        });
                    }
                    Job::Listen(stream) => {
                        let (Ok(reader), Ok(kept)) = (stream.try_clone(), stream.try_clone()) else { continue };
                        readers.lock().unwrap_or_else(PoisonError::into_inner).push(kept);
                        let mine = generation.fetch_add(1, Ordering::SeqCst) + 1;
                        *out.lock().unwrap_or_else(PoisonError::into_inner) = Some(Box::new(stream));
                        listener.line(&json!({ "type": "ready", "user": user, "username": username }));
                        // Its reader gone (it closed, or went to sleep): nobody listens, unless another took over.
                        spawn_in(scope, move || {
                            // Read into nothing until it ends: a listener says nothing more.
                            let _ = std::io::copy(&mut &reader, &mut std::io::sink());
                            if generation.load(Ordering::SeqCst) == mine {
                                *out.lock().unwrap_or_else(PoisonError::into_inner) = None;
                            }
                        });
                        if !receiving.swap(true, Ordering::SeqCst) {
                            let warming = transport.clone();
                            spawn_in(scope, move || warming.warm());
                            let started = spawn_in(scope, move || loop {
                                let nobody = || out.lock().unwrap_or_else(PoisonError::into_inner).is_none();
                                let since = *maintained.lock().unwrap_or_else(PoisonError::into_inner);
                                let (code, at) = listen::receive(listener, &nobody, since);
                                *maintained.lock().unwrap_or_else(PoisonError::into_inner) = at;
                                if code == listen::LOST {
                                    lost.store(true, Ordering::SeqCst);
                                    receiving.store(false, Ordering::SeqCst);
                                    return;
                                }
                                if code == GONE {
                                    eprintln!("yo serve: an account's device was removed for good");
                                    listener.line(&json!({ "exit": GONE }));
                                    gone.store(true, Ordering::SeqCst);
                                    receiving.store(false, Ordering::SeqCst);
                                    return;
                                }
                                receiving.store(false, Ordering::SeqCst);
                                // A listener that came just as it stopped: it goes on for that one.
                                if nobody() || receiving.swap(true, Ordering::SeqCst) {
                                    return;
                                }
                            });
                            // None to be had: the next listener tries again.
                            if !started {
                                receiving.store(false, Ordering::SeqCst);
                            }
                        }
                    }
                }
            };
            // Closing: whoever still listens is let go (the long poll ends at its next round; one that listened
            // as it was lost listens again, see its host).
            *out.lock().unwrap_or_else(PoisonError::into_inner) = None;
            for reader in readers.lock().unwrap_or_else(PoisonError::into_inner).drain(..) {
                let _ = reader.shutdown(std::net::Shutdown::Both);
            }
            closed
        });
        if let Some(at) = *maintained.lock().unwrap_or_else(PoisonError::into_inner) {
            self.maintained.lock().unwrap_or_else(PoisonError::into_inner).insert(state.to_owned(), at);
        }
        Ok(closed)
    }
}

/// A thread of the account's scope, if one is to be had (the tasks of `yo serve`'s cgroup are bounded): never a
/// panic that would take every account with it. Whether it started.
fn spawn_in<'scope, 'env>(scope: &'scope std::thread::Scope<'scope, 'env>, f: impl FnOnce() + Send + 'scope) -> bool {
    match std::thread::Builder::new().spawn_scoped(scope, f) {
        Ok(_) => true,
        Err(error) => {
            eprintln!("yo serve: no thread: {error}");
            false
        }
    }
}

impl Failure {
    fn clone_failure(&self) -> Failure {
        Failure { code: self.code, error: self.error.clone(), retryable: self.retryable }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn an_account_is_a_directory_inside_the_root() {
        let base = std::env::temp_dir().join(format!("yo-serve-{}", std::process::id()));
        let root = base.join("root");
        std::fs::create_dir_all(root.join("ping/account")).unwrap();
        std::fs::create_dir_all(base.join("other")).unwrap();
        let root = root.canonicalize().unwrap();
        assert!(inside(&root.join("ping/account"), &root).is_ok());
        assert!(inside(&root.join("ping/../ping/account"), &root).is_ok());
        assert!(inside(&root, &root).is_err(), "the root itself");
        assert!(inside(&root.join("../other"), &root).is_err(), "outside");
        assert!(inside(&root.join("nobody"), &root).is_err(), "not there");
        let _ = std::fs::remove_dir_all(&base);
    }

    #[test]
    fn a_request_gives_only_the_hub_and_its_pins() {
        let base = std::env::temp_dir().join(format!("yo-serve-req-{}", std::process::id()));
        let root = base.join("root");
        std::fs::create_dir_all(root.join("ping/account")).unwrap();
        let root = root.canonicalize().unwrap();
        let (a, _b) = UnixStream::pair().unwrap();
        let state = root.join("ping/account").to_string_lossy().into_owned();
        let ok = json!({ "state": state, "env": { "YO_HUB": "http://127.0.0.1:1" }, "command": ["whoami"] });
        let request = parse_request(&ok, &root, &a).unwrap();
        assert_eq!(request.env.get("YO_HUB").map(String::as_str), Some("http://127.0.0.1:1"));
        assert!(matches!(request.job, Job::Command(ref c, _) if c == &["whoami"]));
        let listen = json!({ "state": state, "listen": true, "drain": true });
        let request = parse_request(&listen, &root, &a).unwrap();
        assert!(matches!(request.job, Job::Listen(_)) && request.drain);
        for bad in [
            json!({ "state": state, "env": { "LD_PRELOAD": "x" }, "command": ["whoami"] }),
            json!({ "state": state, "env": { "YO_STATE": "/elsewhere" }, "command": ["whoami"] }),
            json!({ "state": state }),
            json!({ "state": state, "command": ["whoami"], "listen": true }),
            json!({ "state": "/", "command": ["whoami"] }),
        ] {
            assert!(parse_request(&bad, &root, &a).is_err(), "{bad}");
        }
        let _ = std::fs::remove_dir_all(&base);
    }
}
