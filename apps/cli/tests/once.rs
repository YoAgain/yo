//! What a command sends or makes, it does once, wherever the process that had it is killed.

mod common;

use common::*;
use serde_json::{json, Value};
use std::io::{BufRead, BufReader, Write};
use std::os::unix::net::{UnixListener, UnixStream};
use std::process::{Child, Command, Stdio};
use std::time::{Duration, Instant};
use yo_core::{Client, Content};

/// Every step at which a listener can end with a command (`once::die_at`): the save is the one that has its id.
const STEPS: [&str; 5] = ["begun", "before the save", "after the save", "the hub has it", "carried out"];
const QUIET: Duration = Duration::from_millis(800);

fn account(hub: &TestHub) -> (Yo, String) {
    let yo = Yo::new(hub);
    let me = yo.ok(&["register", &format!("Once{}", random_u64() % 1_000_000)]);
    let me = me["user"].as_str().unwrap().to_owned();
    (yo, me)
}

/// `yo listen`, ready, that ends as if killed when a command comes to `step`.
fn listening(yo: &Yo, step: Option<&str>) -> Process {
    let mut command = yo.command();
    command.arg("listen");
    if let Some(step) = step {
        command.env("YO_DIE_AT", step);
    }
    let (process, mut out) = Process::spawn_piped(command);
    assert_eq!(next_line(&mut out)["type"], "ready");
    // Its lines go on being read, else it ends with its reader.
    std::thread::spawn(move || out.lines().for_each(drop));
    process
}

fn started(mut command: Command) -> Child {
    command.stdin(Stdio::null()).stdout(Stdio::piped()).stderr(Stdio::piped()).spawn().unwrap()
}

fn ended(child: Child) -> (i32, Value) {
    let out = child.wait_with_output().unwrap();
    let text = if out.status.success() { out.stdout } else { out.stderr };
    let text = String::from_utf8_lossy(&text).into_owned();
    let json = serde_json::from_str(text.lines().last().unwrap_or("null")).unwrap_or(Value::Null);
    (out.status.code().unwrap_or(-1), json)
}

/// `args` run while a listener has the directory that is killed at `step`: the CLI goes on by itself, or with the
/// listener started again at once (as systemd does).
fn killed_at(yo: &Yo, step: &str, again: bool, args: &[&str]) -> (i32, Value) {
    let mut listener = listening(yo, Some(step));
    let mut command = yo.command();
    command.args(args);
    let command = started(command);
    assert!(listener.exit_within(Duration::from_secs(30)).is_none(), "{args:?}: ended by itself, not killed");
    assert!(!listener.running(), "{args:?} never came to {step:?}");
    let next = again.then(|| {
        let mut command = yo.command();
        command.arg("listen").stdout(Stdio::null());
        Process::spawn(command)
    });
    let answer = ended(command);
    drop(next);
    answer
}

fn seen(client: &mut Client, from: &str, group: Option<&str>) -> Vec<(Content, Option<Vec<u8>>)> {
    echoed(client, from, group, QUIET)
}

#[test]
fn a_yo_goes_once_wherever_the_listener_is_killed() {
    let hub = TestHub::start();
    let (yo, me) = account(&hub);
    let mut alice = someone(&hub);
    yo.ok(&["send", alice.user_id()]);
    assert_eq!(seen(&mut alice, &me, None).len(), 1);
    for step in STEPS {
        for again in [false, true] {
            let (code, answer) = killed_at(&yo, step, again, &["send", alice.user_id()]);
            assert_eq!((code, &answer["sent"]), (0, &json!(true)), "killed at {step:?}, again {again}: {answer}");
            assert_eq!(seen(&mut alice, &me, None).len(), 1, "killed at {step:?}, again {again}");
        }
    }
    // Two commands are two Yos.
    yo.ok(&["send", alice.user_id()]);
    yo.ok(&["send", alice.user_id()]);
    assert_eq!(seen(&mut alice, &me, None).len(), 2);
    let _ = std::fs::remove_dir_all(&yo.state);
}

