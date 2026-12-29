//! `yo` as the operator and the bots run it: against a hub in-process, people as core clients.

mod common;

use common::*;
use std::sync::Arc;
use std::time::Duration;
use yo_core::SendYo;
use yo_core::{Client, Content, Push};

#[test]
fn register_add_send_and_receive_once() {
    let hub = TestHub::start();
    let yo = Yo::new(&hub);
    let name = format!("Cli{}", name_number());
    assert_eq!(yo.run(&["whoami"]).0, 4, "nothing registered yet");
    let me = yo.ok(&["register", &name]);
    assert_eq!(me["username"], name.as_str());
    for file in ["account", "key", "state.sqlite"] {
        let mode =
            std::os::unix::fs::PermissionsExt::mode(&std::fs::metadata(yo.state.join(file)).unwrap().permissions());
        assert_eq!(mode & 0o777, 0o600, "{file}");
    }
    let (code, error) = yo.run(&["register", "Other"]);
    assert_eq!(code, 1);
    assert!(error["error"].as_str().unwrap().contains("already signed up"), "{error}");
    assert_eq!(yo.ok(&["whoami"])["user"], me["user"]);

    let mut alice = someone(&hub);
    let alice_name = alice.username().unwrap().to_owned();
    assert_eq!(yo.ok(&["whois", &alice_name.to_lowercase()])["user"], alice.user_id());
    assert_eq!(yo.ok(&["add", &alice_name])["user"], alice.user_id());
    let friends = yo.ok(&["friends"]);
    assert_eq!(friends[0]["user"], alice.user_id(), "{friends}");
    yo.ok(&["send", &alice_name]);
    assert_eq!(yos_until_quiet(&mut alice, Duration::from_millis(500)), [me["user"].as_str().unwrap()]);

    // A Yo and a photo to it: `sync` hands them out once, the photo with its reference.
    let photo_bytes = picture_of(3000);
    let me_user = me["user"].as_str().unwrap();
    alice.send_yo(me_user).unwrap();
    let fetches = alice.media_fetches(me_user).unwrap();
    let photo = uploaded(&mut alice, &photo_bytes, fetches);
    alice.send(me_user, Content::Photo(photo)).unwrap();
    let events = yo.ok(&["sync", "--wait", "1"]);
    let messages: Vec<_> = events.as_array().unwrap().iter().filter(|e| e["type"] == "message").collect();
    assert_eq!(messages.len(), 2, "{events}");
    assert_eq!((messages[0]["content"].as_str(), messages[0]["from"].as_str()), (Some("yo"), Some(alice.user_id())));
    assert_eq!(messages[1]["reply_to"], alice.user_id());
    let reference = messages[1]["media"]["ref"].as_str().unwrap().to_owned();
    assert!(yo.ok(&["sync"]).as_array().unwrap().iter().all(|e| e["type"] != "message"), "handed out once");
    // `sync --drain-media`: the photo handed out without its key (fetched into nothing, never opened).
    let fetches = alice.media_fetches(me_user).unwrap();
    let drained = uploaded(&mut alice, &photo_bytes, fetches);
    alice.send(me_user, Content::Photo(drained)).unwrap();
    let events = yo.ok(&["sync", "--wait", "1", "--drain-media"]);
    let photos: Vec<_> = events.as_array().unwrap().iter().filter(|e| e["content"] == "photo").collect();
    assert_eq!(photos.len(), 1, "{events}");
    assert!(photos[0]["media"]["ref"].is_null(), "{events}");
    assert_eq!(yo.run(&["sync", "--drain-media", "--wait"]).0, 2);
    assert_eq!(yo.ok(&["status"])["contacts"], 1);

    // The photo back as it came, sealed anew, its reference on stdin only (never an argument); no video from a file.
    assert_eq!(yo.run(&["send", alice.user_id(), "--media", &reference]).0, 2);
    assert_eq!(yo.run(&["send", alice.user_id(), "--video", "clip.mp4", "--duration-ms", "1000"]).0, 2);
    assert_eq!(yo.run_with(&["send", alice.user_id(), "--media", "-"], &reference).0, 0);
    let (_, pictures) = answers_until_quiet(&mut alice, Duration::from_millis(800));
    assert_eq!(pictures, std::slice::from_ref(&photo_bytes));
    let mut with_exif = photo_bytes[..2].to_vec();
    with_exif.extend_from_slice(&[0xFF, 0xE1, 0x00, 0x08, b'E', b'x', b'i', b'f', 0, 0]);
    with_exif.extend_from_slice(&photo_bytes[2..]);
    let file = yo.state.join("photo.jpg");
    std::fs::write(&file, with_exif).unwrap();
    yo.ok(&["send", &alice_name, "--photo", file.to_str().unwrap()]);
    let (_, pictures) = answers_until_quiet(&mut alice, Duration::from_millis(800));
    assert_eq!(pictures, [photo_bytes]);
    std::fs::write(&file, b"not a jpeg").unwrap();
    assert_eq!(yo.run(&["send", &alice_name, "--photo", file.to_str().unwrap()]).0, 1);
    assert_eq!(yo.run(&["send", &alice_name, "--bogus", "x"]).0, 2);
    let _ = std::fs::remove_dir_all(&yo.state);
}

/// While `yo listen` runs, the other commands run in it (its control socket); events come as JSON lines, a group's
/// with the group to answer into.
#[test]
fn commands_run_in_the_listener_while_it_listens() {
    let hub = TestHub::start();
    let yo = Yo::new(&hub);
    let me = yo.ok(&["register", &format!("Lis{}", name_number())]);
    let me = me["user"].as_str().unwrap().to_owned();
    let mut alice = someone(&hub);
    let bob = someone(&hub);
    let mut command = yo.command();
    command.arg("listen");
    let (listener, mut out) = Process::spawn_piped(command);
    let ready = next_line(&mut out);
    assert_eq!((ready["type"].as_str(), ready["user"].as_str()), (Some("ready"), Some(me.as_str())));

    alice.send_yo(&me).unwrap();
    let line = loop {
        let line = next_line(&mut out);
        if line["type"] == "message" {
            break line;
        }
    };
    assert_eq!((line["from"].as_str(), line["content"].as_str()), (Some(alice.user_id()), Some("yo")));
    let status = yo.ok(&["status"]);
    assert_eq!(status["listening"], true, "{status}");
    // What the CLI makes is its user's alone (umask 077): the socket (its mode is the umask's), the database, and
    // SQLite's files beside it while they are there (SQLite deletes them when the last connection closes, and the
    // listener opens its connection again after a failed step: not there at every moment).
    for (name, always) in
        [("control.sock", true), ("state.sqlite", true), ("state.sqlite-wal", false), ("state.sqlite-shm", false)]
    {
        // The socket where yo puts it: in the directory, or elsewhere when its path is long (as the random name may
        // make it here: in the directory then, the test looked for it in vain, about one run in three).
        let path = if name == "control.sock" { control_socket(&yo.state) } else { yo.state.join(name) };
        match std::fs::metadata(&path) {
            Ok(meta) => assert_eq!(std::os::unix::fs::MetadataExt::mode(&meta) & 0o077, 0, "{name}"),
            Err(error) => assert!(!always, "{name}: {error}"),
        }
    }
    assert_eq!(yo.run(&["sync"]).0, 1, "the listener has the events");
    yo.ok(&["send", alice.user_id()]);
    assert_eq!(yos_until_quiet(&mut alice, Duration::from_millis(500)), std::slice::from_ref(&me));

    let group = yo.ok(&["groups", "create", "Trio", alice.username().unwrap(), bob.user_id()]);
    let group = group["group"].as_str().unwrap().to_owned();
    let groups = yo.ok(&["groups"]);
    assert_eq!(groups[0]["members"].as_array().unwrap().len(), 3, "{groups}");
    let _ = alice.sync(0).unwrap();
    alice.acknowledge_events();
    alice.send_group(&group, Content::Yo).unwrap();
    let line = loop {
        let line = next_line(&mut out);
        if line["type"] == "message" {
            break line;
        }
    };
    assert_eq!(line["group"], group.as_str());
    assert_eq!(line["reply_to"], format!("group:{group}"));
    yo.ok(&["send", &format!("group:{group}")]);
    let got = echoed(&mut alice, &me, Some(&group), Duration::from_millis(500));
    assert_eq!(got, [(Content::Yo, None)]);
    // A photo into the group: uploaded for its members' fetches, the sessions with them opened first.
    let photo = picture_of(2000);
    let file = yo.state.join("group.jpg");
    std::fs::write(&file, &photo).unwrap();
    yo.ok(&["send", &format!("group:{group}"), "--photo", file.to_str().unwrap()]);
    let got = echoed(&mut alice, &me, Some(&group), Duration::from_millis(500));
    assert!(matches!(got.as_slice(), [(Content::Photo(_), Some(bytes))] if *bytes == photo), "{got:?}");
    yo.ok(&["groups", "leave", &group]);
    assert!(yo.ok(&["groups"])[0]["left"].as_bool().unwrap());

    // Stopped hard: the directory is free again, the account as it was.
    drop(listener);
    assert_eq!(yo.ok(&["whoami"])["user"], me.as_str());
    let _ = std::fs::remove_dir_all(&yo.state);
}

/// A hub whose groups are smaller than the 20 a client begins with: too many is said with the hub's number, whether the
/// client itself or the hub refused them.
#[test]
fn a_group_too_large_is_refused_with_the_hubs_number() {
    let mut config = oy_hub::config::Config::for_tests();
    config.yo_mut().group_size = 3;
    let hub = TestHub::start_with(config, "127.0.0.1:0");
    let yo = Yo::new(&hub);
    yo.ok(&["register", &format!("Few{}", name_number())]);
    let people: Vec<Client> = (0..3).map(|_| someone(&hub)).collect();
    let ids: Vec<&str> = people.iter().map(|c| c.user_id()).collect();
    let strangers: Vec<String> = (1..=20u32).map(|i| format!("{i:032x}")).collect();
    for members in [strangers.iter().map(String::as_str).collect(), ids.clone()] {
        let (code, said) = yo.run(&[&["groups", "create", "Crowd"][..], &members].concat());
        assert_ne!(code, 0);
        assert!(said["error"].as_str().unwrap().contains("a group has 3 members at most"), "{said}");
    }
    let group = yo.ok(&["groups", "create", "Trio", ids[0], ids[1]]);
    let (_, said) = yo.run(&["groups", "add", group["group"].as_str().unwrap(), ids[2]]);
    assert!(said["error"].as_str().unwrap().contains("a group has 3 members at most"), "{said}");
    // Room for one of two: that one goes in, the other is named with the reason.
    let pair = yo.ok(&["groups", "create", "Pair", ids[0]]);
    let said = yo.ok(&["groups", "add", pair["group"].as_str().unwrap(), ids[1], ids[2]]);
    assert_eq!(said["added"], serde_json::json!([ids[1]]), "{said}");
    assert_eq!(
        (&said["not_added"][0]["user"], &said["not_added"][0]["reason"]),
        (&ids[2].into(), &"group_full".into())
    );
    let _ = std::fs::remove_dir_all(&yo.state);
}

/// `register` never replaces the device of a directory whose state it cannot open (its `key` lost or wrong) unless
/// `--force`.
#[test]
fn register_refuses_a_state_it_cannot_open() {
    let hub = TestHub::start();
    let yo = Yo::new(&hub);
    let name = format!("Keep{}", name_number());
    let me = yo.ok(&["register", &name]);
    let key = std::fs::read(yo.state.join("key")).unwrap();
    std::fs::remove_file(yo.state.join("key")).unwrap();
    let (code, error) = yo.run(&["register", &name]);
    assert_eq!(code, 1, "{error}");
    assert!(!yo.state.join("key").exists(), "no new key made");
    std::fs::write(yo.state.join("key"), [1u8; 32]).unwrap();
    assert_eq!(yo.run(&["register", &name]).0, 1, "a wrong key");
    assert!(yo.state.join("state.sqlite").exists() && !yo.state.join("state.old").exists());
    std::fs::write(yo.state.join("key"), &key).unwrap();
    assert_eq!(yo.ok(&["whoami"])["device"], me["device"]);
    std::fs::write(yo.state.join("key"), [1u8; 32]).unwrap();
    let again = yo.ok(&["register", &name, "--force"]);
    assert_eq!(again["user"], me["user"]);
    assert_ne!(again["device"], me["device"]);
    assert!(yo.state.join("state.old").exists());
    let _ = std::fs::remove_dir_all(&yo.state);
}

