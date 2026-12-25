//! A sign-in while the hub is away for a moment (`503`: no leader just now, or the connection breaks off): it goes on by
//! itself for a while as the one it is, by a new name, the account's key, a door of its vault or a link.

use std::sync::atomic::{AtomicI64, AtomicUsize, Ordering::SeqCst};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use yo::{HttpResult, HttpTransport, YoClient, YoError};
use yo_tests::{random_u64, register_on, username, Disk, Http, TestHub};

/// What a request met.
#[derive(Clone, Copy, Debug, PartialEq)]
enum Met {
    /// The hub, as always.
    Hub,
    /// `503`, nothing done.
    Later,
    /// `503` though it was done: the hub cannot tell (a write whose majority came too late).
    LaterDone,
    /// No connection: the hub never had it.
    Lost,
    /// The answer lost on its way back.
    LostDone,
    /// Another answer, the hub not asked.
    Says(u16),
}

/// The phone's line: the requests from `from` on meet `met`, `times` of them.
struct Line {
    http: Arc<Http>,
    from: AtomicI64,
    times: AtomicI64,
    met: Met,
    after: Option<u64>,
    asked: AtomicUsize,
    /// When each came that met `met`.
    at: Mutex<Vec<Instant>>,
    /// The registrations sent, whole.
    registered: Mutex<Vec<Vec<u8>>>,
}

impl Line {
    fn new(hub: &TestHub, from: i64, times: i64, met: Met) -> Arc<Self> {
        Self::naming(hub, from, times, met, Some(0))
    }

    fn naming(hub: &TestHub, from: i64, times: i64, met: Met, after: Option<u64>) -> Arc<Self> {
        Arc::new(Line {
            http: Http::new(hub.url()),
            from: from.into(),
            times: times.into(),
            met,
            after,
            asked: AtomicUsize::new(0),
            at: Mutex::default(),
            registered: Mutex::default(),
        })
    }

    fn met(&self) -> usize {
        self.at.lock().unwrap().len()
    }
}

impl HttpTransport for Line {
    fn opened(&self, _: String, _: String, _: u16) {}

    fn request(&self, method: String, path: String, headers: Vec<yo::Header>, body: Vec<u8>) -> HttpResult {
        self.asked.fetch_add(1, SeqCst);
        if path == oyip::net::api::REGISTER {
            self.registered.lock().unwrap().push(body.clone());
        }
        let ask = || {
            let headers: Vec<_> = headers.iter().map(|h| (h.name.clone(), h.value.clone())).collect();
            match yo_core::Transport::request_headers(self.http.as_ref(), &method, &path, &headers, &body) {
                Ok((r, said)) => {
                    let headers = said.into_iter().map(|(name, value)| yo::Header { name, value }).collect();
                    HttpResult { status: r.status, body: r.body, error: None, headers }
                }
                Err(e) => HttpResult { status: 0, body: Vec::new(), error: Some(e), headers: Vec::new() },
            }
        };
        let now = self.from.fetch_sub(1, SeqCst) <= 0 && self.times.fetch_sub(1, SeqCst) > 0;
        let met = if now { self.met } else { Met::Hub };
        if met == Met::Hub {
            return ask();
        }
        self.at.lock().unwrap().push(Instant::now());
        if [Met::LaterDone, Met::LostDone].contains(&met) {
            ask();
        }
        let headers = self.after.map(|s| yo::Header { name: "retry-after".into(), value: s.to_string() });
        match met {
            Met::Lost | Met::LostDone => {
                HttpResult { status: 0, body: Vec::new(), error: Some("broke off".into()), headers: Vec::new() }
            }
            Met::Says(status) => HttpResult { status, body: Vec::new(), error: None, headers: Vec::new() },
            _ => HttpResult { status: 503, body: Vec::new(), error: None, headers: headers.into_iter().collect() },
        }
    }
}

const WAYS: [&str; 4] = ["name", "key", "door", "link"];

/// An account (none yet for a new name) and what signs another phone in to it by `way`.
struct Way {
    way: &'static str,
    hub: TestHub,
    name: String,
    secret: Vec<u8>,
    old: Option<Arc<YoClient>>,
    door: Option<String>,
    linked: Option<yo::YoLinked>,
}

