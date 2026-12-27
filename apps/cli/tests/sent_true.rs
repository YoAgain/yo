//! `yo send` says "sent" only of what the hub took: to somebody new, by name, while the hub limits (`429`), a Yo waits
//! under a user id no name leads to here yet.

mod common;

use common::*;
use oy_hub::config::{Config, Limits};
use serde_json::{json, Value};
use std::io::{BufRead, BufReader, Write};
use std::os::unix::net::UnixStream;
use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;
use yo_core::{Client, Content};

/// Where the hub refuses: the new person's keys, or the Yo itself.
type Limit = (&'static str, fn(&mut Limits));
const PREKEYS: Limit = ("prekeys", |limits| limits.lookup_per_device_day = 0);
const POST: Limit = ("post", |limits| limits.request_recipients_per_sender = 1);
const LIMITS: [Limit; 2] = [PREKEYS, POST];

struct Scene {
    yo: Yo,
    me: String,
    db: PathBuf,
    hub: Option<TestHub>,
    http: Arc<Http>,
    alice: Client,
    name: String,
}

fn hub(db: &std::path::Path, limit: impl FnOnce(&mut Limits)) -> TestHub {
    let mut config = Config::for_tests();
    config.db_path = db.display().to_string();
    limit(&mut config.limits);
    TestHub::start_with(config, "127.0.0.1:0")
}

/// Somebody whose key the hub knows: whoever does not have it writes a request.
fn known(http: Arc<Http>) -> Client {
    let mut client = register(http, &username(name_number()), None);
    client.sync(0).unwrap();
    client.maintenance().unwrap();
    client
}

impl Scene {
    fn new(limit: Limit) -> Scene {
        let db = state_dir();
        let hub = hub(&db, limit.1);
        let yo = Yo::new(&hub);
        let me = yo.ok(&["register", &format!("Sent{}", name_number())])["user"].as_str().unwrap().to_owned();
        let http = Http::new(hub.url());
        let alice = known(http.clone());
        let name = alice.username().unwrap().to_owned();
        if limit.0 == POST.0 {
            // The one new person this account may write to now.
            assert_eq!(yo.ok(&["send", known(Http::new(hub.url())).username().unwrap()]), json!({ "sent": true }));
        }
        Scene { yo, me, db, hub: Some(hub), http, alice, name }
    }

    /// The hub limits no more. A request's time to wait stays, but ends with their key: she adds this account.
    fn unlimited(&mut self, limit: Limit) {
        self.hub.take().unwrap().stop();
        let hub = hub(&self.db, |_| {});
        self.yo.hub = hub.url();
        *self.http.base.write().unwrap() = hub.url();
        self.hub = Some(hub);
        if limit.0 == POST.0 {
            self.alice.set_friend(&self.me, None, None).unwrap();
            self.alice.send(&self.me, Content::Yo).unwrap();
        }
    }

    /// Yos, and the keys that go beside them.
    fn waiting(&self) -> u64 {
        self.yo.ok(&["status"])["waiting"].as_u64().unwrap()
    }

    fn seen(&mut self) -> usize {
        echoes(&mut self.alice, &self.me, None, Duration::from_millis(800)).len()
    }
}

impl Drop for Scene {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.yo.state);
        let _ = std::fs::remove_file(&self.db);
    }
}

#[track_caller]
fn waits(answer: &Value) {
    assert_eq!(answer["sent"], false, "{answer}");
    assert!(["rate_limited", "roster", "sending"].contains(&answer["waiting"].as_str().unwrap()), "{answer}");
}

/// A command to a listener, under an id: its code and answer.
fn asked(yo: &Yo, id: &str, command: &[&str]) -> (i64, Value) {
    let stream = UnixStream::connect(control_socket(&yo.state)).unwrap();
    writeln!(&stream, "{}", json!({ "id": id, "command": command })).unwrap();
    let mut line = String::new();
    BufReader::new(&stream).read_line(&mut line).unwrap();
    let answer: Value = serde_json::from_str(&line).unwrap();
    (answer["code"].as_i64().unwrap(), answer["out"].clone())
}

fn listening(yo: &Yo) -> Process {
    let mut command = yo.command();
    command.arg("listen");
    let (process, mut out) = Process::spawn_piped(command);
    assert_eq!(next_line(&mut out)["type"], "ready");
    std::thread::spawn(move || out.lines().for_each(drop));
    process
}

