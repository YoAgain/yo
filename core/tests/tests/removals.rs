//! A device taken out of the account (Devices › Remove) as the apps do it: what it asks of the hub, one after the other.

use std::sync::atomic::{AtomicU64, Ordering::SeqCst};
use std::sync::{Arc, Mutex};
use std::time::Duration;
use yo::{Header, HttpResult, HttpTransport, YoClient, YoTakenOut};
use yo_tests::{name_number, username, AppClient, Disk, Http, Process, TestHub};

/// The app's transport over a line each request takes `ms` on, noting what was asked.
struct Line {
    http: Arc<Http>,
    ms: AtomicU64,
    asked: Mutex<Vec<String>>,
    /// What goes wrong next: from the first request to this route on, for so many requests.
    cut: Mutex<Option<Cut>>,
}

struct Cut {
    at: &'static str,
    /// The hub took that first one, only its answer is lost.
    arrives: bool,
    lasts: usize,
    began: bool,
}

impl Line {
    fn new(hub: &TestHub) -> Arc<Line> {
        Arc::new(Line {
            http: Http::new(hub.url()),
            ms: AtomicU64::new(0),
            asked: Mutex::default(),
            cut: Mutex::default(),
        })
    }

    fn cut(&self, at: &'static str, arrives: bool, lasts: usize) {
        *self.cut.lock().unwrap() = Some(Cut { at, arrives, lasts, began: false });
    }

    /// Whether this request, or only its answer, is lost.
    fn lost(&self, asked: &str) -> (bool, bool) {
        let mut cut = self.cut.lock().unwrap();
        let Some(now) = cut.as_mut().filter(|cut| cut.lasts > 0 && (cut.began || cut.at == asked)) else {
            return (false, false);
        };
        let first = !std::mem::replace(&mut now.began, true);
        now.lasts -= 1;
        (!(first && now.arrives), first && now.arrives)
    }

    /// What was asked since the last call, ids left out.
    fn asked(&self) -> Vec<String> {
        std::mem::take(&mut self.asked.lock().unwrap())
    }
}

impl HttpTransport for Line {
    fn opened(&self, _: String, _: String, _: u16) {}

    fn request(&self, method: String, path: String, headers: Vec<Header>, body: Vec<u8>) -> HttpResult {
        let route = path.split('?').next().unwrap();
        let named = |part: &&str| part.len() < 20 && !part.bytes().any(|b| b.is_ascii_digit() && part.len() > 3);
        let route: Vec<&str> = route.split('/').map(|part| if named(&part) { part } else { "…" }).collect();
        let asked = format!("{method} {}", route.join("/"));
        let (never_there, unanswered) = self.lost(&asked);
        self.asked.lock().unwrap().push(asked);
        let lost = || HttpResult { status: 0, body: Vec::new(), error: Some("gone".into()), headers: Vec::new() };
        if never_there {
            return lost();
        }
        std::thread::sleep(Duration::from_millis(self.ms.load(SeqCst)));
        let headers: Vec<(String, String)> = headers.into_iter().map(|h| (h.name, h.value)).collect();
        match yo_core::Transport::request_headers(self.http.as_ref(), &method, &path, &headers, &body) {
            Ok(_) if unanswered => lost(),
            Ok((r, said)) => {
                let headers = said.into_iter().map(|(name, value)| Header { name, value }).collect();
                HttpResult { status: r.status, body: r.body, error: None, headers }
            }
            Err(e) => HttpResult { status: 0, body: Vec::new(), error: Some(e), headers: Vec::new() },
        }
    }
}

struct Account {
    hub: TestHub,
    name: String,
    phone: Arc<YoClient>,
    line: Arc<Line>,
    others: Vec<Arc<YoClient>>,
    disks: Vec<Arc<Disk>>,
    key: Option<String>,
}

fn sign_up(line: Arc<Line>, disk: &Arc<Disk>, name: &str, account: Option<Vec<u8>>) -> Arc<YoClient> {
    let turn = Some(Process::new(disk) as Arc<dyn yo::StateLock>);
    let (key, push) = (vec![7; 32], String::new());
    let shown = Some(name.to_uppercase());
    YoClient::register_username_db(line, disk.db(), key, turn, name.into(), account, None, None, shown, 0, push, None)
        .unwrap()
}

