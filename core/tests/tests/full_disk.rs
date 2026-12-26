//! This phone's storage full, for real: the state on a tmpfs filled to its last block (YoAgain/yo Problems, 24 Dec:
//! `Save/Io/4618`). Whatever fails for it fails as "not now": after there is room the same device goes on, with nothing
//! lost and nothing twice. The test runs itself again in a mount namespace of its own (`unshare`, else by `sudo`).

use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, Instant};
use yo::{HttpResult, MessageKind, YoClient, YoError, YoEvent};
use yo_tests::{random_u64, username, Http, TestHub};

/// Runs `test` again with a tmpfs of its own; true in that run (`disk()` is its place), false once it went through.
fn on_a_small_disk(test: &str) -> bool {
    if std::env::var_os("YO_SMALL_DISK").is_some() {
        return true;
    }
    let dir = std::env::temp_dir().join(format!("yo-full-disk-{}", random_u64()));
    std::fs::create_dir_all(&dir).unwrap();
    // `sudo` only for the mount: the test itself is this user again, and its environment is given by name.
    let ways: [(&[&str], &str); 2] =
        [(&["unshare", "-Urm"], "exec env"), (&["sudo", "-n", "unshare", "-m"], "exec sudo -n -u \"$4\" env")];
    let way = ways.into_iter().find(|(way, _)| {
        let mut tried = std::process::Command::new(way[0]);
        tried.args(&way[1..]).args(["mount", "-t", "tmpfs", "tmpfs"]).arg(&dir).stderr(std::process::Stdio::null());
        tried.status().is_ok_and(|status| status.success())
    });
    let (way, exec) = way.expect("a mount namespace: unprivileged user namespaces, or sudo without a password");
    let mount = "mount -t tmpfs -o size=8m,mode=1777 tmpfs \"$1\"";
    let user = std::process::Command::new("id").arg("-un").output().unwrap().stdout;
    let run = std::process::Command::new(way[0])
        .args(&way[1..])
        .args(["sh", "-ec", &format!("{mount}; {exec} YO_SMALL_DISK=\"$1\" \"$2\" --exact \"$3\" --nocapture"), "sh"])
        .args([dir.as_os_str(), std::env::current_exe().unwrap().as_os_str()])
        .args([test, String::from_utf8(user).unwrap().trim()])
        .status()
        .unwrap();
    let _ = std::fs::remove_dir_all(&dir);
    assert!(run.success(), "{test} on a small disk");
    false
}

fn disk() -> PathBuf {
    std::env::var_os("YO_SMALL_DISK").unwrap().into()
}

/// Not one block left; `room` gives them back.
fn fill() {
    let mut file = std::fs::File::create(disk().join("fill")).unwrap();
    for size in [65536, 4096, 1] {
        while file.write_all(&vec![1; size]).is_ok() {}
    }
}
fn room() {
    std::fs::remove_file(disk().join("fill")).unwrap();
}

struct App(Arc<Http>);
impl yo::HttpTransport for App {
    fn opened(&self, _: String, _: String, _: u16) {}
    fn request(&self, method: String, path: String, headers: Vec<yo::Header>, body: Vec<u8>) -> HttpResult {
        let headers: Vec<(String, String)> = headers.into_iter().map(|h| (h.name, h.value)).collect();
        match yo_core::Transport::request_headers(self.0.as_ref(), &method, &path, &headers, &body) {
            Ok((r, said)) => {
                let headers = said.into_iter().map(|(name, value)| yo::Header { name, value }).collect();
                HttpResult { status: r.status, body: r.body, error: None, headers }
            }
            Err(error) => HttpResult { status: 0, body: Vec::new(), error: Some(error), headers: Vec::new() },
        }
    }
}

struct Quiet;
impl yo::StateDiagnostics for Quiet {
    fn failure(&self, _: String) {}
}

const KEY: [u8; 32] = [7; 32];

/// The state's database as an app opens it at a start: a process of its own, nothing kept open.
fn db(path: &Path) -> Result<Arc<yo::StateDb>, YoError> {
    yo::StateDb::open_fresh(path.to_str().unwrap().into(), KEY.into(), Arc::new(Quiet))
}

fn start(hub: &TestHub, path: &Path) -> Result<Arc<YoClient>, YoError> {
    YoClient::open_db(Arc::new(App(Http::new(hub.url()))), db(path)?, KEY.into(), false, None)
}

fn register(hub: &TestHub, path: &Path, name: &str) -> Result<Arc<YoClient>, YoError> {
    let app = Arc::new(App(Http::new(hub.url())));
    let state = db(path)?;
    let (name, key) = (name.to_owned(), KEY.to_vec());
    YoClient::register_username_db(app, state, key, None, name, None, None, None, None, 0, String::new(), None)
}

fn to(client: &YoClient) -> yo::SendTarget {
    yo::SendTarget::Contact { id: client.user_id() }
}

/// The Yos among what a sync gave, by when they were sent.
fn yos(events: Vec<YoEvent>, into: &mut Vec<u64>) {
    into.extend(events.into_iter().filter_map(|e| match e {
        YoEvent::Message { sent_at_ms, kind: MessageKind::Yo, .. } => Some(sent_at_ms),
        _ => None,
    }));
}

/// What both apps go by: this failure is the storage's, never a reason to let the state go or to register anew.
fn only_waits(error: YoError, at: &str) {
    assert!(yo::storage_in_the_way(&error), "{at}: {error:?}");
}

