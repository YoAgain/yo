//! What the CLI and skill tests share: the `yo` binary against a hub in-process, people as core clients.
#![allow(dead_code)]

use serde_json::Value;
use std::io::{BufRead, BufReader, Write};
use std::path::{Path, PathBuf};
use std::process::{Child, ChildStdout, Command, Stdio};
use std::time::{Duration, Instant};
use yo_core::media::{self, Media};
use yo_core::{Client, Content, Event};
pub use yo_tests::{name_number, random_u64, register, username, Http, TestHub};

pub const YO: &str = env!("CARGO_BIN_EXE_yo");

/// An account directory of `yo` on a hub, with the hub's pins in its environment.
pub struct Yo {
    pub state: PathBuf,
    pub hub: String,
}

impl Yo {
    pub fn new(hub: &TestHub) -> Yo {
        Yo { state: state_dir(), hub: hub.url() }
    }

    /// What `yo` finds the account and its hub by.
    fn envs(&self) -> Vec<(&'static str, String)> {
        vec![
            ("YO_STATE", self.state.display().to_string()),
            ("YO_HUB", self.hub.clone()),
            ("YO_TRUST_ROOTS", oyip::b64(&yo_tests::trust_root())),
            ("YO_ZK_PARAMS", oyip::b64(&yo_tests::zk_params())),
            ("YO_OHTTP_KEYS", oyip::b64(&yo_tests::ohttp_config())),
            ("YO_BIN", YO.to_owned()),
        ]
    }

    pub fn command(&self) -> Command {
        let mut command = Command::new(YO);
        command.envs(self.envs());
        command
    }

    /// Runs a command: its exit code and its JSON (stdout, or stderr's on a failure).
    pub fn run(&self, args: &[&str]) -> (i32, Value) {
        self.run_with(args, "")
    }

    /// `run` with `input` on its stdin.
    pub fn run_with(&self, args: &[&str], input: &str) -> (i32, Value) {
        let mut child = self
            .command()
            .args(args)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .unwrap();
        let _ = child.stdin.take().unwrap().write_all(input.as_bytes());
        let out = child.wait_with_output().unwrap();
        let text = if out.status.success() { &out.stdout } else { &out.stderr };
        let text = String::from_utf8_lossy(text);
        let json = serde_json::from_str(text.lines().last().unwrap_or("null")).unwrap_or(Value::Null);
        (out.status.code().unwrap_or(-1), json)
    }

    /// A command that must work: its JSON.
    pub fn ok(&self, args: &[&str]) -> Value {
        let (code, json) = self.run(args);
        assert_eq!(code, 0, "yo {args:?}: {json}");
        json
    }

    /// `yo register username`, unless the directory has an account.
    pub fn registered_as(&self, username: &str) {
        if self.run(&["whoami"]).0 == 4 {
            self.ok(&["register", username]);
        }
    }
}

use std::os::unix::process::CommandExt;

/// A child in its own process group (a skill and its `yo listen`), killed with the group.
pub struct Process(pub Child);

impl Process {
    pub fn spawn(mut command: Command) -> Process {
        command.process_group(0);
        Process(command.spawn().unwrap())
    }

    pub fn spawn_piped(mut command: Command) -> (Process, BufReader<ChildStdout>) {
        command.stdout(Stdio::piped());
        let mut process = Process::spawn(command);
        let out = BufReader::new(process.0.stdout.take().unwrap());
        (process, out)
    }

    /// Its exit code, once it ended within `limit`.
    pub fn exit_within(&mut self, limit: Duration) -> Option<i32> {
        let start = Instant::now();
        while start.elapsed() < limit {
            if let Some(status) = self.0.try_wait().unwrap() {
                return status.code();
            }
            std::thread::sleep(Duration::from_millis(100));
        }
        None
    }

    pub fn running(&mut self) -> bool {
        self.0.try_wait().unwrap().is_none()
    }
}

impl Drop for Process {
    fn drop(&mut self) {
        let _ = Command::new("kill").args(["-9", &format!("-{}", self.0.id())]).stderr(Stdio::null()).status();
        let _ = self.0.wait();
    }
}

/// The next JSON line of a `yo listen`.
pub fn next_line(out: &mut BufReader<ChildStdout>) -> Value {
    let mut line = String::new();
    out.read_line(&mut line).unwrap();
    serde_json::from_str(&line).unwrap_or_else(|_| panic!("not a JSON line: {line:?}"))
}