/// The device taken over by a new phone of the account: `listen` and the commands end with 3.
#[test]
fn a_device_the_hub_no_longer_knows_exits_3() {
    let hub = TestHub::start();
    let yo = Yo::new(&hub);
    let name = format!("Gone{}", name_number());
    yo.ok(&["register", &name]);
    let alice = someone(&hub);
    let secret: [u8; 32] = std::fs::read(yo.state.join("account")).unwrap().try_into().unwrap();
    Client::register_username(Http::new(hub.url()), &name, Some(secret), None, Push::none()).unwrap();
    assert_eq!(yo.run(&["send", alice.user_id()]).0, 3);
    let mut command = yo.command();
    command.arg("listen");
    let mut listener = Process::spawn(command);
    assert_eq!(listener.exit_within(Duration::from_secs(40)), Some(3));
    let _ = std::fs::remove_dir_all(&yo.state);
}

/// YoGPT's state file of the build before the database (`state`): taken in offline at the first start, the account
/// goes on as the same device with its sessions; the file is kept as `state.v2`.
#[test]
fn the_bots_state_file_of_before_goes_on_as_the_same_device() {
    let hub = TestHub::start();
    let mut bot = someone(&hub);
    let mut pal = someone(&hub);
    pal.send_yo(bot.user_id()).unwrap();
    assert_eq!(yos_until_quiet(&mut bot, Duration::from_millis(300)).len(), 1);
    // One more for it waits at the hub.
    pal.send_yo(bot.user_id()).unwrap();
    // The file as that build wrote it: a list of devices for each contact and outbox item, as the state has them.
    let saved = bot.saved();
    let json = serde_json::to_value(&saved.state).unwrap();
    assert!(json["contacts"].as_object().unwrap().values().all(|c| c["devices"].is_array()));
    let key = [9u8; 32];
    let yo = Yo::new(&hub);
    std::fs::create_dir_all(&yo.state).unwrap();
    std::fs::write(yo.state.join("key"), key).unwrap();
    std::fs::write(yo.state.join("account"), bot.account_secret()).unwrap();
    let blob = yo_core::state::seal_legacy(&serde_json::to_vec(&json).unwrap(), &saved.records, &key);
    std::fs::write(yo.state.join("state"), blob).unwrap();
    let user = bot.user_id().to_owned();
    let device = bot.device_id();
    drop(bot);

    // The dry run (cli/dev/dry-run.sh) on a copy: the same user and device, offline; the directory untouched.
    let script = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("dev/dry-run.sh");
    let dry = std::process::Command::new(script)
        .arg(&yo.state)
        .arg(YO)
        .env("TMPDIR", env!("CARGO_TARGET_TMPDIR"))
        .output()
        .unwrap();
    assert!(dry.status.success(), "{}", String::from_utf8_lossy(&dry.stderr));
    let seen: serde_json::Value = serde_json::from_slice(&dry.stdout).unwrap();
    assert_eq!((seen["user"].as_str(), &seen["device"]), (Some(user.as_str()), &serde_json::json!(device)), "{seen}");
    assert!(String::from_utf8_lossy(&dry.stderr).contains("taken in (state.v2)"));
    assert!(
        yo.state.join("state").exists()
            && !yo.state.join("state.v2").exists()
            && !yo.state.join("state.sqlite").exists()
    );

    assert_eq!(yo.ok(&["whoami"])["user"], user.as_str());
    assert!(!yo.state.join("state").exists() && yo.state.join("state.v2").exists());
    let events = yo.ok(&["sync", "--wait", "1"]);
    let yos = events.as_array().unwrap().iter().filter(|e| e["content"] == "yo").count();
    assert_eq!(yos, 1, "the Yo waiting at the hub opens in the sessions of before: {events}");
    yo.ok(&["send", pal.user_id()]);
    assert_eq!(yos_until_quiet(&mut pal, Duration::from_millis(500)).len(), 1);
    // A second start takes nothing again.
    assert_eq!(yo.ok(&["whoami"])["user"], user.as_str());
    let _ = std::fs::remove_dir_all(&yo.state);
}

/// `listen --manual-ack`: what was handed out comes again after a restart until `yo ack`.
#[test]
fn unacknowledged_events_come_again_until_acked() {
    let hub = TestHub::start();
    let yo = Yo::new(&hub);
    let me = yo.ok(&["register", &format!("Ack{}", name_number())]);
    let me = me["user"].as_str().unwrap().to_owned();
    let mut alice = someone(&hub);
    let listen = || {
        let mut command = yo.command();
        command.args(["listen", "--manual-ack"]);
        let (process, mut out) = Process::spawn_piped(command);
        assert_eq!(next_line(&mut out)["type"], "ready");
        (process, out)
    };
    let message = |out: &mut _| loop {
        let line = next_line(out);
        if line["type"] == "message" {
            return line["sent_at_ms"].as_u64().unwrap();
        }
    };
    alice.send_yo(&me).unwrap();
    let (listener, mut out) = listen();
    let first = message(&mut out);
    drop(listener);
    let (_listener, mut out) = listen();
    assert_eq!(message(&mut out), first, "not acknowledged: again");
    yo.ok(&["ack"]);
    drop(_listener);
    std::thread::sleep(std::time::Duration::from_millis(5));
    alice.send_yo(&me).unwrap();
    let (_listener, mut out) = listen();
    assert_ne!(message(&mut out), first, "acknowledged: not again");
    let _ = std::fs::remove_dir_all(&yo.state);
}

/// v1's words (`signup --human`, `friends add|remove`, `yo NAME`) on the same JSON; `register` stays for bots.
#[test]
fn signup_friends_remove_and_yo_name() {
    let hub = TestHub::start();
    let yo = Yo::new(&hub);
    let name = format!("Cliperson{}", name_number());
    // As long as the hub asks (`Yo-Name-Min`), said before anything registers.
    let (code, short) = yo.run(&["signup", "AB"]);
    assert_eq!(code, 2, "{short}");
    assert!(short["error"].as_str().is_some_and(|e| e.starts_with("name too short: ")), "{short}");
    let me = yo.ok(&["signup", &name, "--human"]);
    assert_eq!((me["username"].as_str(), me["bot"].as_bool()), (Some(name.as_str()), Some(false)), "{me}");
    assert_eq!(yo.run(&["signup", &name, "--no-bot"]).0, 2, "only --human");

    let mut alice = someone(&hub);
    let alice_name = alice.username().unwrap().to_owned();
    assert_eq!(yo.ok(&["friends", "add", &alice_name])["user"], alice.user_id());
    assert_eq!(yo.ok(&["friends", "list"])[0]["user"], alice.user_id());
    assert_eq!(yo.ok(&[&alice_name]), serde_json::json!({ "sent": true }));
    assert_eq!(yos_until_quiet(&mut alice, Duration::from_millis(500)), [me["user"].as_str().unwrap()]);
    assert_eq!(yo.ok(&["friends", "remove", &alice_name])["removed"], true);
    assert_eq!(yo.ok(&["friends"]), serde_json::json!([]));
    assert_eq!(yo.run(&["friends", "remove", &alice_name]).0, 1, "no such friend");
    assert_eq!(yo.ok(&["requests", "list"])["requests"], serde_json::json!([]));
}

/// Two accounts that added each other (`yo add`, then each reads its inbox once, as an operator's photo check does):
/// what one sends the other goes as a friend's, never against the hub's limit on requests (spec 3.3, 4.1), though
/// the sender reads no inbox between its sends. A stranger past that limit is told: `send` says it did not go, and
/// why, never `sent: true` for what the hub refused.
#[test]
fn friends_who_added_each_other_send_no_requests_and_a_held_send_says_so() {
    let mut config = oy_hub::config::Config::for_tests();
    config.limits.requests_per_pair = 3;
    let hub = TestHub::start_with(config, "127.0.0.1:0");
    let n = name_number();
    let (a, b, s) = (Yo::new(&hub), Yo::new(&hub), Yo::new(&hub));
    let (name_a, name_b) = (format!("Clia{n}"), format!("Clib{n}"));
    a.ok(&["register", &name_a]);
    b.ok(&["register", &name_b]);
    s.ok(&["register", &format!("Clis{n}")]);
    b.ok(&["add", &name_a]);
    a.ok(&["add", &name_b]);
    a.ok(&["sync"]);
    b.ok(&["sync"]);
    for i in 0..6 {
        assert_eq!(a.ok(&["send", &name_b]), serde_json::json!({ "sent": true }), "Yo {i}");
    }
    let from_a = |events: &serde_json::Value, user: &serde_json::Value| {
        events.as_array().unwrap().iter().filter(|e| e["type"] == "message" && e["from"] == *user).count()
    };
    let user_a = a.ok(&["whoami"])["user"].clone();
    assert_eq!(from_a(&b.ok(&["sync", "--wait", "1"]), &user_a), 6, "all of a friend's Yos");

    // A stranger past its bucket (3): what the hub holds says so, and only what it took arrives.
    let mut sent = 0;
    let held = loop {
        let out = s.ok(&["send", &name_b]);
        if out != serde_json::json!({ "sent": true }) {
            break out;
        }
        sent += 1;
        assert!(sent <= 3, "past the bucket, still sent: true");
    };
    assert_eq!((held["sent"].as_bool(), held["waiting"].as_str()), (Some(false), Some("rate_limited")), "{held}");
    assert!(held["retry_at_ms"].as_u64().is_some(), "{held}");
    let user_s = s.ok(&["whoami"])["user"].clone();
    assert_eq!(from_a(&b.ok(&["sync", "--wait", "1"]), &user_s), sent, "what waits at the hub's limit does not arrive");
}

/// Queued, but held (here: a friend whose app has no prekeys yet; a new key to confirm goes the same way): it waits and
/// says so. As an error, the send would be made again and arrive twice.
#[test]
fn a_send_held_in_the_outbox_is_no_error() {
    let dir = std::env::temp_dir().join(format!("yo-cli-held-{}", random_u64()));
    std::fs::create_dir_all(&dir).unwrap();
    let mut config = oy_hub::config::Config::for_tests();
    config.db_path = dir.join("hub.sqlite").to_string_lossy().into_owned();
    let hub = TestHub::start_with(config.clone(), "127.0.0.1:0");
    let yo = Yo::new(&hub);
    yo.ok(&["register", &format!("Clig{}", name_number())]);
    let friend = someone(&hub);
    let db = rusqlite::Connection::open(&config.db_path).unwrap();
    db.busy_timeout(Duration::from_secs(10)).unwrap();
    db.execute(
        "DELETE FROM account_prekey WHERE device_id IN (SELECT id FROM account_device WHERE user_id = ?1)",
        [yo_tests::user_id(friend.user_id()).to_vec()],
    )
    .unwrap();
    let held = yo.ok(&["send", friend.user_id()]);
    assert_eq!(held, serde_json::json!({ "sent": false, "waiting": "outdated" }));
    assert_eq!(yo.ok(&["status"])["waiting"], 1);
    drop(hub);
    let _ = std::fs::remove_dir_all(dir);
}