impl Way {
    fn new(way: &'static str) -> Self {
        yo::set_vault_scope("127.0.0.1".into(), "yo".into()).unwrap();
        let mut c = oy_hub::config::Config::for_tests();
        c.yo_mut().add_devices = true;
        let vault = ["door", "link"].contains(&way);
        (c.yo_mut().vault, c.yo_mut().vault_enforce) = (vault, vault);
        let hub = TestHub::start_with(c, "127.0.0.1:0");
        let mut made = Way { way, hub, name: String::new(), secret: Vec::new(), old: None, door: None, linked: None };
        made.next();
        made
    }

    fn app(&self) -> Arc<Line> {
        Line::new(&self.hub, 0, 0, Met::Hub)
    }

    /// Another account at the same hub.
    fn next(&mut self) {
        self.name = username(random_u64() % 1_000_000_000);
        self.secret = (0..4).flat_map(|_| random_u64().to_le_bytes()).collect();
        if self.way == "name" {
            return;
        }
        let (name, key) = (self.name.clone(), vec![7; 32]);
        let old = register_on(self.app(), Disk::new(), key, name, None, None, None, 0, String::new()).unwrap();
        self.secret = old.account_secret();
        if self.way != "key" {
            old.set_vault_mode(yo::vault_mode(self.app()).unwrap()).unwrap();
            old.migrate_to_vault(None).unwrap();
            self.door = Some(old.new_vault_recovery_key().unwrap());
        }
        if self.way == "link" {
            let request = yo::link_start(self.app()).unwrap();
            old.link_approve(yo::link_offer(request.text.clone()).unwrap()).unwrap();
            self.linked = yo::link_wait(self.app(), request, 5).unwrap();
        }
        self.old = Some(old);
    }

    fn sign_in(&self, line: Arc<Line>, disk: &Arc<Disk>) -> Result<Arc<YoClient>, YoError> {
        self.sign_in_on(line, disk.db())
    }

    /// On the one database the app has open.
    fn sign_in_on(&self, line: Arc<Line>, db: Arc<yo::StateDb>) -> Result<Arc<YoClient>, YoError> {
        let (key, push) = (vec![7; 32], String::new());
        match self.way {
            "door" => {
                let door = yo::YoDoorSecret::RecoveryKey { key: self.door.clone().unwrap() };
                YoClient::register_through_door_db(line, db, key, None, door, 0, push)
            }
            "link" => {
                let l = self.linked.as_ref().unwrap();
                let linked = yo::YoLinked {
                    username: l.username.clone(),
                    account_secret: l.account_secret.clone(),
                    legacy_storage_key: l.legacy_storage_key.clone(),
                    vault: l.vault.clone(),
                };
                YoClient::register_linked_db(line, db, key, None, linked, 0, push)
            }
            _ => {
                let secret = Some(self.secret.clone());
                YoClient::register_username_db(
                    line,
                    db,
                    key,
                    None,
                    self.name.clone(),
                    secret,
                    None,
                    None,
                    None,
                    0,
                    push,
                    None,
                )
            }
        }
    }

    /// The account has this phone and the one it had, no other; in the vault where there is one.
    fn wrong(&self, new: Arc<YoClient>, disk: &Arc<Disk>) -> Option<String> {
        let user = self.old.as_ref().map_or_else(|| new.user_id(), |old| old.user_id());
        drop(new);
        let phone = YoClient::open_db(self.app(), disk.db(), vec![7; 32], false, None).unwrap();
        let devices = phone.own_devices().unwrap().len();
        if devices != 1 + usize::from(self.old.is_some()) || phone.user_id() != user {
            return Some(format!("{devices} devices, the same account: {}", phone.user_id() == user));
        }
        if ["door", "link"].contains(&self.way) {
            for client in [&phone, self.old.as_ref().unwrap(), &phone] {
                client.vault_sync().unwrap();
            }
            if !phone.has_vault() {
                return Some("not in the vault".into());
            }
        }
        None
    }
}