pub fn state_dir() -> PathBuf {
    Path::new(env!("CARGO_TARGET_TMPDIR")).join(format!("yo-cli-{}", random_u64()))
}

/// Where `yo` puts a directory's control socket (account.rs `control_path`): in it, or, past 100 bytes of path (a
/// socket's name is short), in the user's runtime directory (else the temp one) under a hash of the path.
pub fn control_socket(state: &Path) -> PathBuf {
    let state = state.canonicalize().unwrap();
    let canonical = state.join("control.sock");
    if canonical.as_os_str().len() <= 100 {
        return canonical;
    }
    let dir = match std::env::var_os("XDG_RUNTIME_DIR").filter(|p| !p.is_empty()) {
        Some(runtime) => PathBuf::from(runtime).join("yo"),
        None => {
            std::env::temp_dir().join(format!("yo-{}", std::os::unix::fs::MetadataExt::uid(&state.metadata().unwrap())))
        }
    };
    let hash = state
        .as_os_str()
        .as_encoded_bytes()
        .iter()
        .fold(0xcbf29ce484222325u64, |hash, b| (hash ^ u64::from(*b)).wrapping_mul(0x100000001b3));
    let private = dir.metadata().is_ok_and(|m| m.is_dir() && std::os::unix::fs::MetadataExt::mode(&m) & 0o077 == 0);
    if private {
        dir.join(format!("{hash:016x}.sock"))
    } else {
        state.join("control.sock")
    }
}

pub fn someone(hub: &TestHub) -> Client {
    register(Http::new(hub.url()), &username(name_number()), None)
}

/// Yos from anyone until `quiet` passes without one: who sent each.
pub fn yos_until_quiet(client: &mut Client, quiet: Duration) -> Vec<String> {
    let mut from = Vec::new();
    let mut last = Instant::now();
    while last.elapsed() < quiet {
        for event in client.sync(1).unwrap() {
            if let Event::Message { user, content: Content::Yo, .. } = event {
                from.push(user);
                last = Instant::now();
            }
        }
        client.acknowledge_events();
    }
    from
}

/// Yos and pictures from anyone until `quiet` passes without one: how many Yos, and the pictures, opened.
pub fn answers_until_quiet(client: &mut Client, quiet: Duration) -> (usize, Vec<Vec<u8>>) {
    let (mut yos, mut pictures) = (0, Vec::<Media>::new());
    let mut last = Instant::now();
    while last.elapsed() < quiet {
        for event in client.sync(1).unwrap() {
            match event {
                Event::Message { content: Content::Yo, .. } => yos += 1,
                Event::Message { content: Content::Photo(media), .. } => pictures.push(media),
                _ => continue,
            }
            last = Instant::now();
        }
        client.acknowledge_events();
    }
    let transport = client.transport();
    let opened = pictures.iter().map(|m| media::fetch_open(transport.as_ref(), m).unwrap().unwrap()).collect();
    (yos, opened)
}

/// What comes from `from` (in `group`, or one to one) until `quiet` passes without anything: each as it came, a
/// photo's or video's media with its bytes, fetched and opened.
pub fn echoes(
    client: &mut Client,
    from: &str,
    group: Option<&str>,
    quiet: Duration,
) -> Vec<(Content, Option<Vec<u8>>)> {
    let (mut got, mut last) = (Vec::new(), Instant::now());
    while last.elapsed() < quiet {
        for event in client.sync(1).unwrap() {
            let content = match event {
                Event::Message { user, content, .. } if group.is_none() && user == from => content,
                Event::GroupMessage { group: g, user, content, .. } if Some(g.as_str()) == group && user == from => {
                    content
                }
                _ => continue,
            };
            let bytes = match &content {
                Content::Photo(m) | Content::Video { media: m, .. } => {
                    Some(media::fetch_open(client.transport().as_ref(), m).unwrap().expect("blob there"))
                }
                _ => None,
            };
            got.push((content, bytes));
            last = Instant::now();
        }
        client.acknowledge_events();
    }
    got
}

/// `echoes` that waits for the first however long a loaded machine takes, then gathers until `quiet`.
pub fn echoed(
    client: &mut Client,
    from: &str,
    group: Option<&str>,
    quiet: Duration,
) -> Vec<(Content, Option<Vec<u8>>)> {
    let start = Instant::now();
    loop {
        let got = echoes(client, from, group, quiet);
        if !got.is_empty() {
            return got;
        }
        assert!(start.elapsed() < Duration::from_secs(60), "nothing came");
    }
}