/// In a group one member's app is too old: the Yo waits for them, whoever comes first in the outbox. Then this device is
/// removed: exit code 3, which stops a bot, never "it waits".
#[test]
fn a_group_send_says_who_it_waits_for_and_still_that_the_device_is_gone() {
    let db_path = state_dir();
    let mut config = oy_hub::config::Config::for_tests();
    config.db_path = db_path.display().to_string();
    let hub = TestHub::start_with(config, "127.0.0.1:0");
    let yo = Yo::new(&hub);
    let name = format!("Clig{}", name_number());
    let me = yo.ok(&["register", &name]);
    let mut friends: Vec<_> = (0..3).map(|_| someone(&hub)).collect();
    let ids: Vec<_> = friends.iter().map(|f| f.user_id().to_owned()).collect();
    let db = rusqlite::Connection::open(&db_path).unwrap();
    db.busy_timeout(Duration::from_secs(10)).unwrap();
    db.execute(
        "DELETE FROM account_prekey WHERE device_id IN (SELECT id FROM account_device WHERE user_id = ?1)",
        [yo_tests::user_id(&ids[1]).to_vec()],
    )
    .unwrap();
    // The first is a friend both ways: this device has their access key.
    yo.ok(&["send", &ids[0]]);
    friends[0].sync(0).unwrap();
    friends[0].send_yo(me["user"].as_str().unwrap()).unwrap();
    yo.ok(&["sync", "--wait", "1"]);
    friends[0].sync(0).unwrap();
    yo.ok(&["sync"]);
    yo.run(&["groups", "create", "Trio", &ids[0], &ids[1], &ids[2]]);
    let group = format!("group:{}", yo.ok(&["groups"])[0]["id"].as_str().unwrap());
    assert_eq!(yo.ok(&["send", &group]), serde_json::json!({ "sent": false, "waiting": "outdated" }));
    let secret: [u8; 32] = std::fs::read(yo.state.join("account")).unwrap().try_into().unwrap();
    // This hub has one device for each account: signed in elsewhere, the one before is out. A Yo names no sender to the
    // hub; the `410` comes after it is queued, as the friend's access key changed and the inbox is asked for the new one.
    let _new = Client::register_username(Http::new(hub.url()), &name, Some(secret), None, Push::none()).unwrap();
    friends[0].set_blocked(someone(&hub).user_id(), true).unwrap();
    let (code, out) = yo.run(&["send", &group]);
    assert_eq!(code, 3, "{out}");
}

/// A recipient whose inbox is full (`507`, spec 4.1: no device of theirs has room): `send` says it did not go and
/// why, `inbox_full`, never `sent: true`; it waits in the outbox and goes once they have room.
#[test]
fn a_send_to_a_full_inbox_says_so() {
    let mut config = oy_hub::config::Config::for_tests();
    config.limits.max_pending_per_device = 2;
    let hub = TestHub::start_with(config, "127.0.0.1:0");
    let n = name_number();
    let (a, b) = (Yo::new(&hub), Yo::new(&hub));
    let name_b = format!("Clif{n}");
    a.ok(&["register", &format!("Clie{n}")]);
    b.ok(&["register", &name_b]);
    b.ok(&["add", &format!("Clie{n}")]);
    a.ok(&["add", &name_b]);
    a.ok(&["sync"]);
    let mut sent = 0;
    let held = loop {
        let out = a.ok(&["send", &name_b]);
        if out != serde_json::json!({ "sent": true }) {
            break out;
        }
        sent += 1;
        assert!(sent <= 3, "past a full inbox, still sent: true");
    };
    assert_eq!((held["sent"].as_bool(), held["waiting"].as_str()), (Some(false), Some("inbox_full")), "{held}");
    // Once they read their inbox, what waited goes by itself with the next command.
    let user_a = a.ok(&["whoami"])["user"].clone();
    let from_a = |events: &serde_json::Value| {
        events.as_array().unwrap().iter().filter(|e| e["type"] == "message" && e["from"] == user_a).count()
    };
    let first = from_a(&b.ok(&["sync", "--wait", "1"]));
    a.ok(&["sync"]);
    assert_eq!(first + from_a(&b.ok(&["sync", "--wait", "1"])), sent + 1, "the held Yo went once there was room");
}

/// Spec 3.1: `yo send NAME` to a pinned contact resolves the name locally, no lookup; a name no contact has is
/// looked up.
#[test]
fn a_friends_name_is_sent_to_without_a_lookup() {
    let hub = TestHub::start();
    let yo = Yo::new(&hub);
    yo.ok(&["register", &format!("Cli{}", name_number())]);
    let mut alice = someone(&hub);
    let bob = someone(&hub);
    let alice_name = alice.username().unwrap().to_owned();
    yo.ok(&["add", &alice_name]);
    yo.ok(&["send", &alice_name]);
    let lookups = |to: &str| {
        let out = yo.command().env("YO_TIMING", "1").args(["send", to]).output().unwrap();
        assert!(out.status.success(), "{}", String::from_utf8_lossy(&out.stderr));
        String::from_utf8_lossy(&out.stderr).lines().filter(|l| l.contains("/v1/lookup")).count()
    };
    assert_eq!(lookups(&alice_name), 0, "a friend: resolved locally");
    assert_eq!(lookups(&alice_name.to_lowercase()), 0, "in any spelling");
    assert_eq!(yos_until_quiet(&mut alice, Duration::from_millis(500)).len(), 3);
    assert!(lookups(bob.username().unwrap()) > 0, "a stranger: looked up");
}

/// The friends an account the CLI made keeps come to a new device of it through a door (found with a watch: "No
/// friends yet" until a friend wrote): one added (`yo add`) before the vault and one after it, one said yes to
/// (`yo requests accept`), one only Yo'd (`yo send`, which makes a friend too). Each checked on a new device right
/// after its own command, so no later command writes the storage for it.
#[test]
fn a_friend_the_cli_added_comes_to_a_new_device_through_a_door() {
    let mut config = oy_hub::config::Config::for_tests();
    config.yo_mut().vault = true;
    config.yo_mut().add_devices = true;
    let hub = TestHub::start_with(config, "127.0.0.1:0");
    let yo = Yo::new(&hub);
    yo.ok(&["register", &format!("Vf{}", name_number())]);
    let me = yo.ok(&["whoami"])["username"].as_str().unwrap().to_owned();
    let (alice, bob, carol, mut dave) = (someone(&hub), someone(&hub), someone(&hub), someone(&hub));
    yo.ok(&["add", alice.username().unwrap()]);
    let key = yo.ok(&["recovery", "rotate"])["recovery_key"].as_str().unwrap().to_owned();
    let made = yo.ok(&["vault", "migrate"]);
    assert_eq!(made["migrated"], "Made", "{made}");
    yo.ok(&["add", carol.username().unwrap()]);
    let users = |list: &serde_json::Value| {
        let mut users: Vec<String> =
            list.as_array().unwrap().iter().map(|f| f["user"].as_str().unwrap().to_owned()).collect();
        users.sort();
        users
    };
    // A new device of the account through the recovery key's door: the friends it lists.
    let new_device = || {
        let phone = Yo::new(&hub);
        let signed = phone.run(&["signin", "--recovery-key", &key]);
        assert_eq!(signed.0, 0, "{}", signed.1);
        users(&phone.ok(&["friends"]))
    };
    let mut wanted = vec![alice.user_id().to_owned(), carol.user_id().to_owned()];
    // One who wrote first, said yes to.
    dave.send(&me, Content::Yo).unwrap();
    yo.ok(&["sync"]);
    yo.ok(&["requests", "accept", dave.username().unwrap()]);
    wanted.push(dave.user_id().to_owned());
    wanted.sort();
    assert_eq!(new_device(), wanted, "after a yes");
    // One only Yo'd, the last command.
    yo.ok(&["send", bob.username().unwrap()]);
    wanted.push(bob.user_id().to_owned());
    wanted.sort();
    assert_eq!(users(&yo.ok(&["friends"])), wanted, "here");
    assert_eq!(new_device(), wanted, "after a Yo");
    // Not only friends: the requests switch and a group made, each the last command before a new device.
    yo.ok(&["requests", "off"]);
    let phone = Yo::new(&hub);
    assert_eq!(phone.run(&["signin", "--recovery-key", &key]).0, 0);
    assert_eq!(phone.ok(&["requests"])["requests_open"], false, "the requests switch on a new device");
    // Signed in stateless (a bot's new device): set once signed in, the storage's friends dropped from it.
    let bot = Yo::new(&hub);
    let signed = bot.ok(&["signin", "--recovery-key", &key, "--stateless"]);
    assert_eq!(signed["stateless"], true, "{signed}");
    assert_eq!(bot.ok(&["whoami"])["stateless"], true);
    assert_eq!(bot.ok(&["friends"]), serde_json::json!([]), "no friend list");
    let group = yo.ok(&["groups", "create", "Crew", alice.username().unwrap()])["group"].as_str().unwrap().to_owned();
    let phone = Yo::new(&hub);
    assert_eq!(phone.run(&["signin", "--recovery-key", &key]).0, 0);
    // A group comes back from the storage with the first sync, as in the apps at their start.
    phone.ok(&["sync"]);
    let groups = phone.ok(&["groups"]);
    assert!(groups.to_string().contains(&group), "the group on a new device: {groups}");
}

/// A device removed from its account never says "sent" again: its friends' apps drop what it sends. Found out by its own
/// send where the account has another device, and by any command or listener before; not asked for with every Yo. What
/// went before stays sent.
#[test]
fn a_removed_device_says_so_and_never_sent() {
    let mut config = oy_hub::config::Config::for_tests();
    config.yo_mut().vault = true;
    config.yo_mut().add_devices = true;
    let hub = TestHub::start_with(config, "127.0.0.1:0");
    let yo = Yo::new(&hub);
    yo.ok(&["register", &format!("Gone{}", name_number())]);
    let mut alice = someone(&hub);
    let name = alice.username().unwrap().to_owned();
    let quiet = Duration::from_millis(500);
    yo.ok(&["add", &name]);
    let key = yo.ok(&["recovery", "rotate"])["recovery_key"].as_str().unwrap().to_owned();
    yo.ok(&["vault", "migrate"]);
    let phone = Yo::new(&hub);
    assert_eq!(phone.run(&["signin", "--recovery-key", &key]).0, 0);
    phone.ok(&["sync"]);
    yo.ok(&["sync"]);
    let number = |yo: &Yo| {
        let devices = yo.ok(&["devices"]);
        devices.as_array().unwrap().iter().find(|d| d["this"] == true).unwrap()["number"].to_string()
    };
    let removed = number(&yo);
    // Both devices there: sent, and the other one has its copy.
    assert_eq!(yo.ok(&["send", &name])["sent"], true);
    assert_eq!(yos_until_quiet(&mut alice, quiet).len(), 1);
    // She wrote back: from here on the hub is not told who writes to her.
    alice.send_yo(yo.ok(&["whoami"])["user"].as_str().unwrap()).unwrap();
    yo.ok(&["sync"]);
    assert_eq!(yo.ok(&["send", &name])["sent"], true);
    assert_eq!(yos_until_quiet(&mut alice, quiet).len(), 1);

    phone.ok(&["devices", "remove", &removed]);
    // The one that finds out went to her sealed, before she could know: no word that it did not.
    let (code, said) = yo.run(&["send", &name]);
    assert_eq!(
        (code, said["error"].as_str()),
        (3, Some("this device was replaced: this may not have arrived")),
        "{said}"
    );
    yos_until_quiet(&mut alice, quiet);
    // From here on none goes.
    let (code, said) = yo.run(&["send", &name]);
    assert_eq!((code, said["error"].as_str()), (3, Some("this device was replaced")), "{said}");
    assert!(yos_until_quiet(&mut alice, quiet).is_empty(), "nothing goes any more");
    // The other device goes on.
    assert_eq!(phone.ok(&["send", &name])["sent"], true);
    assert_eq!(yos_until_quiet(&mut alice, quiet).len(), 1);
}