/// The hub away at any request of a sign-in, for three requests on end, whether or not it did what it was asked: one tap
/// is enough, and it stays one account, one device and one registration (so one attestation, one admit token).
#[test]
fn a_sign_in_goes_on_by_itself_while_the_hub_is_away() {
    yo::patience_for_tests(Duration::from_secs(20), Duration::from_millis(5));
    let mut wrong = Vec::new();
    for way in WAYS {
        let mut it = Way::new(way);
        for met in [Met::Later, Met::LaterDone, Met::Lost, Met::LostDone] {
            for from in 0.. {
                assert!(from < 80, "{way}: never through");
                let (disk, line) = (Disk::new(), Line::new(&it.hub, from, 3, met));
                let at = format!("{way}, {met:?} from request {from}");
                match it.sign_in(line.clone(), &disk) {
                    Err(error) => wrong.push(format!("{at}: {error}")),
                    Ok(new) => wrong.extend(it.wrong(new, &disk).map(|w| format!("{at}: {w}"))),
                }
                let mut registered = line.registered.lock().unwrap().clone();
                registered.dedup();
                if registered.len() > 1 {
                    wrong.push(format!("{at}: {} registrations", registered.len()));
                }
                it.next();
                if line.met() == 0 {
                    eprintln!("{way}, {met:?}: {from} requests");
                    break;
                }
            }
        }
    }
    assert!(wrong.is_empty(), "{} wrong:\n{}", wrong.len(), wrong.join("\n"));
}

/// Any other answer is the person's at once: too many tries, refused, taken, a hub in trouble; a wrong key too.
#[test]
fn every_other_answer_ends_a_sign_in_at_once() {
    yo::patience_for_tests(Duration::from_secs(20), Duration::from_millis(5));
    for way in WAYS {
        let it = Way::new(way);
        for status in [400, 403, 409, 429, 500, 507] {
            let line = Line::new(&it.hub, 0, 99, Met::Says(status));
            let failed = it.sign_in(line.clone(), &Disk::new()).map(|_| ()).unwrap_err();
            assert!(matches!(failed, YoError::Refused { status: s } if s == status), "{way}, {status}: {failed:?}");
            assert_eq!(line.asked.load(SeqCst), 1, "{way}, {status}: asked once");
        }
    }
    let mut it = Way::new("door");
    it.door = Some(yo_tests::backup::recovery_key([9; 16]));
    let line = it.app();
    let failed = it.sign_in(line.clone(), &Disk::new()).map(|_| ()).unwrap_err();
    assert!(matches!(failed, YoError::NotOnYo), "{failed:?}");
    assert_eq!(line.asked.load(SeqCst), 1, "a wrong key is asked once");
}

/// Past the time it fails as before, with longer and longer pauses until then; the person's next tap goes on with the
/// same device. The hub's `Retry-After` is kept to, and one longer than the time left is not waited for.
#[test]
fn a_sign_in_gives_up_after_a_while_and_a_tap_goes_on() {
    assert_eq!(yo::patience_of_the_apps(), (Duration::from_secs(15), Duration::from_millis(500)));
    let (patience, first) = (Duration::from_millis(1500), Duration::from_millis(100));
    yo::patience_for_tests(patience, first);
    for way in WAYS {
        for met in [Met::Later, Met::LostDone] {
            let (it, disk) = (Way::new(way), Disk::new());
            let line = Line::new(&it.hub, i64::from(way == "door"), i64::MAX, met);
            let failed = it.sign_in(line.clone(), &disk).map(|_| ()).unwrap_err();
            let ended = Instant::now();
            let known = matches!(failed, YoError::Refused { status: 503 } | YoError::Network { .. });
            assert!(known, "{way}, {met:?}: {failed:?}");
            let at = line.at.lock().unwrap().clone();
            let took = ended - at[0];
            assert!(took >= patience && took < patience * 2, "{way}, {met:?}: {took:?}");
            let pauses: Vec<_> = at.windows(2).map(|w| w[1] - w[0]).filter(|p| *p >= first / 2).collect();
            assert!(pauses.len() >= 3 && pauses[1] > pauses[0] && pauses[2] > pauses[1], "{way}: {pauses:?}");
            let new = it.sign_in(it.app(), &disk).unwrap();
            assert_eq!(it.wrong(new, &disk), None, "{way}, {met:?}");
        }
    }
    let it = Way::new("key");
    let line = Line::naming(&it.hub, 0, 1, Met::Later, Some(1));
    it.sign_in(line.clone(), &Disk::new()).unwrap();
    assert!(line.at.lock().unwrap()[0].elapsed() >= Duration::from_secs(1), "the pause the hub asks for");
    let line = Line::naming(&it.hub, 0, 1, Met::Later, Some(30));
    let began = Instant::now();
    assert!(matches!(it.sign_in(line, &Disk::new()), Err(YoError::Refused { status: 503 })));
    assert!(began.elapsed() < Duration::from_secs(1), "not waited for in vain");
}