#[test]
fn a_photo_and_a_groups_yo_go_once_wherever_the_listener_is_killed() {
    let hub = TestHub::start();
    let (yo, me) = account(&hub);
    let (mut alice, bob) = (someone(&hub), someone(&hub));
    let photo = picture_of(3000);
    let file = yo.state.join("photo.jpg");
    std::fs::write(&file, &photo).unwrap();
    let group = yo.ok(&["groups", "create", "Trio", alice.user_id(), bob.user_id()]);
    let group = group["group"].as_str().unwrap().to_owned();
    let _ = alice.sync(0).unwrap();
    alice.acknowledge_events();
    for step in STEPS {
        let to = alice.user_id().to_owned();
        let (code, answer) = killed_at(&yo, step, true, &["send", &to, "--photo", file.to_str().unwrap()]);
        assert_eq!(code, 0, "photo, killed at {step:?}: {answer}");
        let got = seen(&mut alice, &me, None);
        assert!(matches!(got.as_slice(), [(Content::Photo(_), Some(b))] if *b == photo), "{step:?}: {}", got.len());

        let (code, answer) = killed_at(&yo, step, false, &["send", &format!("group:{group}")]);
        assert_eq!(code, 0, "group, killed at {step:?}: {answer}");
        assert_eq!(seen(&mut alice, &me, Some(&group)).len(), 1, "group, killed at {step:?}");
    }
    let _ = std::fs::remove_dir_all(&yo.state);
}

#[test]
fn a_group_is_made_and_left_once_wherever_the_listener_is_killed() {
    let hub = TestHub::start();
    let (yo, _) = account(&hub);
    let mut alice = someone(&hub);
    let steps = STEPS.iter().filter(|s| **s != "the hub has it");
    for (made, step) in steps.enumerate() {
        let (code, answer) = killed_at(&yo, step, made % 2 == 0, &["groups", "create", "Duo", alice.user_id()]);
        assert_eq!(code, 0, "killed at {step:?}: {answer}");
        let groups = yo.ok(&["groups"]);
        let groups = groups.as_array().unwrap();
        assert_eq!(groups.len(), made + 1, "killed at {step:?}: {groups:?}");
        assert!(groups.iter().any(|g| g["group"] == answer["group"] || g["id"] == answer["group"]), "{answer}");
        // Every member sees it, at the latest with the first Yo in it.
        yo.ok(&["send", &format!("group:{}", answer["group"].as_str().unwrap())]);
        let begun = Instant::now();
        while alice.groups().len() <= made && begun.elapsed() < Duration::from_secs(20) {
            let _ = alice.sync(1).unwrap();
            alice.acknowledge_events();
        }
        assert_eq!(alice.groups().len(), made + 1, "told, killed at {step:?}, after {:?}", begun.elapsed());
    }
    let id = alice.groups()[0].id.clone();
    let (code, answer) = killed_at(&yo, "carried out", false, &["groups", "leave", &id]);
    assert_eq!((code, &answer["done"]), (0, &json!(true)), "{answer}");
    let _ = std::fs::remove_dir_all(&yo.state);
}

/// What only sets a state is no error the second time, and holds.
#[test]
fn what_sets_a_state_holds_and_is_no_error_wherever_the_listener_is_killed() {
    let hub = TestHub::start();
    let (yo, _) = account(&hub);
    let alice = someone(&hub);
    let name = alice.username().unwrap().to_owned();
    let friends = |yo: &Yo| yo.ok(&["friends"]).as_array().unwrap().clone();
    for step in ["begun", "carried out"] {
        assert_eq!(killed_at(&yo, step, false, &["add", &name]).0, 0, "{step}");
        assert_eq!(friends(&yo).len(), 1, "{step}");
        assert_eq!(killed_at(&yo, step, true, &["block", &name]).0, 0, "{step}");
        assert_eq!(friends(&yo)[0]["blocked"], true, "{step}");
        assert_eq!(killed_at(&yo, step, false, &["unblock", &name]).0, 0, "{step}");
        assert_eq!(friends(&yo)[0]["blocked"], false, "{step}");
        let (code, answer) = killed_at(&yo, step, true, &["remove", &name]);
        assert_eq!(code, 0, "{step}: {answer}");
        assert!(friends(&yo).is_empty(), "{step}");
    }
    let _ = std::fs::remove_dir_all(&yo.state);
}