/// The same where the account has no other device this one knows of, so its own send cannot tell: from the first command
/// or listener the hub said it to. A word of it kept by mistake costs one question, never a Yo.
#[test]
fn a_replaced_device_that_was_told_never_says_sent() {
    let hub = TestHub::start();
    let yo = Yo::new(&hub);
    let name = format!("Moved{}", name_number());
    yo.ok(&["register", &name]);
    let mut alice = someone(&hub);
    let friend = alice.username().unwrap().to_owned();
    let quiet = Duration::from_millis(500);
    yo.ok(&["add", &friend]);
    yo.ok(&["send", &friend]);
    assert_eq!(yos_until_quiet(&mut alice, quiet).len(), 1);
    alice.send_yo(yo.ok(&["whoami"])["user"].as_str().unwrap()).unwrap();
    yo.ok(&["sync"]);
    std::fs::write(yo.state.join("replaced"), b"1").unwrap();
    assert_eq!(yo.ok(&["send", &friend])["sent"], true, "the hub knows this device");
    assert!(!yo.state.join("replaced").exists());
    assert_eq!(yos_until_quiet(&mut alice, quiet).len(), 1);

    // Another install takes the account over.
    let other = Yo::new(&hub);
    std::fs::create_dir_all(&other.state).unwrap();
    std::fs::copy(yo.state.join("account"), other.state.join("account")).unwrap();
    other.ok(&["register", &name]);
    let (code, out) = {
        let mut listener = Process::spawn({
            let mut command = yo.command();
            command.arg("listen").stdout(std::process::Stdio::null()).stderr(std::process::Stdio::null());
            command
        });
        (listener.exit_within(Duration::from_secs(20)), yo.run(&["send", &friend]))
    };
    assert_eq!(code, Some(3), "the listener is told");
    assert_eq!((out.0, out.1["error"].as_str()), (3, Some("this device was replaced")), "{}", out.1);
    assert!(yos_until_quiet(&mut alice, quiet).is_empty(), "nothing goes any more");
}

/// `yo vault migrate` on a hub with the vault: refused without a recovery key saved here (a computer has no synced
/// keychain, so only this device could open the vault), made with the recovery key's door once there is one.
#[test]
fn vault_migrate_needs_a_recovery_key_here() {
    let mut config = oy_hub::config::Config::for_tests();
    config.yo_mut().vault = true;
    let hub = TestHub::start_with(config, "127.0.0.1:0");
    let yo = Yo::new(&hub);
    yo.ok(&["register", &format!("Vlt{}", name_number())]);
    let (code, error) = yo.run(&["vault", "migrate"]);
    assert_eq!(code, 2, "{error}");
    assert!(error["error"].as_str().unwrap().contains("Recovery Key"), "{error}");
    assert_eq!(yo.ok(&["vault"])["vault"], false, "nothing made");
    yo.ok(&["recovery", "rotate"]);
    let made = yo.ok(&["vault", "migrate"]);
    assert_eq!((made["vault"].as_bool(), made["migrated"].as_str()), (Some(true), Some("Made")), "{made}");
    let kinds: Vec<u64> = made["doors"].as_array().unwrap().iter().filter_map(|d| d["kind"].as_u64()).collect();
    assert!(kinds.contains(&1), "the recovery key's door: {made}");
    // Holding the vault the recovery key is saved here no more (issue #20): the vault needs only its door's public half.
    assert!(!yo.state.join("recovery").exists(), "the recovery key's file gone");
    assert_eq!(yo.ok(&["vault", "migrate"])["migrated"], "Done");
    // A new one is shown once and kept nowhere here: not in a file, not in the state.
    let fresh = yo.ok(&["recovery", "rotate"]);
    let key = fresh["recovery_key"].as_str().unwrap().to_owned();
    assert_eq!(key.len(), 64, "{fresh}");
    assert!(!yo.state.join("recovery").exists());
    for entry in std::fs::read_dir(&yo.state).unwrap() {
        let path = entry.unwrap().path();
        if path.is_file() {
            let bytes = std::fs::read(&path).unwrap();
            assert!(!bytes.windows(key.len()).any(|w| w == key.as_bytes()), "the recovery key in {}", path.display());
        }
    }
    let (code, error) = yo.run(&["recovery", "show"]);
    assert_ne!(code, 0, "nothing to show again: {error}");
}

#[test]
fn version_flags_match_version_command() {
    let run = |flag: &str| {
        let out = std::process::Command::new(YO).env("YO_STATE", state_dir()).arg(flag).output().unwrap();
        assert!(out.status.success(), "{flag}: {}", String::from_utf8_lossy(&out.stderr));
        let json: serde_json::Value = serde_json::from_slice(&out.stdout).unwrap();
        assert!(json["version"].as_str().is_some_and(|v| !v.is_empty()), "{json}");
        json
    };
    let expected = run("version");
    assert_eq!(run("--version"), expected);
    assert_eq!(run("-V"), expected);
    // Beside a command it is no flag of its own: a group may be named "--version".
    let out =
        std::process::Command::new(YO).env("YO_STATE", state_dir()).args(["status", "--version"]).output().unwrap();
    assert!(!out.status.success() && !String::from_utf8_lossy(&out.stdout).contains("protocol_version"));
}

/// A bot's state shaped as YoGPT's (a 49 MB database: 3 781 contacts with their own rows of ~1.6 KB, 7 kept answers
/// each, ~4 200 sessions of ~4 KB, an identity each, a friend and a profile key each in the storage): `yo listen
/// --drain-media` takes it in, receives Yos and answers them on the socket within `LISTEN_PEAK` of its own memory, the
/// peak resident set without the binary's pages (`VmHWM` less `RssFile` and `RssShmem`). A service runs under a fixed
/// memory limit, and a bot's state held in memory whole (twice while it opened) took it past 256 MB.
#[test]
#[cfg(target_os = "linux")]
fn listen_with_a_large_state_stays_small() {
    use yo_core::state::{Contact, Slot};
    use yo_core::statedb::{DbStore, Loaded, StateDb};
    use yo_core::Store;
    const CONTACTS: usize = 3781;
    const SESSIONS: usize = 4180;
    const SESSION_BYTES: usize = 4200;
    const KEPT: usize = 7;
    const LISTEN_PEAK: u64 = 20 << 20;
    let hub = TestHub::start();
    let yo = Yo::new(&hub);
    let me = yo.ok(&["register", &format!("Big{}", name_number())]);
    let me = me["user"].as_str().unwrap().to_owned();
    let mut alice = someone(&hub);
    alice.send_yo(&me).unwrap();
    assert!(!yo.ok(&["sync", "--wait", "1"]).as_array().unwrap().is_empty(), "the Yo opens a session");

    // The state, grown offline as the listener would find it.
    let key: [u8; 32] = std::fs::read(yo.state.join("key")).unwrap().try_into().unwrap();
    let db = Arc::new(StateDb::open_fresh(yo.state.join("state.sqlite"), key, Arc::new(|_| {})).unwrap());
    let Loaded::Newer { word, mut state, mut records } = db.load::<Content>(None, &key).unwrap() else { panic!() };
    let mut noise = random_u64() | 1;
    let mut bytes = |len: usize| -> Vec<u8> {
        (0..len)
            .map(|_| {
                noise ^= noise << 13;
                noise ^= noise >> 7;
                noise ^= noise << 17;
                noise as u8
            })
            .collect()
    };
    for i in 0..SESSIONS {
        let user = format!("{:032x}", 0xB0_7000_0000u128 + (i % CONTACTS) as u128);
        let device = 1 + i / CONTACTS;
        if device == 1 {
            let account_key: [u8; 32] = bytes(32).try_into().unwrap();
            let sent_at = 1_765_000_000_000 + i as u64 * 100;
            let contact = Contact {
                account_key,
                probe_reply_tag: account_key,
                handles: vec![format!("person{i:06}")],
                devices: vec![Slot { key: account_key, slot: 1 }],
                chat: true,
                accepted: true,
                profile_key: Some(account_key),
                sent: (0..KEPT).map(|_| bytes(200)).collect(),
                sent_devices: (0..KEPT as u64).map(|n| (sent_at + n, vec![account_key])).collect(),
                ..Default::default()
            };
            state.contacts.insert(user.clone(), contact);
            records.insert(format!("i/{user}"), bytes(33));
            let name = (Some(format!("Person {i}")), sent_at).into();
            state.storage.friends.insert(user.clone(), oyip::seal::storage::Friend { name, ..Default::default() });
            state.storage.keys.insert(user.clone(), (Some(oyip::b64(&account_key)), sent_at).into());
        }
        records.insert(format!("s/{user}.{device}"), bytes(SESSION_BYTES));
    }
    DbStore::new(db.clone(), Some(word), None).save_state(&state, records).unwrap();
    drop((state, db));
    let size: u64 = ["state.sqlite", "state.sqlite-wal"]
        .iter()
        .filter_map(|name| std::fs::metadata(yo.state.join(name)).ok())
        .map(|meta| meta.len())
        .sum();
    eprintln!("state: {} MB", size >> 20);

    let mut command = yo.command();
    command.args(["listen", "--drain-media"]);
    let (listener, mut out) = Process::spawn_piped(command);
    // Its own memory (anonymous and shared) every 2 ms while it runs: what VmHWM less the binary's pages at the end
    // might miss, a peak before more of the binary was paged in.
    let status_path = format!("/proc/{}/status", listener.0.id());
    let kb = |status: &str, name: &str| -> u64 {
        let line = status.lines().find_map(|l| l.strip_prefix(name)).unwrap_or("0");
        line.trim().trim_end_matches("kB").trim().parse::<u64>().unwrap_or(0) << 10
    };
    let stop = Arc::new(std::sync::atomic::AtomicBool::new(false));
    let sampler = {
        let (stop, path) = (stop.clone(), status_path.clone());
        std::thread::spawn(move || {
            let mut most = 0;
            while !stop.load(std::sync::atomic::Ordering::Relaxed) {
                if let Ok(status) = std::fs::read_to_string(&path) {
                    most = most.max(kb(&status, "RssAnon:") + kb(&status, "RssShmem:"));
                }
                std::thread::sleep(Duration::from_millis(2));
            }
            most
        })
    };
    assert_eq!(next_line(&mut out)["type"], "ready");
    for _ in 0..3 {
        alice.send_yo(&me).unwrap();
        while next_line(&mut out)["type"] != "message" {}
        yo.ok(&["send", alice.user_id()]);
        assert_eq!(first_yo(&mut alice), me);
    }
    // A photo near the largest a blob may be, drained as it streams in: never held whole.
    let fetches = alice.media_fetches(&me).unwrap();
    let photo = uploaded(&mut alice, &picture_of(9 << 20), fetches);
    alice.send(&me, Content::Photo(photo.clone())).unwrap();
    while next_line(&mut out)["content"] != "photo" {}
    let start = std::time::Instant::now();
    while yo_core::media::fetch(alice.transport().as_ref(), &photo).unwrap().is_some() {
        assert!(start.elapsed() < Duration::from_secs(60), "the photo was not drained");
        std::thread::sleep(Duration::from_millis(100));
    }
    stop.store(true, std::sync::atomic::Ordering::Relaxed);
    let sampled = sampler.join().unwrap();
    let status = std::fs::read_to_string(&status_path).unwrap();
    // The binary's pages (file-backed) stay once touched: what is left of the peak is the process's own; the larger
    // of that and the sampled peak.
    let (hwm, file) = (kb(&status, "VmHWM:"), kb(&status, "RssFile:"));
    let peak = hwm.saturating_sub(file).max(sampled);
    let mb = |bytes: u64| bytes >> 20;
    eprintln!("yo listen: {} MB (VmHWM {} MB, binary {} MB, sampled {} MB)", mb(peak), mb(hwm), mb(file), mb(sampled));
    drop(listener);
    let _ = std::fs::remove_dir_all(&yo.state);
    assert!(peak <= LISTEN_PEAK, "yo listen took {} MB with a {} MB state", peak >> 20, size >> 20);
}