/// The person's Cancel in a pause ends it there, not at the end of the time; what was saved can then be given up, and
/// a device the hub has by then goes.
#[test]
fn cancelled_a_sign_in_is_tried_no_more() {
    for way in WAYS {
        for met in [Met::Lost, Met::LostDone] {
            let (it, disk) = (Way::new(way), Disk::new());
            let line = Line::new(&it.hub, i64::from(way == "door"), i64::MAX, met);
            let db = disk.db();
            let (failed, took) = std::thread::scope(|s| {
                let trying = s.spawn(|| {
                    yo::patience_for_tests(Duration::from_secs(60), Duration::from_secs(20));
                    (it.sign_in_on(line.clone(), db.clone()).map(|_| ()).unwrap_err(), Instant::now())
                });
                while line.met() == 0 {
                    std::thread::sleep(Duration::from_millis(5));
                }
                std::thread::sleep(Duration::from_millis(300));
                let stopped = Instant::now();
                db.stop_trying();
                let (failed, ended) = trying.join().unwrap();
                (failed, ended - stopped)
            });
            assert!(matches!(failed, YoError::Network { .. }), "{way}: {failed:?}");
            assert!(took < Duration::from_secs(5), "{way}: {took:?}");
            let given_up = db.give_up_registration(it.app(), vec![7; 32]).unwrap().expect("saved");
            assert!(!disk.db().has_state().unwrap(), "{way}: nothing a later start goes on with");
            let left = given_up.leave();
            if let Some(old) = it.old.as_ref().filter(|_| way == "key") {
                assert_eq!(left.unwrap(), met == Met::LostDone, "{way}, {met:?}");
                assert_eq!(old.own_devices().unwrap().len(), 1);
            }
        }
    }
}

/// Past the device limit: the registration in place of the chosen device goes on as well, one device for one.
#[test]
fn a_sign_in_in_place_of_a_device_goes_on_too() {
    let it = Way::new("key");
    let old = it.old.as_ref().unwrap();
    for _ in 2..=16 {
        it.sign_in(it.app(), &Disk::new()).unwrap();
    }
    yo::patience_for_tests(Duration::from_secs(20), Duration::from_millis(5));
    for met in [Met::Later, Met::LaterDone, Met::Lost, Met::LostDone] {
        for from in 0..4 {
            let (disk, line) = (Disk::new(), Line::new(&it.hub, from, 3, met));
            let db = disk.db();
            assert!(matches!(it.sign_in_on(it.app(), db.clone()), Err(YoError::DeviceLimit { .. })));
            let number = old.own_devices().unwrap().iter().map(|d| d.number).max().unwrap();
            let secret = it.secret.clone();
            YoClient::register_replacing_db(line, db, vec![7; 32], None, secret, number)
                .map(|_| ())
                .unwrap_or_else(|e| panic!("{met:?} from request {from}: {e}"));
            assert_eq!(old.own_devices().unwrap().len(), 16, "{met:?} from request {from}");
        }
    }
}