impl Account {
    fn new(vault: bool, devices: usize) -> Account {
        yo::set_vault_scope("127.0.0.1".into(), "yo".into()).unwrap();
        let mut c = oy_hub::config::Config::for_tests();
        c.yo_mut().add_devices = true;
        c.yo_mut().vault = vault;
        c.yo_mut().vault_enforce = vault;
        let hub = TestHub::start_with(c, "127.0.0.1:0");
        let (name, line, disk) = (username(name_number()), Line::new(&hub), Disk::new());
        let phone = sign_up(line.clone(), &disk, &name, None);
        let key = vault.then(|| {
            phone.set_vault_mode(yo::vault_mode(line.clone()).unwrap()).unwrap();
            phone.migrate_to_vault(None).unwrap();
            phone.new_vault_recovery_key().unwrap()
        });
        let mut account = Account { hub, name, phone, line, others: Vec::new(), disks: vec![disk], key };
        for _ in 1..devices {
            account.link();
        }
        account
    }

    /// One more device of the account.
    fn link(&mut self) {
        let (line, disk) = (Line::new(&self.hub), Disk::new());
        let other = match &self.key {
            Some(key) => {
                let door = yo::YoDoorSecret::RecoveryKey { key: key.clone() };
                YoClient::register_through_door_db(line, disk.db(), vec![7; 32], None, door, 0, String::new()).unwrap()
            }
            None => sign_up(line, &disk, &self.name, Some(self.phone.account_secret())),
        };
        self.others.push(other);
        self.disks.push(disk);
        self.settle();
    }

    fn settle(&self) {
        for _ in 0..3 {
            self.phone.sync(0).unwrap();
            self.phone.maintenance().unwrap();
        }
        if self.key.is_some() {
            self.phone.vault_sync().unwrap();
        }
    }

    /// `count` friends, and `groups` groups with two of them.
    fn knows(&mut self, count: usize, groups: usize) -> Vec<Arc<YoClient>> {
        let friends: Vec<_> = (0..count)
            .map(|_| {
                let disk = Disk::new();
                let friend = sign_up(Line::new(&self.hub), &disk, &username(name_number()), None);
                self.disks.push(disk);
                self.phone.send_yo(friend.user_id()).unwrap();
                friend.sync(0).unwrap();
                friend.accept(self.phone.user_id()).unwrap();
                friend
            })
            .collect();
        for _ in 0..groups {
            let members = friends.iter().take(2).map(|f| f.user_id()).collect();
            self.phone.create_group("CREW".into(), members).unwrap();
        }
        self.settle();
        friends
    }

    fn numbers(&self) -> Vec<u8> {
        self.phone.own_devices().unwrap().iter().map(|d| d.number).collect()
    }
}

/// What one removal asks of the hub in a row: with the vault and without. More devices, friends and groups add nothing,
/// and the device is out with the third request at the latest; what follows is the storage under the new key.
#[test]
fn a_removal_asks_the_hub_as_often_whatever_the_account_has() {
    for (vault, most, out) in [(false, 2, "DELETE /v1/devices/2"), (true, 8, "PUT /v1/vault")] {
        for (devices, friends, groups) in [(3, 0, 0), (12, 0, 0), (3, 10, 0), (3, 25, 0), (3, 10, 8)] {
            let mut account = Account::new(vault, devices);
            let _friends = account.knows(friends, groups);
            let number = account.others[0].device_number();
            account.line.asked();
            account.phone.remove_device(number).unwrap();
            let asked = account.line.asked();
            assert!(asked.len() <= most, "{devices} devices, {friends} friends, {groups} groups: {asked:?}");
            assert!(asked.iter().position(|a| a == out).unwrap() < 3, "{asked:?}");
            assert!(!account.numbers().contains(&number));
        }
    }
}

/// The connection goes with the removal's request or with its answer, and is back later or at once: what is told is what
/// the hub's list says, never the lost answer. The next try goes on from there, and no other device goes.
#[test]
fn a_removal_is_told_by_the_hubs_list_never_by_a_lost_answer() {
    for vault in [false, true] {
        let account = Account::new(vault, 6);
        let mut listed = account.phone.own_devices().unwrap();
        listed.retain(|d| d.number != account.phone.device_number());
        let mut left = account.numbers();
        let first = if vault { "GET /v1/vault" } else { "POST /v1/lookup" };
        let out: Vec<&str> = if vault { vec!["PUT /v1/vault"; 4] } else { OUT.to_vec() };
        for (i, (arrives, lasts)) in [(true, 1), (true, 20), (false, 1), (false, 20)].into_iter().enumerate() {
            let (device, what) = (&listed[i], (vault, arrives, lasts));
            let take = || account.phone.take_out_device(device.number, device.created_at_ms).unwrap();
            // Its number as the route has it.
            account.line.cut(if i == 2 { first } else { out[i] }, arrives, lasts);
            let told = take();
            *account.line.cut.lock().unwrap() = None;
            let gone = !account.numbers().contains(&device.number);
            assert_eq!(gone, arrives, "{what:?}");
            match (lasts, arrives) {
                (1, true) => assert_eq!(told, YoTakenOut::Gone, "{what:?}"),
                (1, false) => assert!(matches!(told, YoTakenOut::Listed { .. }), "{told:?} {what:?}"),
                _ => assert_eq!(told, YoTakenOut::Unknown, "{what:?}"),
            }
            account.line.asked();
            assert_eq!(take(), YoTakenOut::Gone, "tried again: {what:?}");
            if arrives {
                assert_eq!(account.line.asked(), ["GET /v1/devices"], "gone already: nothing written again");
            }
            left.retain(|n| *n != device.number);
            assert_eq!(account.numbers(), left, "no other one: {what:?}");
        }
        account.phone.sync(0).unwrap();
    }
}