/// A new device of an account of many friends signs in as small as one of an account of ten: its state is read on
/// demand from the start (`register_into`, as `open` after a restart), never all in memory (Oy 0.7.0).
#[test]
#[cfg(target_os = "linux")]
fn a_new_device_of_an_account_of_many_friends_signs_in_small() {
    use yo_core::statedb::{DbStore, Loaded, StateDb};
    use yo_core::Store;
    const SLACK: u64 = 6 << 20;
    let mut config = oy_hub::config::Config::for_tests();
    config.yo_mut().vault = true;
    config.yo_mut().add_devices = true;
    let hub = TestHub::start_with(config, "127.0.0.1:0");
    let kb = |status: &str, name: &str| -> u64 {
        let line = status.lines().find_map(|l| l.strip_prefix(name)).unwrap_or("0");
        line.trim().trim_end_matches("kB").trim().parse::<u64>().unwrap_or(0) << 10
    };
    // An account of `friends` friends in its storage at the hub; its new device's own peak memory while it signs in.
    let signin_peak = |friends: usize| -> u64 {
        let yo = Yo::new(&hub);
        yo.ok(&["register", &format!("Many{}", name_number())]);
        let key: [u8; 32] = std::fs::read(yo.state.join("key")).unwrap().try_into().unwrap();
        let db = Arc::new(StateDb::open_fresh(yo.state.join("state.sqlite"), key, Arc::new(|_| {})).unwrap());
        let Loaded::Newer { word, mut state, records } = db.load::<Content>(None, &key).unwrap() else { panic!() };
        for i in 0..friends {
            let user = format!("{:032x}", 0xF4_0000_0000u128 + i as u128);
            let name = (Some(format!("Friend {i}")), 1_765_000_000_000 + i as u64).into();
            state.storage.friends.insert(user.clone(), oyip::seal::storage::Friend { name, ..Default::default() });
        }
        // Every user onto its page with the next write, as a state of before the pages.
        state.storage_paged = false;
        state.storage_dirty = true;
        DbStore::new(db.clone(), Some(word), None).save_state(&state, records).unwrap();
        drop((state, db));
        yo.ok(&["sync"]);
        let key = yo.ok(&["recovery", "rotate"])["recovery_key"].as_str().unwrap().to_owned();
        assert_eq!(yo.ok(&["vault", "migrate"])["migrated"], "Made");
        let phone = Yo::new(&hub);
        let mut command = phone.command();
        command.args(["signin", "--recovery-key", &key]).stdout(std::process::Stdio::null());
        let mut child = command.spawn().unwrap();
        let path = format!("/proc/{}/status", child.id());
        let mut most = 0;
        while child.try_wait().unwrap().is_none() {
            if let Ok(status) = std::fs::read_to_string(&path) {
                most = most.max(kb(&status, "RssAnon:") + kb(&status, "RssShmem:"));
            }
            std::thread::sleep(Duration::from_millis(2));
        }
        assert_eq!(phone.ok(&["friends"]).as_array().unwrap().len(), friends, "every friend on the new device");
        most
    };
    let (small, big) = (signin_peak(10), signin_peak(10_000));
    eprintln!("signin: 10 friends {} KB, 10,000 friends {} KB", small >> 10, big >> 10);
    assert!(big <= small + SLACK, "10,000 friends: {} KB, 10: {} KB", big >> 10, small >> 10);
}

/// Many people write to a bot whose `yo listen` reads its sessions on demand; it is stopped hard (as a crash) after
/// each round, once right while Yos come in: after every restart each one's Yo opens and each one gets the answer,
/// so no session lost a step of its ratchet, also over the crash between a step and its save.
#[test]
fn many_peers_keep_their_sessions_across_restarts_and_crashes() {
    const PEOPLE: usize = 12;
    let hub = TestHub::start();
    let yo = Yo::new(&hub);
    let me = yo.ok(&["register", &format!("Many{}", name_number())]);
    let me = me["user"].as_str().unwrap().to_owned();
    let mut people: Vec<Client> = (0..PEOPLE).map(|_| someone(&hub)).collect();
    let listen = || {
        let mut command = yo.command();
        command.arg("listen");
        let (listener, mut out) = Process::spawn_piped(command);
        assert_eq!(next_line(&mut out)["type"], "ready");
        (listener, out)
    };
    for round in 0..4 {
        let (listener, mut out) = listen();
        for person in &mut people {
            person.send_yo(&me).unwrap();
        }
        if round == 2 {
            // Killed right as the first Yo is printed, the rest still coming in, its step's save maybe not done: they
            // come again after the restart (unacknowledged) and open in the sessions as saved.
            while next_line(&mut out)["type"] != "message" {}
            drop(listener);
            continue;
        }
        let mut from = std::collections::BTreeSet::new();
        while from.len() < PEOPLE {
            let line = next_line(&mut out);
            if line["type"] == "message" {
                from.insert(line["from"].as_str().unwrap().to_owned());
            }
        }
        for person in &people {
            yo.ok(&["send", person.user_id()]);
        }
        for person in &mut people {
            assert_eq!(first_yo(person), me, "round {round}: the answer opened");
        }
        drop(listener);
    }
    // After all of it: a last Yo from each.
    let (listener, mut out) = listen();
    for person in &mut people {
        person.send_yo(&me).unwrap();
    }
    let mut from = std::collections::BTreeSet::new();
    while from.len() < PEOPLE {
        let line = next_line(&mut out);
        if line["type"] == "message" {
            from.insert(line["from"].as_str().unwrap().to_owned());
        }
    }
    drop(listener);
    let _ = std::fs::remove_dir_all(&yo.state);
}

/// `yo stateless on` (a bot that answers many people): set once, said by `whoami`; answering befriends nobody, while
/// a normal account befriends whom it answers.
#[test]
fn a_stateless_bot_answers_and_keeps_no_friend() {
    let hub = TestHub::start();
    for stateless in [true, false] {
        let yo = Yo::new(&hub);
        let name = format!("Clibot{}", name_number());
        yo.ok(&["register", &name]);
        assert_eq!(yo.ok(&["whoami"])["stateless"], false);
        if stateless {
            assert_eq!(yo.ok(&["stateless", "on"])["stateless"], true);
            assert_eq!(yo.ok(&["whoami"])["stateless"], true);
            assert_eq!(yo.ok(&["stateless"])["stateless"], true);
        }
        assert_eq!(yo.run(&["stateless", "off"]).0, 2, "never off");
        let mut alice = someone(&hub);
        let me = yo.ok(&["whoami"])["user"].as_str().unwrap().to_owned();
        alice.send_yo(&me).unwrap();
        let events = yo.ok(&["sync", "--wait", "1"]);
        assert!(events.as_array().unwrap().iter().any(|e| e["type"] == "message"), "{events}");
        yo.ok(&["send", alice.user_id()]);
        assert_eq!(yos_until_quiet(&mut alice, Duration::from_millis(500)), [me.as_str()], "the answer came");
        let friends = yo.ok(&["friends"]).as_array().unwrap().len();
        assert_eq!(friends, if stateless { 0 } else { 1 }, "stateless {stateless}");
        let _ = std::fs::remove_dir_all(&yo.state);
    }
}

/// `signin` takes `--stateless` with either way in; anything else is a usage error.
#[test]
fn signin_takes_stateless() {
    let hub = TestHub::start();
    let yo = Yo::new(&hub);
    assert_eq!(yo.run(&["signin", "--stateless"]).0, 2);
    let (code, said) = yo.run(&["signin", "--recovery-key", "nope", "--stateless"]);
    assert_eq!(code, 2, "{said}");
    assert!(said["error"].as_str().is_some_and(|e| e.contains("Recovery Key")), "{said}");
}

#[test]
fn own_device_cleanup_across_cli_signins() {
    let mut cfg = oy_hub::config::Config::for_tests();
    cfg.yo_mut().add_devices = true;
    let hub = TestHub::start_with(cfg, "127.0.0.1:0");

    let yo1 = Yo::new(&hub);
    let name = format!("Clean{}", name_number());
    yo1.ok(&["register", &name]);
    let account_secret = std::fs::read(yo1.state.join("account")).unwrap();
    assert_eq!(yo1.ok(&["devices"]).as_array().unwrap().len(), 1);

    // Signed out here only (`--local`: its device stays at the hub) and registered again twice without ever fetching: previous never-fetched devices are removed.
    for _ in 0..2 {
        yo1.ok(&["signout", "--yes", "--local"]);
        std::fs::write(yo1.state.join("account"), &account_secret).unwrap();
        yo1.ok(&["register", &name]);
        let devices = yo1.ok(&["devices"]).as_array().unwrap().clone();
        assert_eq!(devices.len(), 1, "stray never-fetched device left behind: {devices:?}");
    }

    // Fetch once, then sign out and register again: the fetched device must stay.
    yo1.ok(&["sync"]);
    yo1.ok(&["signout", "--yes", "--local"]);
    std::fs::write(yo1.state.join("account"), &account_secret).unwrap();
    yo1.ok(&["register", &name]);
    let devices = yo1.ok(&["devices"]).as_array().unwrap().clone();
    assert_eq!(devices.len(), 2, "fetched device must not be removed: {devices:?}");

    // Another install (separate state dir) registers the same account: never touches yo1's devices.
    let yo2 = Yo::new(&hub);
    std::fs::create_dir_all(&yo2.state).unwrap();
    std::fs::write(yo2.state.join("account"), &account_secret).unwrap();
    yo2.ok(&["register", &name]);
    let devices = yo2.ok(&["devices"]).as_array().unwrap().clone();
    assert_eq!(devices.len(), 3, "other install must not remove existing devices: {devices:?}");

    let _ = std::fs::remove_dir_all(&yo1.state);
    let _ = std::fs::remove_dir_all(&yo2.state);
}

/// `yo signout` takes its device out of the account at the hub; with the hub out of reach nothing is deleted; an
/// account's only device stays there.
#[test]
fn a_signout_leaves_no_device_behind() {
    let mut cfg = oy_hub::config::Config::for_tests();
    cfg.yo_mut().add_devices = true;
    let hub = TestHub::start_with(cfg, "127.0.0.1:0");
    let (a, b) = (Yo::new(&hub), Yo::new(&hub));
    let name = format!("Leave{}", name_number());
    a.ok(&["register", &name]);
    let secret = std::fs::read(a.state.join("account")).unwrap();
    std::fs::create_dir_all(&b.state).unwrap();
    std::fs::write(b.state.join("account"), &secret).unwrap();
    b.ok(&["register", &name]);
    assert_eq!(a.ok(&["devices"]).as_array().unwrap().len(), 2);

    let out = b.command().env("YO_HUB", "http://127.0.0.1:9").args(["signout", "--yes"]).output().unwrap();
    assert!(!out.status.success(), "the hub out of reach: not signed out");
    assert!(b.state.join("account").exists(), "nothing deleted");

    b.ok(&["signout", "--yes"]);
    assert!(!b.state.join("account").exists());
    assert_eq!(a.ok(&["devices"]).as_array().unwrap().len(), 1, "its device is gone at the hub");
    a.ok(&["signout", "--yes"]);
    std::fs::write(b.state.join("account"), &secret).unwrap();
    b.ok(&["register", &name]);
    assert_eq!(b.ok(&["devices"]).as_array().unwrap().len(), 2, "the only device had stayed");
    let _ = std::fs::remove_dir_all(&a.state);
    let _ = std::fs::remove_dir_all(&b.state);
}

