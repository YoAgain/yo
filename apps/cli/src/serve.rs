//! `yo serve SOCKET --root DIR`: the accounts of a node's services in one process (Oy spec 4.5, issue #37). An
//! account is opened when it is first used and closed a little after its last use: one that sleeps costs nothing here,
//! no state in memory and no thread. Oy wakes a service when mail for it is there; its host then listens here.
//!
//! One request per connection, a JSON line: `{"state": DIR, "env": {"YO_…": …}, "drain": bool, "command": [WORD…]}`
//! answered by one line `{"code", "out"}` as on a listener's control socket; or `{…, "listen": true}`, answered by
//! the listener's lines (`ready`, the events, each message with its claim id) for as long as the connection is open,
//! and `{"exit": CODE}` when the device is gone for good (3). A second listener of an account takes over from the
//! first. DIR is an account's directory inside `--root`; `env` gives its hub and pins (YO_HUB, YO_TRUST_ROOTS, …), never
//! anything else of the process's.
//!
//! A command may have an `"id"`, a random one of the caller's, which the answer gives back: asked again under it when no
//! answer came, what must not go twice goes once (`once`).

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
/// Commands of one account at once (a listener's control socket takes as many); more are told to come again.
const MAX_COMMANDS: usize = 32;
/// How long an account stays open after its last use: a service woken again soon finds it ready.
const LINGER: Duration = Duration::from_secs(10);
/// How often an open account looks whether it is idle or lost.
const TICK: Duration = Duration::from_millis(200);
/// How long a request may take to arrive.
const REQUEST_TIME: Duration = Duration::from_secs(10);
/// The environment a request may give an account: the hub and its pins, as `yo` reads them (`Config::parse`).
const ENV: [&str; 8] = [
    "YO_HUB",
    "YO_NETWORK",
    "YO_HUB_KEYS", // from before, ignored: a service host may still send it
    "YO_TRUST_ROOTS",
    "YO_ZK_PARAMS",
    "YO_OHTTP_KEYS",
    "YO_SMALL_ENVELOPES",
    "YO_RECOVERY_LOOKUPS",
];

/// What a connection asks of an account.
enum Job {
    /// Its id, if it came with one (`once`).
    Command(Vec<String>, Option<String>, UnixStream),
    /// With its connection's number, as they came.
    Listen(UnixStream, u64),
}

/// An open account in the table: its jobs, whether it drains media, its opening's number.
type Opened = (Sender<Job>, bool, u64);

/// The open accounts, by directory: each a thread of its own while open, its jobs through this.
#[derive(Default)]
struct Table {
    /// Each open account's jobs, and whether it was opened to drain media.
    open: Mutex<HashMap<PathBuf, Opened>>,
    /// Numbers each opening (`open`'s third): a thread that could not start takes out only its own entry.
    openings: AtomicU64,
    /// When each account's maintenance ran last (spec 3: hourly): a short entry per account, kept across openings.
    maintained: Mutex<HashMap<PathBuf, Instant>>,
    /// `group_send` per hub URL, cached for a day so hundreds of accounts share one `/.well-known/yo-hub` request.
    group_send: Mutex<HashMap<String, (Instant, bool)>>,
}