/// By name, in any spelling, again and again, and on a terminal: each waits and says so. A script that goes on after
/// it is safe: each goes with a later command, once.
#[test]
fn a_yo_to_somebody_new_that_waits_is_never_sent() {
    for limit in LIMITS {
        let mut scene = Scene::new(limit);
        let name = scene.name.clone();
        waits(&scene.yo.ok(&["send", &name]));
        assert!(scene.waiting() > 0, "{}", limit.0);
        waits(&scene.yo.ok(&["--json", "send", &format!("@{}", name.to_lowercase())]));
        waits(&scene.yo.ok(&["send", &name, "--as-request"]));
        waits(&scene.yo.ok(&["send", scene.alice.user_id()]));
        let mut command = scene.yo.command();
        command.args(["send", &name]).env("NO_COLOR", "1");
        let mut terminal = Terminal::open(command, 100, 24);
        assert_eq!(terminal.process.exit_within(Duration::from_secs(60)), Some(0));
        terminal.wait_for("\n");
        let said = terminal.written();
        assert!(said.contains("Not sent yet") && !said.contains("Sent Yo"), "{}: {said}", limit.0);
        assert_eq!(scene.seen(), 0, "{}", limit.0);

        scene.unlimited(limit);
        scene.yo.ok(&["sync", "--wait", "1"]);
        scene.yo.ok(&["sync"]);
        assert_eq!(scene.seen(), 5, "{}: each once", limit.0);
        assert_eq!(scene.yo.ok(&["send", &name]), json!({ "sent": true }));
        assert_eq!(scene.seen(), 1, "{}", limit.0);
    }
}

/// The same through a listener, asked again under its id: it waits, until it went, once.
#[test]
fn a_yo_to_somebody_new_waits_in_a_listener_too() {
    for limit in LIMITS {
        let mut scene = Scene::new(limit);
        let name = scene.name.clone();
        let listener = listening(&scene.yo);
        for _ in 0..3 {
            let (code, answer) = asked(&scene.yo, "one", &["send", &name]);
            assert_eq!(code, 0, "{}: {answer}", limit.0);
            waits(&answer);
        }
        // Another one: it waits too, or the name cannot be asked now, which is an error and queues nothing.
        let before = scene.waiting();
        let (code, answer) = scene.yo.run(&["send", &name]);
        let yos = match code {
            0 => {
                waits(&answer);
                2
            }
            _ => {
                assert_eq!((code, &answer["retryable"]), (1, &json!(true)), "{answer}");
                assert_eq!(scene.waiting(), before, "{}", limit.0);
                1
            }
        };
        assert_eq!(scene.seen(), 0, "{}", limit.0);
        drop(listener);
        // Another process, which knows nothing but the state.
        let listener = listening(&scene.yo);
        let (code, answer) = asked(&scene.yo, "one", &["send", &name]);
        assert_eq!(code, 0, "{}: {answer}", limit.0);
        waits(&answer);
        drop(listener);

        scene.unlimited(limit);
        scene.yo.ok(&["sync", "--wait", "1"]);
        scene.yo.ok(&["sync"]);
        let _listener = listening(&scene.yo);
        assert_eq!(asked(&scene.yo, "one", &["send", &name]), (0, json!({ "sent": true })), "{}", limit.0);
        assert_eq!(scene.seen(), yos, "{}: each once", limit.0);
        scene.yo.ok(&["send", &name]);
        assert_eq!(scene.seen(), 1, "{}: only the new one", limit.0);
    }
}

/// A photo and a group with somebody new: an error, or it waits; never "sent".
#[test]
fn a_photo_or_a_group_with_somebody_new_is_never_sent_while_limited() {
    for limit in LIMITS {
        let mut scene = Scene::new(limit);
        let name = scene.name.clone();
        let file = scene.yo.state.join("photo.jpg");
        std::fs::write(&file, picture_of(3000)).unwrap();
        let (code, answer) = scene.yo.run(&["send", &name, "--photo", file.to_str().unwrap()]);
        assert!(code != 0 || answer["sent"] == false, "{}: {answer}", limit.0);
        let (code, made) = scene.yo.run(&["groups", "create", "Duo", &name]);
        if code == 0 {
            let group = format!("group:{}", made["group"].as_str().unwrap());
            let (code, answer) = scene.yo.run(&["send", &group]);
            assert!(code != 0 || answer["sent"] == false, "{}, the group: {answer}", limit.0);
        }
        assert_eq!(scene.seen(), 0, "{}", limit.0);
    }
}