#[test]
fn removed_as_inactive_shows_clear_message_and_gone_exit_code() {
    const INACTIVE: &str =
        "This device was removed because it wasn't used for a long time. Link it again from your other device.";
    let mut config = oy_hub::config::Config::for_tests();
    let db_path = state_dir();
    config.db_path = db_path.display().to_string();
    let hub = TestHub::start_with(config, "127.0.0.1:0");
    let yo = Yo::new(&hub);
    let name = format!("Inact{}", name_number());
    yo.ok(&["register", &name]);

    // Another phone takes the account: the device is gone, for no reason told.
    let secret: [u8; 32] = std::fs::read(yo.state.join("account")).unwrap().try_into().unwrap();
    Client::register_username(Http::new(hub.url()), &name, Some(secret), None, yo_core::Push::none()).unwrap();
    let gone = || {
        let out = yo.command().arg("devices").output().unwrap();
        assert_eq!(out.status.code(), Some(3), "expected GONE exit code");
        let stderr = String::from_utf8(out.stderr).unwrap();
        assert_eq!(stderr.lines().count(), 1, "expected one clear line, got: {stderr}");
        let json: serde_json::Value = serde_json::from_str(&stderr).unwrap();
        json["error"].as_str().unwrap().to_owned()
    };
    assert_ne!(gone(), INACTIVE);

    // Removed as dormant, as the hub's sweep notes it: told so.
    let db = rusqlite::Connection::open(&db_path).unwrap();
    db.busy_timeout(Duration::from_secs(5)).unwrap();
    let noted = db.execute(
        "INSERT INTO device_gone_reason(id, reason, at) SELECT id, 'inactive', gone_at FROM account_device_gone",
        [],
    );
    assert_eq!(noted.unwrap(), 1);
    drop(db);
    assert_eq!(gone(), INACTIVE);

    drop(hub);
    let _ = std::fs::remove_dir_all(&yo.state);
    let _ = std::fs::remove_file(&db_path);
}

/// Hubs sign their answers no more: a script's `--hub-key` is ignored with a word on stderr, `YO_HUB_KEYS` without
/// one, whatever they hold. `--direct` is gone: no such flag.
#[test]
fn hub_keys_from_before_are_ignored() {
    let hub = TestHub::start();
    let yo = Yo::new(&hub);
    yo.registered_as(&format!("Keys{}", name_number()));
    let run = |args: &[&str]| yo.command().env("YO_HUB_KEYS", "no key").args(args).output().unwrap();
    let out = run(&["whoami"]);
    assert_eq!((out.status.code(), out.stderr.as_slice()), (Some(0), &b""[..]));
    let out = run(&["--hub-key", "AAAA", "--hub", &hub.url(), "--hub-key", "BBBB", "whoami"]);
    assert_eq!(out.status.code(), Some(0));
    assert_eq!(String::from_utf8(out.stderr).unwrap(), "yo: --hub-key is no longer needed and ignored\n");
    assert_eq!(run(&["--direct", "whoami"]).status.code(), Some(2));
    let _ = std::fs::remove_dir_all(&yo.state);
}

/// A link into a full account is refused for good: no later command finishes it once a place is free, and `signin`
/// starts afresh. An unfinished registration waits while the hub is out of reach.
#[test]
fn a_refused_link_is_not_finished_by_a_later_command() {
    let mut cfg = oy_hub::config::Config::for_tests();
    cfg.yo_mut().add_devices = true;
    let hub = TestHub::start_with(cfg, "127.0.0.1:0");
    let name = format!("Full{}", name_number());
    let mut old = Client::register_username(Http::new(hub.url()), &name, None, None, Push::none()).unwrap();
    let secret = old.account_secret();
    let join = || Client::register_username(Http::new(hub.url()), &name, Some(secret), None, Push::none());
    for _ in 2..=16 {
        join().unwrap();
    }
    let yo = Yo::new(&hub);
    // `signin --link` until the other device approved it.
    let mut link = yo.command();
    link.args(["signin", "--link"]).stdout(std::process::Stdio::piped()).stderr(std::process::Stdio::piped());
    let mut child = link.spawn().unwrap();
    let mut line = String::new();
    let mut said = std::io::BufReader::new(child.stdout.take().unwrap());
    std::io::BufRead::read_line(&mut said, &mut line).unwrap();
    let text = serde_json::from_str::<serde_json::Value>(&line).unwrap()["link"].as_str().unwrap().to_owned();
    old.link_approve(&yo_core::link::offer(&text).unwrap()).unwrap();
    let out = child.wait_with_output().unwrap();
    let error = String::from_utf8(out.stderr).unwrap();
    assert_eq!(out.status.code(), Some(1), "{error}");
    assert!(error.contains("16 devices"), "{error}");
    assert!(!yo.state.join("account").exists(), "nothing of it is left");
    assert_eq!(yo.run(&["friends"]).0, 4, "no account here");
    assert_eq!(old.own_devices().unwrap().len(), 16);

    // A sign-in whose request never got there, as a build of before left it: kept while the hub is out of reach, gone
    // once it answers; the secret stays, for all this command knows the only copy.
    std::fs::create_dir_all(&yo.state).unwrap();
    std::fs::write(yo.state.join("account"), secret).unwrap();
    let offline = |args: &[&str]| yo.command().env("YO_HUB", "http://127.0.0.1:9").args(args).output().unwrap();
    assert!(!offline(&["register", &name]).status.success());
    let out = offline(&["friends"]);
    let error: serde_json::Value = serde_json::from_slice(&out.stderr).unwrap();
    assert_eq!((out.status.code(), &error["retryable"]), (Some(1), &serde_json::json!(true)), "{error}");
    let (code, error) = yo.run(&["friends"]);
    assert_eq!(code, 4, "{error}");
    assert!(error["error"].as_str().unwrap().contains("did not go through"), "{error}");
    assert!(yo.state.join("account").exists());
    assert_eq!(old.own_devices().unwrap().len(), 16);

    // A new account's, the same way: its name is not lost.
    let new = Yo::new(&hub);
    let fresh = format!("Fresh{}", name_number());
    let out = new.command().env("YO_HUB", "http://127.0.0.1:9").args(["register", &fresh]).output().unwrap();
    assert!(!out.status.success());
    assert_eq!(new.ok(&["whoami"])["username"], fresh.as_str());
    for yo in [&yo, &new] {
        let _ = std::fs::remove_dir_all(&yo.state);
    }
}

/// Sending to a group refreshes `group_send` from `/.well-known/yo-hub`, caches the check per hub in `group-send`, and
/// `signout` cleans that file up.
#[test]
fn group_send_feature_is_cached_for_group_sends_and_cleaned_on_signout() {
    let hub = TestHub::start();
    let yo = Yo::new(&hub);
    yo.ok(&["register", &format!("Grps{}", name_number())]);
    let friend = someone(&hub);
    let group = yo.ok(&["groups", "create", "Pair", friend.user_id()]);
    let target = format!("group:{}", group["group"].as_str().unwrap());
    let cache = yo.state.join("group-send");
    assert!(!cache.exists());
    yo.ok(&["send", &target]);
    let text = std::fs::read_to_string(&cache).expect("cached after group send");
    assert!(text.contains(&hub.url()), "{text}");
    yo.ok(&["signout", "--yes", "--local"]);
    assert!(!cache.exists(), "removed on signout");
    let _ = std::fs::remove_dir_all(&yo.state);
}

/// `kill` on the app (a closed window, a logout) ends it as `q` does: the terminal as it was, no listener left behind.
#[test]
fn the_app_ends_cleanly_when_it_is_told_to() {
    let hub = TestHub::start();
    let yo = Yo::new(&hub);
    yo.ok(&["register", &format!("Kill{}", name_number())]);
    for (signal, code) in [("-TERM", 143), ("-HUP", 129)] {
        let mut command = yo.command();
        command.arg("tui");
        let mut app = Terminal::open(command, 80, 24);
        app.wait_for("No friends yet");
        assert_eq!(yo.ok(&["status"])["listening"], true);
        assert!(!app.usable());
        app.signal(signal);
        assert_eq!(app.process.exit_within(std::time::Duration::from_secs(10)), Some(code), "{signal}");
        assert!(app.usable(), "{signal}");
        app.wait_for("\x1b[?1049l");
        app.wait_for("\x1b[?1000l");
        assert_eq!(yo.ok(&["status"])["listening"], false, "{signal}: its listener runs on");
    }
    let _ = std::fs::remove_dir_all(&yo.state);
}

/// Without a terminal the app says so, in JSON as every error in a pipe.
#[test]
fn the_app_needs_a_terminal() {
    let state = state_dir();
    for args in [&["tui"][..], &["--tui"], &["tui", "--state", state.to_str().unwrap()]] {
        let out = std::process::Command::new(YO).env("YO_STATE", &state).args(args).output().unwrap();
        assert_eq!(out.status.code(), Some(2), "{args:?}: {}", String::from_utf8_lossy(&out.stderr));
        assert!(out.stdout.is_empty());
        let said: serde_json::Value = serde_json::from_slice(&out.stderr).unwrap();
        assert!(said["error"].as_str().unwrap().contains("needs a terminal"), "{said}");
    }
}

/// On a terminal `yo sync` says who sent a Yo, by name; in a pipe the JSON stays as it was.
#[test]
fn sync_is_text_on_a_terminal() {
    let hub = TestHub::start();
    let (yo, bob) = (Yo::new(&hub), Yo::new(&hub));
    let (name, other) = (format!("Sync{}", name_number()), format!("Bob{}", name_number()));
    yo.ok(&["register", &name]);
    bob.ok(&["register", &other]);
    yo.ok(&["friends", "add", &other]);
    let on_a_terminal = |args: &[&str]| {
        let mut command = yo.command();
        command.args(args).env("NO_COLOR", "1");
        let mut terminal = Terminal::open(command, 80, 24);
        assert_eq!(terminal.process.exit_within(std::time::Duration::from_secs(60)), Some(0));
        terminal.wait_for("\n");
        terminal.written()
    };
    bob.ok(&["send", &name]);
    let said = on_a_terminal(&["sync", "--wait", "10"]);
    assert!(said.contains(&format!("Yo from {}  now", other.to_uppercase())), "{said}");
    assert!(on_a_terminal(&["sync"]).contains("Nothing new"));
    bob.ok(&["send", &name]);
    let events = yo.ok(&["sync", "--wait", "10"]);
    let yos: Vec<_> = events.as_array().unwrap().iter().filter(|e| e["type"] == "message").collect();
    assert!(yos.len() == 1 && yos[0].get("from_name").is_none(), "{events}");
    for state in [&yo.state, &bob.state] {
        let _ = std::fs::remove_dir_all(state);
    }
}

/// `yo groups` shows "group:ab12", and what it shows is what the other commands take; the bare id as before.
#[test]
fn a_group_goes_by_the_id_it_is_shown_with() {
    let hub = TestHub::start();
    let yo = Yo::new(&hub);
    yo.ok(&["register", &format!("Ids{}", name_number())]);
    let (anna, ben) = (someone(&hub), someone(&hub));
    let group = yo.ok(&["groups", "create", "Trio", anna.user_id()])["group"].as_str().unwrap().to_owned();
    let shown = format!("group:{group}");
    let name = || yo.ok(&["groups"])[0]["name"].clone();
    yo.ok(&["groups", "rename", &shown, "Two"]);
    assert_eq!(name(), "Two");
    yo.ok(&["groups", "rename", &group, "Three"]);
    assert_eq!(name(), "Three");
    assert_eq!(yo.ok(&["groups", "add", &shown, ben.user_id()])["added"], serde_json::json!([ben.user_id()]));
    yo.ok(&["groups", "remove", &shown, ben.user_id()]);
    yo.ok(&["groups", "leave", &shown]);
    assert_eq!(yo.ok(&["groups"])[0]["left"], true);
    let _ = std::fs::remove_dir_all(&yo.state);
}