/// A listener of before ids, played: it has the directory, refuses what is no list of words, and ends with a command
/// without an answer. That command may be done or not: said so, and not run again.
#[test]
fn no_answer_from_a_listener_of_before_is_an_unknown_outcome() {
    let hub = TestHub::start();
    let (yo, me) = account(&hub);
    let mut alice = someone(&hub);
    let lock = std::fs::OpenOptions::new().write(true).open(yo.state.join("lock")).unwrap();
    lock.try_lock().unwrap();
    let socket = control_socket(&yo.state);
    let _ = std::fs::remove_file(&socket);
    std::fs::create_dir_all(socket.parent().unwrap()).unwrap();
    let old = UnixListener::bind(&socket).unwrap();
    let to = alice.user_id().to_owned();
    let mut command = yo.command();
    command.args(["send", &to]);
    let command = started(command);
    let read = |stream: &UnixStream| {
        let mut line = String::new();
        BufReader::new(stream).read_line(&mut line).unwrap();
        serde_json::from_str::<Value>(&line).unwrap()
    };
    let (stream, _) = old.accept().unwrap();
    let first = read(&stream);
    if first.is_object() {
        let refused = json!({ "error": "not here: register and listen run on their own", "retryable": false });
        writeln!(&stream, "{}", json!({ "code": 2, "out": refused })).unwrap();
        drop(stream);
        let (stream, _) = old.accept().unwrap();
        assert_eq!(read(&stream), json!(["send", to]));
    } else {
        assert_eq!(first, json!(["send", to]));
        drop(stream);
    }
    // It ends: the directory is free.
    drop(old);
    let _ = std::fs::remove_file(&socket);
    drop(lock);
    let begun = Instant::now();
    let (code, answer) = ended(command);
    assert_eq!((code, &answer["outcome"], &answer["retryable"]), (6, &json!("unknown"), &json!(false)), "{answer}");
    assert!(begun.elapsed() < Duration::from_secs(5));
    assert!(yos_until_quiet(&mut alice, QUIET).is_empty(), "not sent on a guess, from {me}");
    let _ = std::fs::remove_dir_all(&yo.state);
}

/// Things being as asked is the first try's doing only if there was one, and only if the command says just that.
#[test]
fn a_failure_after_a_listener_was_killed_stays_one() {
    let hub = TestHub::start();
    let (yo, _) = account(&hub);
    let (code, answer) = killed_at(&yo, "begun", false, &["block", "nobody.there"]);
    assert_ne!(code, 0, "{answer}");
    let (code, answer) = yo.run(&["remove", "nobody.there"]);
    assert_eq!((code, &answer["error"]), (1, &json!("no such friend")));
    let _ = std::fs::remove_dir_all(&yo.state);
}

/// An id that cannot be kept is refused, and nothing is sent.
#[test]
fn a_bad_id_is_refused() {
    let hub = TestHub::start();
    let (yo, me) = account(&hub);
    let mut alice = someone(&hub);
    let _listener = listening(&yo, None);
    for id in [json!(""), json!("x".repeat(129)), json!(1)] {
        let stream = UnixStream::connect(control_socket(&yo.state)).unwrap();
        writeln!(&stream, "{}", json!({ "id": id, "command": ["send", alice.user_id()] })).unwrap();
        let mut line = String::new();
        BufReader::new(&stream).read_line(&mut line).unwrap();
        assert_eq!(serde_json::from_str::<Value>(&line).unwrap()["code"], 2, "{line}");
    }
    assert!(echoes(&mut alice, &me, None, QUIET).is_empty());
    let _ = std::fs::remove_dir_all(&yo.state);
}