/// The steps before it: the name's check, a link's start and its wait, the backup of an account of before.
#[test]
fn the_steps_before_a_sign_in_go_on_too() {
    yo::patience_for_tests(Duration::from_secs(20), Duration::from_millis(5));
    let hub = Way::new("name");
    let name = hub.name.clone();
    for (met, tapped, phase) in [
        (Met::Later, false, yo::YoNamePhase::Ok),
        (Met::Later, true, yo::YoNamePhase::Ok),
        (Met::Lost, true, yo::YoNamePhase::Ok),
        // Nobody waits for it: said at once, as before.
        (Met::Lost, false, yo::YoNamePhase::Offline),
        (Met::Says(429), true, yo::YoNamePhase::Offline),
    ] {
        let line = Line::new(&hub.hub, 0, 3, met);
        let field = yo::YoNameField::new(line.clone());
        field.device_done(0, None);
        let check = field.typed(name.clone(), false).unwrap();
        if tapped {
            assert!(matches!(field.sign_up(), yo::YoSignUp::Wait));
        }
        let shown = field.check(check);
        let through = phase == yo::YoNamePhase::Ok;
        assert!(shown.phase == phase, "{met:?}, tapped {tapped}");
        match (tapped, through) {
            (true, true) => assert!(matches!(shown.decided, Some(yo::YoSignUp::Go))),
            (true, false) => assert!(matches!(shown.decided, Some(yo::YoSignUp::Shake))),
            _ => assert!(shown.decided.is_none()),
        }
        assert_eq!(line.met(), if through { 3 } else { 1 }, "{met:?}, tapped {tapped}");
    }

    let it = Way::new("door");
    let old = it.old.as_ref().unwrap();
    for met in [Met::Later, Met::Lost] {
        let line = Line::new(&it.hub, 0, 3, met);
        let request = yo::link_start(line.clone()).unwrap();
        old.link_approve(yo::link_offer(request.text.clone()).unwrap()).unwrap();
        // Without a connection the apps ask again themselves.
        let line = Line::new(&it.hub, 0, 3, Met::Later);
        assert!(yo::link_wait(line.clone(), request, 5).unwrap().is_some());
        assert_eq!(line.met(), 3);
        let line = Line::new(&it.hub, 0, 3, met);
        let key = yo_tests::backup::recovery_key([9; 16]);
        let none = yo::open_backup(line.clone(), None, yo::YoDoor::RecoveryKey { key }).unwrap();
        assert!(none.is_none() && line.met() == 3, "{met:?}");
    }
}

/// Cancel while Sign Up waits for the name check: it ends then, signs up nobody, and the name is checked anew.
#[test]
fn cancelled_a_sign_up_does_not_wait_for_the_name() {
    let hub = Way::new("name");
    for met in [Met::Later, Met::Lost] {
        let line = Line::new(&hub.hub, 0, i64::MAX, met);
        let field = yo::YoNameField::new(line.clone());
        field.device_done(0, None);
        let check = field.typed(hub.name.clone(), false).unwrap();
        assert!(matches!(field.sign_up(), yo::YoSignUp::Wait));
        let (shown, took) = std::thread::scope(|s| {
            let checking = s.spawn(|| {
                yo::patience_for_tests(Duration::from_secs(60), Duration::from_secs(4));
                let shown = field.check(check);
                (shown, Instant::now())
            });
            while line.met() == 0 {
                std::thread::sleep(Duration::from_millis(5));
            }
            std::thread::sleep(Duration::from_millis(100));
            let cancelled = Instant::now();
            let again = field.check_anew(hub.name.clone(), false).unwrap();
            assert!(again != check && !field.state().signup_pending, "{met:?}");
            let (shown, ended) = checking.join().unwrap();
            line.times.store(0, SeqCst);
            let anew = field.check(again);
            assert!(anew.phase == yo::YoNamePhase::Ok && anew.decided.is_none(), "{met:?}");
            (shown, ended - cancelled)
        });
        assert!(shown.decided.is_none() && took < Duration::from_secs(2), "{met:?}: {took:?}");
        assert!(matches!(field.sign_up(), yo::YoSignUp::Go), "{met:?}: tapped again");
    }
}

/// The hub was away for the whole name check: Sign Up tapped once it is back checks the name again and goes on by that.
#[test]
fn a_name_that_could_not_be_checked_is_checked_again_for_sign_up() {
    let hub = Way::new("name");
    for met in [Met::Later, Met::Lost, Met::Says(429)] {
        let line = Line::new(&hub.hub, 0, 1, met);
        let field = yo::YoNameField::new(line.clone());
        field.device_done(0, None);
        let check = field.typed(hub.name.clone(), false).unwrap();
        assert!(field.check(check).phase == yo::YoNamePhase::Offline, "{met:?}");
        let again = field.check_anew(hub.name.clone(), false).unwrap();
        assert!(matches!(field.sign_up(), yo::YoSignUp::Wait), "{met:?}");
        assert!(matches!(field.check(again).decided, Some(yo::YoSignUp::Go)), "{met:?}");
    }
}