/// `yo status --state DIR`, as the help writes its flags.
#[test]
fn the_state_may_follow_the_command() {
    let hub = TestHub::start();
    let yo = Yo::new(&hub);
    let me = yo.ok(&["register", &format!("After{}", name_number())]);
    let nowhere = state_dir();
    let mut command = yo.command();
    command.env("YO_STATE", &nowhere).args(["whoami", "--state", yo.state.to_str().unwrap()]);
    let out = command.output().unwrap();
    let said: serde_json::Value = serde_json::from_slice(&out.stdout).unwrap_or_default();
    assert_eq!(said["user"], me["user"], "{}", String::from_utf8_lossy(&out.stderr));
    assert!(!nowhere.exists());
    let _ = std::fs::remove_dir_all(&yo.state);
}

/// Whoever became a friend by a yes or a first Yo has a name on the account's other devices, as one added has: the core
/// keeps them without one.
#[test]
fn a_friend_the_core_made_has_a_name_on_a_linked_device() {
    for vault in [false, true] {
        let mut config = oy_hub::config::Config::for_tests();
        config.yo_mut().vault = vault;
        config.yo_mut().add_devices = true;
        let hub = TestHub::start_with(config, "127.0.0.1:0");
        let (yo, asker, written) = (Yo::new(&hub), Yo::new(&hub), Yo::new(&hub));
        let [me, asks, wrote] = ["Me", "Asks", "Wrote"].map(|name| format!("{name}{}", name_number()));
        for (who, name) in [(&yo, &me), (&asker, &asks), (&written, &wrote)] {
            who.ok(&["register", name]);
        }
        if vault {
            yo.ok(&["recovery", "rotate"]);
            assert_eq!(yo.ok(&["vault", "migrate"])["migrated"], "Made");
        }
        let by_id = someone(&hub);
        yo.ok(&["send", by_id.user_id()]);
        asker.ok(&["send", &me]);
        yo.ok(&["sync", "--wait", "10"]);
        yo.ok(&["requests", "accept", &asks]);
        yo.ok(&["send", &wrote]);
        let names = |device: &Yo| {
            let friends = device.ok(&["friends"]);
            let named = friends.as_array().unwrap().iter().map(|f| f["name"].as_str().unwrap_or("none").to_owned());
            let mut names: Vec<String> = named.collect();
            names.sort();
            names
        };
        let all = [asks.as_str(), wrote.as_str(), by_id.username().unwrap()];
        assert_eq!(names(&yo), all, "vault {vault}: kept");

        let second = Yo::new(&hub);
        let mut link = second.command();
        link.args(["signin", "--link"]).stdout(std::process::Stdio::piped()).stderr(std::process::Stdio::null());
        let mut child = link.spawn().unwrap();
        let mut line = String::new();
        let mut said = std::io::BufReader::new(child.stdout.take().unwrap());
        std::io::BufRead::read_line(&mut said, &mut line).unwrap();
        let text = serde_json::from_str::<serde_json::Value>(&line).unwrap()["link"].as_str().unwrap().to_owned();
        yo.ok(&["link-approve", &text]);
        assert!(child.wait().unwrap().success());
        assert_eq!(names(&second), all, "vault {vault}: on the linked device");
        for state in [&yo.state, &asker.state, &written.state, &second.state] {
            let _ = std::fs::remove_dir_all(state);
        }
    }
}

/// A hub with room for few waiting Yos a device, an account whose `yo` was off while its other device got more.
fn off_for_long(state: std::path::PathBuf) -> (TestHub, Yo, Client) {
    let mut config = oy_hub::config::Config::for_tests();
    config.limits.max_pending_per_device = 12;
    config.yo_mut().add_devices = true;
    let hub = TestHub::start_with(config, "127.0.0.1:0");
    let name = format!("Off{}", name_number());
    let yo = Yo { state, hub: hub.url() };
    yo.ok(&["register", &name]);
    let secret: [u8; 32] = std::fs::read(yo.state.join("account")).unwrap().try_into().unwrap();
    let mut used = Client::register_username(Http::new(hub.url()), &name, Some(secret), None, Push::none()).unwrap();
    let mut friend = someone(&hub);
    friend.send(&name, Content::Yo).unwrap();
    yo.ok(&["sync", "--wait", "10"]);
    yo.ok(&["requests", "accept", friend.username().unwrap()]);
    for _ in 0..2 {
        friend.sync(0).unwrap();
        friend.after_sync().unwrap();
        used.sync(0).unwrap();
        used.after_sync().unwrap();
        used.acknowledge_only(|_| true);
        yo.ok(&["sync"]);
    }
    let _ = used.maintenance();
    for _ in 0..20 {
        friend.send(&name, Content::Yo).unwrap();
        used.sync(0).unwrap();
        used.acknowledge_only(|_| true);
        let _ = used.maintenance();
    }
    (hub, yo, friend)
}

const MISSING: &str = "This device was off for a long time, so some Yos are missing here.";

fn missed(events: &serde_json::Value) -> usize {
    events.as_array().unwrap().iter().filter(|e| **e == serde_json::json!({ "type": "missed" })).count()
}

/// The device was off for so long that the hub kept no more for it: `yo sync` says once that Yos are missing, beside
/// those that came. Killed before it said so, the next one does.
#[test]
fn sync_says_once_that_yos_are_missing() {
    let (_hub, yo, _friend) = off_for_long(state_dir());
    let mut killed = yo.command();
    killed.args(["sync"]).env("YO_DIE_AT", "carried out");
    assert_eq!(killed.output().unwrap().status.code(), None, "killed before a word");
    let events = yo.ok(&["sync"]);
    assert_eq!(missed(&events), 1, "{events}");
    assert_eq!(missed(&yo.ok(&["sync"])), 0, "once");
    let _ = std::fs::remove_dir_all(&yo.state);
}

/// On a terminal in the apps' words; kept quiet (`-q`) it is not said, so a later one says it.
#[test]
fn missing_yos_are_said_on_a_terminal_in_the_apps_words() {
    let (_hub, yo, _friend) = off_for_long(state_dir());
    assert_eq!(yo.command().args(["-q", "sync"]).output().unwrap().status.code(), Some(0));
    let sync = || {
        let mut command = yo.command();
        command.arg("sync").env("NO_COLOR", "1");
        let mut terminal = Terminal::open(command, 80, 24);
        assert_eq!(terminal.process.exit_within(Duration::from_secs(60)), Some(0));
        terminal.wait_for("\n");
        terminal.written()
    };
    let said = sync();
    assert_eq!(said.matches(MISSING).count(), 1, "{said}");
    assert!(sync().contains("Nothing new"), "once");
    let _ = std::fs::remove_dir_all(&yo.state);
}

/// The app says it too, from its listener.
#[test]
fn the_app_says_that_yos_are_missing() {
    let (_hub, yo, _friend) = off_for_long(state_dir());
    let mut command = yo.command();
    command.arg("tui").env("NO_COLOR", "1");
    let mut app = Terminal::open(command, 80, 24);
    app.wait_for(MISSING);
    app.signal("-TERM");
    assert_eq!(app.process.exit_within(Duration::from_secs(10)), Some(143));
    assert_eq!(missed(&yo.ok(&["sync"])), 0, "once");
    let _ = std::fs::remove_dir_all(&yo.state);
}

/// `yo listen` gives it as an event of its own, once, also when it starts again; what comes after goes on.
#[test]
fn listen_says_once_that_yos_are_missing() {
    let (_hub, yo, mut friend) = off_for_long(state_dir());
    let me = yo.ok(&["whoami"])["username"].as_str().unwrap().to_owned();
    let mut said = 0;
    for _ in 0..2 {
        let mut listen = yo.command();
        listen.arg("listen").stderr(std::process::Stdio::null());
        let (_listen, out) = Process::spawn_piped(listen);
        let mut lines = std::io::BufRead::lines(out);
        let mut next = || serde_json::from_str::<serde_json::Value>(&lines.next().unwrap().unwrap()).unwrap();
        assert_eq!(next()["type"], "ready");
        std::thread::sleep(Duration::from_secs(2));
        // Until a Yo sent now.
        let sent = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_millis() as u64;
        friend.send(&me, Content::Yo).unwrap();
        loop {
            let event = next();
            said += usize::from(event["type"] == "missed");
            if event["type"] == "message" && event["sent_at_ms"].as_u64().unwrap() >= sent {
                break;
            }
        }
    }
    assert_eq!(said, 1);
    let _ = std::fs::remove_dir_all(&yo.state);
}

/// `yo serve` with one account, as a service's host uses it.
struct Served {
    yo: Yo,
    root: std::path::PathBuf,
    _serve: Process,
}

impl Served {
    /// A place for an account to be served from; short, a socket's path is.
    fn root() -> std::path::PathBuf {
        let root = std::env::temp_dir().join(format!("yo-srv-{}", random_u64()));
        std::fs::create_dir_all(&root).unwrap();
        root
    }

    /// The account in `root/account`; `late`: where `yo serve` takes a moment longer (`YO_LATE_AT`).
    fn start(root: std::path::PathBuf, yo: Yo, late: &str) -> Served {
        let mut command = yo.command();
        command.arg("serve").arg(root.join("sock")).arg("--root").arg(&root).env("YO_LATE_AT", late);
        let served = Served { yo, root, _serve: Process::spawn(command) };
        let start = std::time::Instant::now();
        while std::os::unix::net::UnixStream::connect(served.root.join("sock")).is_err() {
            assert!(start.elapsed() < Duration::from_secs(20), "yo serve did not start");
            std::thread::sleep(Duration::from_millis(20));
        }
        served
    }

    /// An account with a friend and `waiting` Yos of theirs not fetched yet.
    fn with_friend(late: &str, waiting: usize) -> (Served, Friend, TestHub) {
        let hub = TestHub::start();
        let root = Served::root();
        let name = format!("Srv{}", name_number());
        let yo = Yo { state: root.join("account"), hub: hub.url() };
        yo.ok(&["register", &name]);
        let mut client = someone(&hub);
        client.send(&name, Content::Yo).unwrap();
        yo.ok(&["sync", "--wait", "10"]);
        yo.ok(&["requests", "accept", client.username().unwrap()]);
        let mut friend = Friend { client, to: name };
        for _ in 0..waiting {
            friend.yo();
        }
        (Served::start(root, yo, late), friend, hub)
    }

    /// A connection that says nothing yet.
    fn connect(&self) -> Host {
        Host(std::io::BufReader::new(std::os::unix::net::UnixStream::connect(self.root.join("sock")).unwrap()))
    }

    fn ask(&self, host: &Host) {
        let env: serde_json::Map<String, serde_json::Value> = (self.yo.command().get_envs())
            .filter_map(|(k, v)| Some((k.to_str()?.to_owned(), serde_json::json!(v?.to_str()?))))
            .filter(|(k, _)| k != "YO_STATE" && k != "YO_BIN")
            .collect();
        let request = serde_json::json!({ "state": self.yo.state, "env": env, "listen": true });
        std::io::Write::write_all(&mut host.0.get_ref(), format!("{request}\n").as_bytes()).unwrap();
    }

    fn listen(&self) -> Host {
        let host = self.connect();
        self.ask(&host);
        host
    }
}

impl Drop for Served {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.root);
    }
}

struct Friend {
    client: Client,
    to: String,
}

impl Friend {
    fn yo(&mut self) {
        self.client.send(&self.to, Content::Yo).unwrap();
    }
}

/// A service's host, listening.
struct Host(std::io::BufReader<std::os::unix::net::UnixStream>);

impl Host {
    /// The next event, `None` at the end of the connection or after `limit`.
    fn next(&mut self, limit: Duration) -> Option<serde_json::Value> {
        self.0.get_ref().set_read_timeout(Some(limit)).unwrap();
        let mut line = String::new();
        std::io::BufRead::read_line(&mut self.0, &mut line).ok().filter(|n| *n > 0)?;
        serde_json::from_str(&line).ok()
    }