/// An id asked for again, also through the next listener and by two at once, is one Yo.
#[test]
fn an_id_is_carried_out_once_however_often_it_is_asked_for() {
    let hub = TestHub::start();
    let (yo, me) = account(&hub);
    let mut alice = someone(&hub);
    let request = json!({ "id": "one", "command": ["send", alice.user_id()] });
    let ask = |socket: &std::path::Path| {
        let stream = UnixStream::connect(socket).unwrap();
        writeln!(&stream, "{request}").unwrap();
        let mut line = String::new();
        BufReader::new(&stream).read_line(&mut line).unwrap();
        serde_json::from_str::<Value>(&line).unwrap()
    };
    for _ in 0..2 {
        let listener = listening(&yo, None);
        let socket = control_socket(&yo.state);
        let answers: Vec<Value> = std::thread::scope(|scope| {
            let asked: Vec<_> = (0..4).map(|_| scope.spawn(|| ask(&socket))).collect();
            asked.into_iter().map(|a| a.join().unwrap()).collect()
        });
        assert!(answers.iter().all(|a| a["out"]["sent"] == true), "{answers:?}");
        drop(listener);
    }
    assert_eq!(seen(&mut alice, &me, None).len(), 1);
    let _ = std::fs::remove_dir_all(&yo.state);
}

/// `yo serve` as a service's host uses it: killed at any step of a Yo, started again and asked again under the id, the
/// Yo goes once, and the answer has the id.
#[test]
fn a_services_yo_goes_once_wherever_yo_serve_is_killed() {
    let hub = TestHub::start();
    let mut yo = Yo::new(&hub);
    // Its account inside the root it serves; short, a socket's path is.
    let root = std::env::temp_dir().join(format!("yo-serve-{}", random_u64() % 1_000_000));
    yo.state = root.join("bot/account");
    std::fs::create_dir_all(root.join("bot")).unwrap();
    let me = yo.ok(&["register", &format!("Bot{}", random_u64() % 1_000_000)])["user"].as_str().unwrap().to_owned();
    let mut alice = someone(&hub);
    yo.ok(&["send", alice.user_id()]);
    assert_eq!(seen(&mut alice, &me, None).len(), 1);
    let socket = root.join("serve.sock");
    let serving = |step: Option<&str>| {
        let _ = std::fs::remove_file(&socket);
        let mut command = yo.command();
        command.arg("serve").arg(&socket).arg("--root").arg(&root);
        if let Some(step) = step {
            command.env("YO_DIE_AT", step);
        }
        let process = Process::spawn(command);
        let begun = Instant::now();
        while UnixStream::connect(&socket).is_err() {
            assert!(begun.elapsed() < Duration::from_secs(20), "yo serve did not start");
            std::thread::sleep(Duration::from_millis(20));
        }
        process
    };
    let env: serde_json::Map<String, Value> = (yo.command().get_envs())
        .filter_map(|(k, v)| Some((k.to_str()?.to_owned(), json!(v?.to_str()?))))
        .filter(|(k, _)| k != "YO_STATE" && k != "YO_BIN")
        .collect();
    for step in STEPS {
        let request =
            json!({ "state": yo.state, "env": env, "id": format!("bot-{step}"), "command": ["send", alice.user_id()] });
        let ask = || {
            let stream = UnixStream::connect(&socket).unwrap();
            writeln!(&stream, "{request}").unwrap();
            let mut line = String::new();
            let _ = BufReader::new(&stream).read_line(&mut line);
            serde_json::from_str::<Value>(&line).unwrap_or(Value::Null)
        };
        let killed = serving(Some(step));
        assert_eq!(ask(), Value::Null, "ended at {step:?}");
        drop(killed);
        let _again = serving(None);
        let answer = ask();
        assert_eq!((&answer["out"]["sent"], &answer["id"]), (&json!(true), &request["id"]), "{step:?}: {answer}");
        assert_eq!(seen(&mut alice, &me, None).len(), 1, "{step:?}");
    }
    let _ = std::fs::remove_dir_all(&root);
}