const OUT: [&str; 4] = ["DELETE /v1/devices/2", "DELETE /v1/devices/3", "DELETE /v1/devices/4", "DELETE /v1/devices/5"];

/// A number given again to another device: a removal still under way does not take that one out.
#[test]
fn a_removal_under_way_never_takes_the_next_device_with_the_number() {
    let mut account = Account::new(false, 2);
    let old = account.phone.own_devices().unwrap().into_iter().find(|d| d.number == 2).unwrap();
    account.phone.remove_device(2).unwrap();
    account.hub.hub.numbers_rested();
    account.link();
    assert_eq!(account.others[1].device_number(), 2, "the test's point");
    // Registered at another hour: the hub tells it to the hour, and lets a number rest for longer than one.
    let before = old.created_at_ms - 25 * 3600 * 1000;
    assert_eq!(account.phone.take_out_device(2, before).unwrap(), YoTakenOut::Gone);
    account.others[1].sync(0).expect("the new one stays");
    assert_eq!(account.numbers().len(), 2);
}

/// With the vault in force the hub takes a removal only from a device in it (`409 vault`). One from before that no other
/// device has let in yet says what to do, not only that it failed: Yo opened on the other device, and the next try goes.
/// With that one gone, a new device signed in by the recovery key takes it out.
#[test]
fn a_device_not_in_the_vault_yet_is_told_to_open_the_other_one() {
    yo::set_vault_scope("127.0.0.1".into(), "yo".into()).unwrap();
    for other_gone in [false, true] {
        let mut c = oy_hub::config::Config::for_tests();
        c.yo_mut().add_devices = true;
        c.yo_mut().vault = true;
        c.yo_mut().vault_enforce = true;
        let hub = TestHub::start_with(c, "127.0.0.1:0");
        let (name, line) = (username(name_number()), Line::new(&hub));
        let disks = [Disk::new(), Disk::new(), Disk::new(), Disk::new()];
        let phone = sign_up(line.clone(), &disks[0], &name, None);
        let old = sign_up(line.clone(), &disks[1], &name, Some(phone.account_secret()));
        let late = sign_up(line.clone(), &disks[2], &name, Some(phone.account_secret()));
        phone.set_vault_mode(yo::vault_mode(line.clone()).unwrap()).unwrap();
        phone.migrate_to_vault(None).unwrap();
        let key = phone.new_vault_recovery_key().unwrap();
        assert!(phone.has_vault() && !late.has_vault(), "the test's point");

        let device = |number| late.own_devices().unwrap().into_iter().find(|d| d.number == number).unwrap();
        let (old, other) = (device(old.device_number()), device(phone.device_number()));
        for _ in 0..2 {
            let taken = late.take_out_device(old.number, old.created_at_ms).unwrap();
            let YoTakenOut::Listed { problem } = taken else { panic!("not in the vault: {taken:?}") };
            let told = yo::product_problem_text(problem, yo_ui::Language::English);
            assert_eq!(told, "Open Yo on Your Other Device");
        }
        if other_gone {
            let (door, push) = (yo::YoDoorSecret::RecoveryKey { key }, String::new());
            let new =
                YoClient::register_through_door_db(line, disks[3].db(), vec![7; 32], None, door, 0, push).unwrap();
            for device in [&old, &other] {
                assert_eq!(new.take_out_device(device.number, device.created_at_ms).unwrap(), YoTakenOut::Gone);
            }
            continue;
        }
        phone.vault_sync().unwrap();
        assert_eq!(late.take_out_device(old.number, old.created_at_ms).unwrap(), YoTakenOut::Gone, "let in: it goes");
        assert!(late.has_vault());
        assert_eq!(late.own_devices().unwrap().len(), 2);
    }
}