    /// How many events of `kind` come, until none does for `quiet` or `most` came.
    fn count(&mut self, kind: &str, most: usize, quiet: Duration) -> usize {
        let mut n = 0;
        while n < most {
            let Some(event) = self.next(quiet) else { break };
            n += usize::from(event["type"] == kind);
        }
        n
    }
}

/// Through `yo serve` a listener gets it the same way, once; one that is gone when it comes does not lose it.
#[test]
fn serve_gives_missing_yos_to_a_listener_once() {
    let root = Served::root();
    let (_hub, yo, _friend) = off_for_long(root.join("account"));
    let served = Served::start(root, yo, "");
    drop(served.listen());
    assert_eq!(served.listen().count("missed", usize::MAX, Duration::from_secs(3)), 1);
    assert_eq!(served.listen().count("missed", usize::MAX, Duration::from_secs(2)), 0, "once");
}

/// Each request is read in a thread of its own: one of a host gone since may be read after the next host's. The one that
/// connected last listens, and what waits comes to it.
#[test]
fn a_late_request_of_an_older_host_does_not_take_over() {
    let (served, mut friend, _hub) = Served::with_friend("", 3);
    let before = served.connect();
    let mut now = served.listen();
    assert_eq!(now.next(Duration::from_secs(10)).unwrap()["type"], "ready");
    served.ask(&before);
    drop(before);
    std::thread::sleep(Duration::from_millis(300));
    friend.yo();
    assert_eq!(now.count("message", 4, Duration::from_secs(5)), 4);
}

/// A host that comes in the moment the one before is let go keeps its place.
#[test]
fn a_host_that_comes_as_the_one_before_is_let_go_listens() {
    let (served, mut friend, _hub) = Served::with_friend("let go", 0);
    let mut before = served.listen();
    assert_eq!(before.next(Duration::from_secs(10)).unwrap()["type"], "ready");
    drop(before);
    std::thread::sleep(Duration::from_millis(200));
    let mut now = served.listen();
    std::thread::sleep(Duration::from_millis(1000));
    friend.yo();
    assert_eq!(now.count("message", 1, Duration::from_secs(5)), 1);
}

/// A Yo comes with nobody there and the receiving stops: a host that comes in that moment gets it, and those after it.
#[test]
fn a_host_that_comes_as_receiving_stops_gets_what_comes_after() {
    let (served, mut friend, _hub) = Served::with_friend("held", 0);
    let mut before = served.listen();
    assert_eq!(before.next(Duration::from_secs(10)).unwrap()["type"], "ready");
    // Its long poll is under way.
    std::thread::sleep(Duration::from_millis(1000));
    drop(before);
    std::thread::sleep(Duration::from_millis(100));
    friend.yo();
    std::thread::sleep(Duration::from_millis(200));
    let mut now = served.listen();
    assert_eq!(now.count("message", 1, Duration::from_secs(5)), 1, "the one held");
    std::thread::sleep(Duration::from_millis(1000));
    friend.yo();
    assert_eq!(now.count("message", 1, Duration::from_secs(5)), 1, "the next");
}

/// A `yo send` that reads the inbox (nothing did for an hour) leaves the word that Yos are missing to who shows events.
#[test]
fn a_send_does_not_swallow_that_yos_are_missing() {
    let (_hub, yo, friend) = off_for_long(state_dir());
    let _ = std::fs::remove_file(yo.state.join("fetched"));
    yo.ok(&["send", friend.user_id()]);
    assert!(yo.state.join("fetched").exists(), "it read the inbox");
    let events = yo.ok(&["sync"]);
    assert_eq!(missed(&events), 1, "{events}");
    assert!(events.as_array().unwrap().iter().any(|e| e["type"] == "message"));
    assert_eq!(missed(&yo.ok(&["sync"])), 0, "once");
    let _ = std::fs::remove_dir_all(&yo.state);
}

/// A hub that keeps vaults only (`vault_enforce`): a lookup of an account with one brings its identity.
fn vaults_only() -> TestHub {
    let mut config = oy_hub::config::Config::for_tests();
    config.yo_mut().vault = true;
    config.yo_mut().add_devices = true;
    config.yo_mut().vault_enforce = true;
    TestHub::start_with(config, "127.0.0.1:0")
}

/// A person with a vault, who knows the hub by its public name (here `localhost`), and their user id.
fn with_a_vault(hub: &TestHub) -> (Yo, String) {
    let person = Yo { hub: hub.url().replace("127.0.0.1", "localhost"), ..Yo::new(hub) };
    let user = person.ok(&["register", &format!("Vlt{}", name_number())])["user"].as_str().unwrap().to_owned();
    person.ok(&["recovery", "rotate"]);
    assert_eq!(person.ok(&["vault", "migrate"])["migrated"], "Made");
    (person, user)
}

fn yos_of(events: &serde_json::Value) -> usize {
    events.as_array().unwrap().iter().filter(|e| e["type"] == "message" && e["content"] == "yo").count()
}

/// A service talks to the hub of its own node at `127.0.0.1`, people under its public name, which their identities are
/// bound to: told the network's name (`YO_NETWORK`, `--network`) it answers an account with a vault. Without it the
/// identity is another network's, and nothing goes.
#[test]
fn a_service_at_its_nodes_own_address_answers_an_account_with_a_vault() {
    let hub = vaults_only();
    let (person, user) = with_a_vault(&hub);
    let service = Yo::new(&hub);
    let name = format!("Svc{}", name_number());
    service.ok(&["register", &name]);
    person.ok(&["add", &name]);
    assert_eq!(person.ok(&["send", &name])["sent"], true);
    assert_eq!(yos_of(&service.ok(&["sync", "--wait", "1"])), 0, "no name given: not even shown");
    let (code, said) = service.run(&["send", &user]);
    assert!(code != 0 || said["sent"] == false, "no name given: {said}");
    assert_eq!(yos_of(&person.ok(&["sync", "--wait", "1"])), 0);

    let named = |args: &[&str]| {
        let out = service.command().env("YO_NETWORK", "localhost").args(args).output().unwrap();
        assert!(out.status.success(), "{args:?}: {}", String::from_utf8_lossy(&out.stderr));
        serde_json::from_slice::<serde_json::Value>(&out.stdout).unwrap()
    };
    assert_eq!(person.ok(&["send", &name])["sent"], true);
    let came = named(&["sync", "--wait", "2"]);
    assert_eq!(yos_of(&came), 1, "{came} {}", named(&["status"]));
    assert_eq!(named(&["send", &user])["sent"], true);
    assert!(yos_of(&person.ok(&["sync", "--wait", "2"])) >= 1, "the answer is there");
    assert_eq!(service.ok(&["--network", "localhost", "send", &user])["sent"], true);
    assert_eq!(yos_of(&person.ok(&["sync", "--wait", "2"])), 1);
}

/// The same through `yo serve`, which holds the services' accounts of a node: the name comes with the request.
#[test]
fn serve_takes_the_networks_name_with_a_request() {
    let hub = vaults_only();
    let (person, user) = with_a_vault(&hub);
    let root = Served::root();
    let yo = Yo { state: root.join("account"), hub: hub.url() };
    yo.ok(&["register", &format!("Svc{}", name_number())]);
    let served = Served::start(root, yo, "");
    let mut env: serde_json::Map<String, serde_json::Value> = (served.yo.command().get_envs())
        .filter_map(|(k, v)| Some((k.to_str()?.to_owned(), serde_json::json!(v?.to_str()?))))
        .filter(|(k, _)| k != "YO_STATE" && k != "YO_BIN")
        .collect();
    env.insert("YO_NETWORK".into(), serde_json::json!("localhost"));
    let mut host = served.connect();
    let request = serde_json::json!({ "state": served.yo.state, "env": env, "command": ["send", user] });
    std::io::Write::write_all(&mut host.0.get_ref(), format!("{request}\n").as_bytes()).unwrap();
    let answer = host.next(Duration::from_secs(20)).unwrap();
    assert!(answer.to_string().contains("\"sent\":true"), "{answer}");
    let events = person.ok(&["sync", "--wait", "2"]);
    assert!(events.to_string().contains(served.yo.ok(&["whoami"])["user"].as_str().unwrap()), "{events}");
}

/// A device that is not in the account's vault yet cannot remove another where the hub keeps vaults only (`409 vault`):
/// it says what to do, and both ways it names work.
#[test]
fn a_device_outside_the_vault_says_how_to_remove_another() {
    let hub = vaults_only();
    let holder = Yo::new(&hub);
    let name = format!("Out{}", name_number());
    holder.ok(&["register", &name]);
    // Devices of before the vault.
    let beside = || {
        let yo = Yo::new(&hub);
        std::fs::create_dir_all(&yo.state).unwrap();
        std::fs::copy(holder.state.join("account"), yo.state.join("account")).unwrap();
        yo.ok(&["register", &name]);
        yo
    };
    let (outside, first, second) = (beside(), beside(), beside());
    let number = |yo: &Yo| {
        let devices = yo.ok(&["devices"]);
        devices.as_array().unwrap().iter().find(|d| d["this"] == true).unwrap()["number"].to_string()
    };
    let (first, second) = (number(&first), number(&second));
    let key = holder.ok(&["recovery", "rotate"])["recovery_key"].as_str().unwrap().to_owned();
    assert_eq!(holder.ok(&["vault", "migrate"])["migrated"], "Made");

    let (code, said) = outside.run(&["devices", "remove", &first]);
    let text = said["error"].as_str().unwrap();
    assert_eq!((code, said["retryable"].as_bool()), (1, Some(false)), "{said}");
    assert!(text.contains("open Yo on your other device, then try again"), "{said}");
    assert!(text.contains("yo signout, then yo signin --recovery-key"), "{said}");
    assert_eq!(holder.ok(&["devices"]).as_array().unwrap().len(), 4, "none removed");

    // The other device opened Yo: nothing else is needed here.
    holder.ok(&["sync"]);
    assert_eq!(outside.ok(&["devices", "remove", &first])["removed"].to_string(), first);
    assert_eq!(holder.ok(&["devices"]).as_array().unwrap().len(), 3);

    // No other device: signed out and in again with the Recovery Key.
    outside.ok(&["signout", "--yes"]);
    outside.ok(&["signin", "--recovery-key", &key]);
    outside.ok(&["devices", "remove", &second]);
    let left = outside.ok(&["devices"]);
    let left: Vec<String> = left.as_array().unwrap().iter().map(|d| d["number"].to_string()).collect();
    assert!(!left.is_empty() && !left.contains(&second), "{left:?}");
}

/// An account with 16 devices: a phone signed in to make room takes the place itself, so one more has to go.
#[test]
fn a_sign_in_to_a_full_account_says_that_a_phone_takes_a_place_too() {
    let mut config = oy_hub::config::Config::for_tests();
    config.yo_mut().vault = true;
    config.yo_mut().add_devices = true;
    let hub = TestHub::start_with(config, "127.0.0.1:0");
    let yo = Yo::new(&hub);
    let name = format!("Full{}", name_number());
    yo.ok(&["register", &name]);
    let key = yo.ok(&["recovery", "rotate"])["recovery_key"].as_str().unwrap().to_owned();
    yo.ok(&["vault", "migrate"]);
    let secret: [u8; 32] = std::fs::read(yo.state.join("account")).unwrap().try_into().unwrap();
    for _ in 2..=16 {
        Client::register_username(Http::new(hub.url()), &name, Some(secret), None, Push::none()).unwrap();
    }
    let new = Yo::new(&hub);
    let (code, said) = new.run(&["signin", "--recovery-key", &key]);
    let text = said["error"].as_str().unwrap();
    assert_eq!(code, 1, "{said}");
    assert!(text.contains("16 devices: remove one on another device"), "{said}");
    assert!(text.contains("it takes the freed place, so remove one more there"), "{said}");
    assert!(text.ends_with("then yo signin again"), "{said}");
}