/// `yo`'s account and a friend who hold each other's old key: both made a new one while the friend had blocked the
/// account, so neither could tell.
fn parted(hub: &TestHub) -> (Yo, String, Client) {
    let (yo, me) = account(hub);
    let (mut alice, bob) = (someone(hub), someone(hub));
    yo.ok(&["friends", "add", alice.user_id()]);
    yo.ok(&["send", alice.user_id()]);
    assert_eq!(seen(&mut alice, &me, None).len(), 1);
    alice.accept(&me).unwrap();
    alice.send(&me, Content::Yo).unwrap();
    yo.ok(&["sync", "--wait", "2"]);
    alice.set_blocked(&me, true).unwrap();
    yo.ok(&["send", bob.user_id()]);
    yo.ok(&["block", bob.user_id()]);
    alice.set_blocked(&me, false).unwrap();
    (yo, me, alice)
}

#[test]
fn a_yo_goes_as_a_request_only_when_told_so_and_once() {
    let hub = TestHub::start();
    // Never by itself: it waits for their key.
    let (yo, _, alice) = parted(&hub);
    let waits = yo.ok(&["send", alice.user_id()]);
    assert_eq!((&waits["sent"], &waits["waiting"]), (&json!(false), &json!("their_key")), "{waits}");
    let _ = std::fs::remove_dir_all(&yo.state);

    // Told so, under one id however often: once.
    let (yo, me, mut alice) = parted(&hub);
    let request = json!({ "id": "one", "command": ["send", alice.user_id(), "--as-request"] });
    let listener = listening(&yo, None);
    let socket = control_socket(&yo.state);
    for _ in 0..3 {
        let stream = UnixStream::connect(&socket).unwrap();
        writeln!(&stream, "{request}").unwrap();
        let mut line = String::new();
        BufReader::new(&stream).read_line(&mut line).unwrap();
        assert_eq!(serde_json::from_str::<Value>(&line).unwrap()["out"]["sent"], true, "{line}");
    }
    drop(listener);
    assert_eq!(seen(&mut alice, &me, None).len(), 1);
    let _ = std::fs::remove_dir_all(&yo.state);

    // Its process killed between the save and the word that it may go as a request, or later: once too.
    for step in ["before the save", "after the save", "the hub has it", "carried out"] {
        let (yo, me, mut alice) = parted(&hub);
        let (code, answer) = killed_at(&yo, step, false, &["send", "--as-request", alice.user_id()]);
        assert_eq!((code, &answer["sent"]), (0, &json!(true)), "killed at {step:?}: {answer}");
        assert_eq!(seen(&mut alice, &me, None).len(), 1, "killed at {step:?}");
        let _ = std::fs::remove_dir_all(&yo.state);
    }
}

#[test]
fn a_groups_yo_is_no_request_nor_is_one_a_friends_key_takes() {
    let mut config = oy_hub::config::Config::for_tests();
    config.limits.requests_per_pair = 3;
    let hub = TestHub::start_with(config, "127.0.0.1:0");
    let (yo, me) = account(&hub);
    let mut alice = someone(&hub);
    let group = yo.ok(&["groups", "create", "Duo", alice.user_id()]);
    let to = format!("group:{}", group["group"].as_str().unwrap());
    let (code, answer) = yo.run(&["send", &to, "--as-request"]);
    assert_eq!(code, 2, "{answer}");
    assert!(answer["error"].as_str().unwrap().contains("for one person"), "{answer}");
    assert_eq!(yo.ok(&["status"])["waiting"], 0);
    // Between friends whose keys work the option changes nothing: sealed, so no limit on requests holds it.
    yo.ok(&["send", alice.user_id()]);
    alice.sync(1).unwrap();
    alice.acknowledge_events();
    alice.accept(&me).unwrap();
    alice.send(&me, Content::Yo).unwrap();
    yo.ok(&["sync", "--wait", "2"]);
    for i in 0..6 {
        assert_eq!(yo.ok(&["send", alice.user_id(), "--as-request"])["sent"], true, "Yo {i}");
    }
    assert_eq!(seen(&mut alice, &me, None).len(), 6);
    let _ = std::fs::remove_dir_all(&yo.state);
}