/// Yo is started, a Yo comes in and one goes out while there is no room, for longer than the 30 s after which the iPhone
/// gave the state up. Then there is room: the same device, the same friends, none lost, none twice.
#[test]
fn a_full_disk_at_a_start_costs_nothing() {
    if !on_a_small_disk("full_disk::a_full_disk_at_a_start_costs_nothing") {
        return;
    }
    let hub = TestHub::start();
    let n = random_u64() % 1_000_000_000;
    let path = disk().join("tables.sqlite");
    let elsewhere = std::env::temp_dir().join(format!("yo-full-disk-friend-{n}.sqlite"));
    let friend = register(&hub, &elsewhere, &username(n)).unwrap();
    let me = register(&hub, &path, &username(n + 1)).unwrap();
    let my_name = || yo::SendTarget::Contact { id: username(n + 1) };
    friend.send(my_name(), MessageKind::Yo).unwrap();
    let (mut mine, mut theirs) = (Vec::new(), Vec::new());
    yos(me.sync(0).unwrap(), &mut mine);
    me.accept(friend.user_id()).unwrap();
    friend.sync(0).unwrap();
    me.sync(0).unwrap();
    assert_eq!(mine.len(), 1);
    let device = me.device_key();

    // Open while the storage fills up: what comes in is not acknowledged, what goes out is not half sent.
    fill();
    friend.send(my_name(), MessageKind::Yo).unwrap();
    for _ in 0..3 {
        match me.sync(0) {
            Ok(events) => yos(events, &mut mine),
            Err(error) => only_waits(error, "receiving"),
        }
    }
    let unsent = me.send(to(&friend), MessageKind::Yo).err();
    if let Some(error) = &unsent {
        assert!(yo::yo_goes_later(error), "the app keeps it and sends it later: {error:?}");
    }
    println!("full: received {}, sending said {unsent:?}", mine.len() - 1);
    drop(me);

    // Started again, and again, for longer than 30 s.
    let began = Instant::now();
    let mut tries = 0;
    while began.elapsed() < Duration::from_secs(33) {
        let error = start(&hub, &path).err().expect("no room to open it");
        assert_eq!(yo::product_problem_of(&error), yo_ui::Problem::StorageFull, "what the person reads: {error:?}");
        only_waits(error, "a start");
        tries += 1;
        std::thread::sleep(Duration::from_secs(1));
    }
    assert!(tries > 10);
    friend.send(my_name(), MessageKind::Yo).unwrap();

    room();
    let me = start(&hub, &path).expect("there is room");
    assert_eq!(me.device_key(), device, "the same device");
    assert_eq!(me.friends().len(), 1, "the same friends");
    if unsent.is_some() {
        me.send(to(&friend), MessageKind::Yo).unwrap();
    }
    for _ in 0..4 {
        yos(me.sync(0).unwrap(), &mut mine);
        me.deliver().unwrap();
        yos(friend.sync(0).unwrap(), &mut theirs);
    }
    assert_eq!(mine.len(), 3, "none lost, none twice: {mine:?}");
    assert_eq!(theirs.len(), 1, "sent once: {theirs:?}");
    assert_eq!(me.own_devices().unwrap().len(), 1, "never registered again");
    let _ = std::fs::remove_file(elsewhere);
}

/// An old install's state (a database with its write-ahead log) that cannot be read for want of room is there, not gone:
/// the one-time sign-in waits. "Missing" let the apps delete it.
#[test]
fn an_old_state_on_a_full_disk_is_not_missing() {
    if !on_a_small_disk("full_disk::an_old_state_on_a_full_disk_is_not_missing") {
        return;
    }
    let path = disk().join("old.sqlite");
    let old = rusqlite::Connection::open(&path).unwrap();
    old.query_row("PRAGMA journal_mode = WAL", [], |_| Ok(())).unwrap();
    old.execute_batch("CREATE TABLE accounts (owner, entry, account_secret)").unwrap();
    drop(old);
    let sources = || {
        let path = path.to_str().unwrap().into();
        vec![yo::LegacySource { path, format: 3, keys: vec![KEY.into()], keys_unavailable: false }]
    };
    let shown = || yo::LegacyShown { username: "Jo".into(), user_id: vec![1; 16], by_passkey: false, by_code: None };
    fill();
    assert!(matches!(yo::legacy_identity(sources()), Err(YoError::Network { .. })));
    let found = yo::legacy_sign_in(None, None, sources(), shown(), None, None);
    assert!(matches!(found, yo::LegacyFound::NotNow));
    room();
    assert!(matches!(yo::legacy_identity(sources()), Ok(None)), "read, and no account in it");
}

/// Which failures leave the state where it is, and which are the state's own.
#[test]
fn a_storage_in_the_way_is_no_damage() {
    let save = |kind: &str| YoError::Save { message: kind.into() };
    // Full, its shared memory file not made (24 Dec) or not grown, not opened, locked, an I/O error, another's turn.
    for kind in ["Full", "Io/4618", "Io/4874", "Io/14", "Io/10", "Io/1544", "Io", "Busy", "Sqlite/7"] {
        assert!(yo::storage_in_the_way(&save(kind)), "{kind}");
    }
    assert!(yo::storage_in_the_way(&save(yo_core::statedb::TURN_ENDED)));
    for damaged in [save("InvalidDatabase"), save("UnsupportedVersion"), save("Constraint"), YoError::State] {
        assert!(!yo::storage_in_the_way(&damaged), "{damaged:?}");
    }
    assert!(!yo::storage_in_the_way(&YoError::Replaced));
}