/// Who sent the first Yo, waited for however long a loaded machine takes, then until it is quiet.
pub fn first_yo(client: &mut Client) -> String {
    let start = Instant::now();
    loop {
        if let Some(from) = yos_until_quiet(client, Duration::from_millis(500)).into_iter().next() {
            return from;
        }
        assert!(start.elapsed() < Duration::from_secs(60), "no Yo came");
    }
}

/// Uploads `bytes` for `fetches` fetches: the media to send.
pub fn uploaded(client: &mut Client, bytes: &[u8], fetches: u32) -> Media {
    let (m, sealed) = media::seal(bytes, 4, 3).unwrap();
    client.upload(&m, fetches).unwrap().send(&sealed).unwrap();
    m
}

/// A start, a frame header (720 × 1280), a scan of `len` bytes (no 0xFF in them), the end: a JPEG as `yo send --photo`
/// takes it and sends it as it is.
pub fn picture_of(len: usize) -> Vec<u8> {
    let mut bytes = vec![0xFF, 0xD8, 0xFF, 0xC0, 0, 17, 8, 0x05, 0x00, 0x02, 0xD0, 3, 0, 0, 0, 0, 0, 0, 0, 0, 0];
    bytes.extend_from_slice(&[0xFF, 0xDA, 0, 2]);
    bytes.extend((0..len).map(|_| random_u64() as u8 & 0x7F));
    bytes.extend_from_slice(&[0xFF, 0xD9]);
    bytes
}

/// A command on a terminal of its own, as in a window: what it wrote, and the terminal's settings.
pub struct Terminal {
    pub process: Process,
    master: std::fs::File,
    written: std::sync::Arc<std::sync::Mutex<Vec<u8>>>,
}

impl Terminal {
    pub fn open(mut command: Command, columns: u16, rows: u16) -> Terminal {
        use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};
        let size = libc::winsize { ws_row: rows, ws_col: columns, ws_xpixel: 0, ws_ypixel: 0 };
        let (mut master, mut slave) = (0, 0);
        let name = std::ptr::null_mut();
        // SAFETY: both descriptors are written before they are read, and owned here alone.
        let (master, slave) = unsafe {
            assert_eq!(libc::openpty(&mut master, &mut slave, name, std::ptr::null(), &size), 0);
            (std::fs::File::from_raw_fd(master), OwnedFd::from_raw_fd(slave))
        };
        let terminal = || Stdio::from(slave.try_clone().unwrap());
        command.stdin(terminal()).stdout(terminal()).stderr(terminal()).env("TERM", "xterm-256color");
        // SAFETY: only calls that are allowed between fork and exec.
        unsafe {
            command.pre_exec(|| {
                libc::setsid();
                libc::ioctl(0, libc::TIOCSCTTY as _, 0);
                Ok(())
            });
        }
        let process = Process(command.spawn().unwrap());
        let written = std::sync::Arc::<std::sync::Mutex<Vec<u8>>>::default();
        let (kept, mut from) = (written.clone(), master.try_clone().unwrap());
        assert!(from.as_raw_fd() > 0);
        std::thread::spawn(move || {
            let mut bytes = [0; 4096];
            while let Ok(n @ 1..) = std::io::Read::read(&mut from, &mut bytes) {
                kept.lock().unwrap().extend_from_slice(&bytes[..n]);
            }
        });
        Terminal { process, master, written }
    }

    pub fn written(&self) -> String {
        String::from_utf8_lossy(&self.written.lock().unwrap()).into_owned()
    }

    /// Until it wrote `text`.
    pub fn wait_for(&self, text: &str) {
        let start = Instant::now();
        while !self.written().contains(text) {
            assert!(start.elapsed() < Duration::from_secs(60), "never {text:?}: {}", self.written());
            std::thread::sleep(Duration::from_millis(50));
        }
    }

    /// Whether it takes whole lines and shows what is typed, as a shell has it.
    pub fn usable(&self) -> bool {
        use std::os::fd::AsRawFd;
        // SAFETY: plain data, filled by the call.
        let flags = unsafe {
            let mut settings: libc::termios = std::mem::zeroed();
            assert_eq!(libc::tcgetattr(self.master.as_raw_fd(), &mut settings), 0);
            settings.c_lflag
        };
        flags & (libc::ICANON | libc::ECHO) == libc::ICANON | libc::ECHO
    }

    /// The command's process alone gets `signal`.
    pub fn signal(&self, signal: &str) {
        assert!(Command::new("kill").args([signal, &self.process.0.id().to_string()]).status().unwrap().success());
    }
}