/// Why an account closed.
enum Closed {
    /// Nothing for it a while: out of the table.
    Idle,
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
    // Numbered as they came: each request is read in a thread of its own, an older one may be read later.
    for (stream, came) in listener.incoming().flatten().zip(1u64..) {
        if connections.fetch_add(1, Ordering::SeqCst) >= MAX_CONNECTIONS {
            connections.fetch_sub(1, Ordering::SeqCst);
            answer(&stream, Err(Failure { retryable: true, ..Failure::new("busy") }));
            continue;
        }
        let (table, root, counted) = (table.clone(), root.clone(), connections.clone());
        // No thread to be had (the tasks taken): this connection closes unanswered, nothing else goes.
        let started = std::thread::Builder::new().spawn(move || {
            match read_request(&stream, &root, came) {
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
fn read_request(stream: &UnixStream, root: &Path, came: u64) -> Result<Request, Failure> {
    stream.set_read_timeout(Some(REQUEST_TIME)).map_err(|e| Failure::new(e.to_string()))?;
    let mut line = String::new();
    BufReader::new(stream.take(MAX_REQUEST)).read_line(&mut line).map_err(|e| Failure::new(e.to_string()))?;
    stream.set_read_timeout(None).map_err(|e| Failure::new(e.to_string()))?;
    let request: Value = serde_json::from_str(&line).map_err(|_| Failure::usage("a request: one JSON line"))?;
    parse_request(&request, root, stream, came)
}

fn parse_request(request: &Value, root: &Path, stream: &UnixStream, came: u64) -> Result<Request, Failure> {
    let state = request["state"].as_str().ok_or_else(|| Failure::usage("state: an account's directory"))?;
    let state = inside(Path::new(state), root)?;
    if !peer_may(peer_cgroup(stream).as_deref(), &state, root) {
        return Err(Failure::usage("state: not this service's account"));
    }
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
        (Value::Null, true) => Job::Listen(stream, came),
        (Value::Array(words), false) => {
            let words: Option<Vec<String>> = words.iter().map(|w| w.as_str().map(str::to_owned)).collect();
            let id = crate::once::id_of(request)?;
            Job::Command(words.ok_or_else(|| Failure::usage("command: words"))?, id, stream)
        }
        _ => return Err(Failure::usage("a command, or listen")),
    };
    Ok(Request { state, env, drain: request["drain"] == true, job })
}

/// The leaf of the cgroup the other end of `stream` runs in (the runner gives each process of a service its own,
/// `NAME_PROC`), if it can be told.
#[cfg(target_os = "linux")]
fn peer_cgroup(stream: &UnixStream) -> Option<String> {
    use std::os::unix::io::AsRawFd;
    // SAFETY: getsockopt writes at most `len` bytes into `cred`, a plain struct of this process.
    let mut cred: libc::ucred = unsafe { std::mem::zeroed() };
    let mut len = std::mem::size_of::<libc::ucred>() as libc::socklen_t;
    let done = unsafe {
        libc::getsockopt(
            stream.as_raw_fd(),
            libc::SOL_SOCKET,
            libc::SO_PEERCRED,
            (&mut cred as *mut libc::ucred).cast(),
            &mut len,
        )
    };
    if done != 0 {
        return None;
    }
    let text = std::fs::read_to_string(format!("/proc/{}/cgroup", cred.pid)).ok()?;
    text.lines().find_map(|l| l.strip_prefix("0::")).and_then(|path| path.rsplit('/').next()).map(str::to_owned)
}

/// No cgroups here, so no runner of services either.
#[cfg(not(target_os = "linux"))]
fn peer_cgroup(_: &UnixStream) -> Option<String> {
    None
}

/// Whether a process in cgroup `leaf` may use the account in `state`: a service's main process (`NAME_main`) its own
/// service's accounts only (`root/NAME/…`); another process of a service (its script) none; a process outside the
/// runner's cgroups (no runner, a test) any.
fn peer_may(leaf: Option<&str>, state: &Path, root: &Path) -> bool {
    match leaf.and_then(|leaf| leaf.rsplit_once('_')) {
        Some((name, "main")) => !name.is_empty() && state.starts_with(root.join(name)),
        Some(_) => false,
        None => true,
    }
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
            // Opened to drain media or not: every request of it says the same (its host's `SERVICES_DRAIN`).
            Some((_, opened, _)) if *opened != drain => {
                let (Job::Command(_, _, stream) | Job::Listen(stream, _)) = job;
                return answer(&stream, Err(Failure::usage("drain: not as the account was opened")));
            }
            Some((jobs, _, _)) => match jobs.send(job) {
                Ok(()) => return,
                // Its thread ended a moment ago (closed): opened anew.
                Err(back) => back.0,
            },
            None => job,
        };
        let (jobs, queue) = channel();
        let _ = jobs.send(job);
        let opening = self.openings.fetch_add(1, Ordering::SeqCst);
        open.insert(state.clone(), (jobs, drain, opening));
        drop(open);
        let table = self.clone();
        let account = state.clone();
        let started = std::thread::Builder::new().spawn(move || {
            let why = match table.run_account(&state, &env, drain, &queue) {
                // Out of the table already, idle: what it held goes back to the system (a thousand accounts opened
                // once each leave nothing behind).
                Ok(Closed::Idle) => {
                    // SAFETY: glibc's malloc_trim takes no pointers; it only returns free memory (musl, macOS:
                    // their allocators give back on their own).
                    #[cfg(all(target_os = "linux", target_env = "gnu"))]
                    unsafe {
                        libc::malloc_trim(0)
                    };
                    return;
                }
                Ok(Closed::Gone) => Failure { code: GONE, ..Failure::new("this device was replaced") },
                Err(failure) => failure,
            };
            // Out of the table first, then what came meanwhile is told why (the next one opens it anew); a listener
            // as a listener is told an end (`{"exit": 3}` of a device gone).
            table.open.lock().unwrap_or_else(PoisonError::into_inner).remove(&state);
            for job in queue.try_iter() {
                match job {
                    Job::Listen(stream, _) if why.code == GONE => {
                        let _ = (&stream).write_all(format!("{}\n", json!({ "exit": GONE })).as_bytes());
                    }
                    Job::Command(_, _, stream) | Job::Listen(stream, _) => answer(&stream, Err(why.clone_failure())),
                }
            }
        });
        // No thread for it (the tasks taken): out of the table (if it is still this one), its jobs' connections close
        // unanswered.
        if started.is_err() {
            let mut open = self.open.lock().unwrap_or_else(PoisonError::into_inner);
            if open.get(&account).is_some_and(|(_, _, held)| *held == opening) {
                open.remove(&account);
            }
        }
    }

    /// Whether `config`'s hub takes one message for several accounts of a group, cached per hub URL for a day.
    fn group_send(&self, config: &Config) -> Option<bool> {
        let hub = config.hub.as_deref()?;
        if let Some((at, on)) = self.group_send.lock().unwrap_or_else(PoisonError::into_inner).get(hub).copied() {
            if at.elapsed() < account::FEATURES_REFRESH {
                return Some(on);
            }
        }
        let on = account::group_send(config)?;
        self.group_send.lock().unwrap_or_else(PoisonError::into_inner).insert(hub.to_owned(), (Instant::now(), on));
        Some(on)
    }

    /// An account, open: its jobs until none came for `LINGER`, nobody listens and nothing is held for a listener, or
    /// its device is gone.
    fn run_account(
        &self,
        state: &Path,
        env: &BTreeMap<String, String>,
        drain: bool,
        jobs: &Receiver<Job>,
    ) -> Result<Closed, Failure> {
        let args = vec!["--state".to_owned(), state.to_string_lossy().into_owned()];
        let (config, _) = Config::parse_with(&args, &|name| env.get(name).cloned())?;
        let opened = match account::open(&config)? {
            Open::Opened(opened) => *opened,
            Open::Busy => {
                return Err(Failure {
                    retryable: true,
                    ..Failure::new("busy: another yo command is using this account")
                })
            }
        };
        let account::Opened { mut client, _lock } = opened;
        if drain {
            client.forget_media_keys();
        }
        if let Some(on) = self.group_send(&config) {
            let _ = client.set_group_send(on);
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
            brake: Default::default(),
            acking: Default::default(),
            claims,
            held: Mutex::default(),
            under_way: Default::default(),
            delivering: Default::default(),
            trying: Default::default(),
        };
        // Which listener is the one now (a later one takes over): its connection's number, changed and compared only
        // with `out` locked, which is its. Whether the long poll runs, and whether it closes.
        let now = AtomicU64::new(0);
        let receiving = AtomicBool::new(false);
        let gone = AtomicBool::new(false);
        let closing = AtomicBool::new(false);
        // The listener's connection now, let go when another takes over or the account closes.
        let reader: Mutex<Option<UnixStream>> = Mutex::default();
        let maintained = self.maintained.lock().unwrap_or_else(PoisonError::into_inner).get(state).copied();
        let maintained = Mutex::new(maintained);
        let closed = std::thread::scope(|scope| {
            let (listener, out, now, receiving, gone, maintained, reader, closing) =
                (&listener, &out, &now, &receiving, &gone, &maintained, &reader, &closing);
            if drain {
                let transport = transport.clone();
                // Until the account closes (its sender is the listener's, which outlives this scope).
                spawn_in(scope, move || {
                    while !closing.load(Ordering::SeqCst) {
                        match drained.recv_timeout(TICK) {
                            Ok(blob) => listen::drain(transport.as_ref(), &blob),
                            Err(RecvTimeoutError::Timeout) => {}
                            Err(RecvTimeoutError::Disconnected) => return,
                        }
                    }
                });
            }
            let mut last = Instant::now();
            let closed = loop {
                if gone.load(Ordering::SeqCst) {
                    break Closed::Gone;
                }
                let job = match jobs.recv_timeout(TICK) {
                    Ok(job) => job,
                    Err(RecvTimeoutError::Timeout) => {
                        let idle = last.elapsed() >= LINGER
                            && !receiving.load(Ordering::SeqCst)
                            && listener.running.load(Ordering::SeqCst) == 0
                            && !listener.holds()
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
                    // Bounded, as a listener's control socket: one service cannot take every thread of all.
                    Job::Command(_, _, stream) if listener.running.load(Ordering::SeqCst) >= MAX_COMMANDS => {
                        answer(&stream, Err(Failure { retryable: true, ..Failure::new("busy") }));
                    }
                    Job::Command(command, id, stream) => {
                        spawn_in(scope, move || {
                            let mut line = listener.run(Some(command), id.as_deref());
                            if let Some(id) = id {
                                line["id"] = json!(id);
                            }
                            let _ = stream.set_write_timeout(Some(REQUEST_TIME));
                            let _ = (&stream).write_all(format!("{line}\n").as_bytes());
                            drop(stream);
                            listener.keys_soon();
                        });
                    }
                    // Older than the one now, its request only read later: it does not take over, and is let go.
                    Job::Listen(_, came) if came < now.load(Ordering::SeqCst) => {}
                    Job::Listen(stream, came) => {
                        let (Ok(watched), Ok(kept)) = (stream.try_clone(), stream.try_clone()) else { continue };
                        // A listener before is let go: it takes over.
                        if let Some(before) = reader.lock().unwrap_or_else(PoisonError::into_inner).replace(kept) {
                            let _ = before.shutdown(std::net::Shutdown::Both);
                        }
                        {
                            let mut out = out.lock().unwrap_or_else(PoisonError::into_inner);
                            now.store(came, Ordering::SeqCst);
                            *out = Some(Box::new(stream));
                        }
                        listener.line(&json!({ "type": "ready", "user": user, "username": username }));
                        // What nobody took before (its host went to sleep as it came) goes first.
                        listener.deliver_held();
                        // Its reader gone (it closed, or went to sleep): nobody listens, unless another took over.
                        let watching = spawn_in(scope, move || {
                            // Read into nothing until it ends: a listener says nothing more.
                            let _ = std::io::copy(&mut &watched, &mut std::io::sink());
                            let mut out = out.lock().unwrap_or_else(PoisonError::into_inner);
                            if now.load(Ordering::SeqCst) == came {
                                crate::once::late_at("let go");
                                *out = None;
                            }
                        });
                        // Unwatched, it would hold the account open: let go now, its host listens again.
                        if !watching {
                            *out.lock().unwrap_or_else(PoisonError::into_inner) = None;
                            continue;
                        }
                        if !receiving.swap(true, Ordering::SeqCst) {
                            let warming = transport.clone();
                            spawn_in(scope, move || warming.warm());
                            let started = spawn_in(scope, move || loop {
                                let nobody = || out.lock().unwrap_or_else(PoisonError::into_inner).is_none();
                                // Of a round held (`LOST`) after the listener now had come: its rest, acknowledged.
                                listener.deliver_held();
                                let since = *maintained.lock().unwrap_or_else(PoisonError::into_inner);
                                let (code, at) =
                                    listen::receive_with(listener, &nobody, since, &|cfg| self.group_send(cfg));
                                *maintained.lock().unwrap_or_else(PoisonError::into_inner) = at;
                                if code == GONE {
                                    eprintln!("yo serve: an account's device was removed for good");
                                    listener.line(&json!({ "exit": GONE }));
                                    gone.store(true, Ordering::SeqCst);
                                    receiving.store(false, Ordering::SeqCst);
                                    return;
                                }
                                if code == listen::LOST {
                                    crate::once::late_at("held");
                                }
                                receiving.store(false, Ordering::SeqCst);
                                // The next listener starts it again. One that came just as it stopped, also with
                                // what was fetched held (`LOST`): it goes on for that one.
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
            // Closing: whoever still listens is let go (the long poll ends at its next round).
            closing.store(true, Ordering::SeqCst);
            *out.lock().unwrap_or_else(PoisonError::into_inner) = None;
            if let Some(reader) = reader.lock().unwrap_or_else(PoisonError::into_inner).take() {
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

    /// A service's main process uses its own accounts only; its script none (Oy runs each in a cgroup of its own).
    #[test]
    fn a_service_reaches_its_own_account_only() {
        let root = Path::new("/var/lib/oy-svc");
        let ping = root.join("ping/account");
        assert!(peer_may(Some("ping_main"), &ping, root));
        assert!(!peer_may(Some("yogpt_main"), &ping, root), "another service's");
        assert!(!peer_may(Some("ping_script"), &ping, root), "its script");
        assert!(!peer_may(Some("pingx_main"), &root.join("ping/account"), root));
        assert!(!peer_may(Some("_main"), &ping, root));
        assert!(peer_may(Some("user@1000.service"), &ping, root), "no runner: a test, by hand");
        assert!(peer_may(None, &ping, root));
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
        let request = parse_request(&ok, &root, &a, 1).unwrap();
        assert_eq!(request.env.get("YO_HUB").map(String::as_str), Some("http://127.0.0.1:1"));
        assert!(matches!(request.job, Job::Command(ref c, None, _) if c == &["whoami"]));
        let listen = json!({ "state": state, "listen": true, "drain": true });
        let request = parse_request(&listen, &root, &a, 1).unwrap();
        assert!(matches!(request.job, Job::Listen(..)) && request.drain);
        for bad in [
            json!({ "state": state, "env": { "LD_PRELOAD": "x" }, "command": ["whoami"] }),
            json!({ "state": state, "env": { "YO_STATE": "/elsewhere" }, "command": ["whoami"] }),
            json!({ "state": state }),
            json!({ "state": state, "command": ["whoami"], "listen": true }),
            json!({ "state": "/", "command": ["whoami"] }),
        ] {
            assert!(parse_request(&bad, &root, &a, 1).is_err(), "{bad}");
        }
        let _ = std::fs::remove_dir_all(&base);
    }
}
