//! Restores to the extreme: accounts wiped and brought back again and again, by every way the app has (spec 2.4), the
//! friends writing all along. After every cycle: the same user id, messages both ways exactly once, the block holding,
//! the storage (4.3) intact and converged, nothing left behind at the hub.

use yo_core::backup::Door;
use yo_core::{Client, Content, Error, Event, Push};
use yo_tests::backup::{self, Account};
use yo_tests::{hub_key, random_u64, Http, Rng, TestHub};

fn register(hub: &TestHub, name: &str, secret: Option<[u8; 32]>) -> Result<Client, Error> {
    Client::register_username(Http::new(hub.url()), name, secret, None, Push::none())
}

fn texts_from(events: &[Event], from: &str) -> Vec<String> {
    events
        .iter()
        .filter_map(|e| match e {
            Event::Message { user, content, .. } if user == from => yo_tests::tag_of(content),
            _ => None,
        })
        .collect()
}

/// Receives until nothing more comes; the texts from `from`.
fn drain(client: &mut Client, from: &str) -> Vec<String> {
    let mut got = Vec::new();
    for _ in 0..3 {
        got.extend(texts_from(&client.sync(0).unwrap(), from));
    }
    got
}

fn random<const N: usize>(rng: &mut Rng) -> [u8; N] {
    std::array::from_fn(|_| rng.next_u64() as u8)
}

/// One account and what its owner keeps outside the phone: the words, the passkey's PRF output, the iCloud Keychain
/// item (name and secret).
struct Person {
    name: String,
    client: Client,
    user: String,
    secret: [u8; 32],
    k: [u8; 32],
    code: String,
    prf: [u8; 32],
}

impl Person {
    fn account(&self) -> Account {
        Account {
            username: self.name.clone(),
            user_id: yo_core::state::unhex(&self.user).unwrap(),
            account_key: self.secret,
            by_passkey: true,
        }
    }

    fn put_backup(&mut self) {
        let record = backup::make(&self.account(), &self.code, &self.k, Some(&self.prf));
        self.client.put_backup(&record).unwrap();
    }
}

#[test]
fn accounts_restored_forty_times_by_every_way_lose_nothing() {
    let hub = TestHub::start();
    let mut rng = Rng(random_u64() | 1);
    let seed = rng.0;
    let run = random_u64() % 100_000;
    let mut friend = register(&hub, &format!("Friend{run}"), None).unwrap();
    let mut pest = register(&hub, &format!("Pest{run}"), None).unwrap();
    let (friend_id, pest_id) = (friend.user_id().to_owned(), pest.user_id().to_owned());
    let mut people: Vec<Person> = (0..6)
        .map(|i| {
            let name = format!("Cycle{run}x{i}");
            let mut client = register(&hub, &name, None).unwrap();
            let (user, secret) = (client.user_id().to_owned(), client.account_secret());
            friend.send(&user, yo_tests::tagged("hello".into())).unwrap();
            pest.send(&user, yo_tests::tagged("spam".into())).unwrap();
            assert_eq!(drain(&mut client, &friend_id), ["hello"]);
            client.set_friend(&friend_id, Some("My Friend".into()), Some(2)).unwrap();
            client.set_blocked(&pest_id, true).unwrap();
            client.set_app_icon(Some("Negative".into())).unwrap();
            client.maintenance().unwrap();
            let mut person = Person {
                name,
                client,
                user,
                secret,
                k: random(&mut rng),
                code: backup::recovery_key(random(&mut rng)),
                prf: random(&mut rng),
            };
            person.put_backup();
            person
        })
        .collect();
    drain(&mut friend, "");
    let mut sent = 0u64;
    for cycle in 0..40 {
        for (i, p) in people.iter_mut().enumerate() {
            let way = (cycle + i) % 6;
            let ctx = format!("seed {seed}, cycle {cycle}, {} by way {way}", p.name);
            // Every cycle changes the storage a little, so each restore has something new to bring back.
            p.client.set_friend(&friend_id, Some(format!("Friend {cycle}")), Some((cycle % 7) as u8)).unwrap();
            p.client.set_app_icon(if cycle % 2 == 0 { Some("Original".into()) } else { None }).unwrap();
            p.client.maintenance().unwrap();
            // (d): the passkey replaced and the words renewed first, with a new K (B1); the old ones must open
            // nothing any more, also with their old wraps spliced into the new record.
            if way == 3 {
                let (old_code, old_prf) = (p.code.clone(), p.prf);
                let http = Http::new(hub.url());
                let old_id = yo_core::state::unhex(&p.user).unwrap();
                let before =
                    Client::fetch_backup(&*http, &old_id, &Door::Passkey(&old_prf), &[hub_key()]).unwrap().unwrap();
                p.code = backup::recovery_key(random(&mut rng));
                p.prf = random(&mut rng);
                p.k = random(&mut rng);
                p.put_backup();
                let record =
                    Client::open_backup(&*http, None, &Door::Code(&yo_tests::backup::pool(&old_code)), &[]).unwrap();
                assert!(record.is_none(), "{ctx}: the old words still find a record");
                let id = yo_core::state::unhex(&p.user).unwrap();
                let record = Client::fetch_backup(&*http, &id, &Door::Passkey(&old_prf), &[]).unwrap();
                assert!(record.is_none(), "{ctx}: the old passkey still fetches it");
                let current = Client::fetch_backup(&*http, &id, &Door::Code(&yo_tests::backup::pool(&p.code)), &[])
                    .unwrap()
                    .unwrap();
                assert!(
                    backup::open_sealed(&current, &Door::Passkey(&old_prf)).is_none(),
                    "{ctx}: the old passkey opens it"
                );
                let spliced = yo_core::Backup {
                    by_passkey: before.by_passkey.clone(),
                    by_code: before.by_code.clone(),
                    ..current.clone()
                };
                let old_pool = yo_tests::backup::pool(&old_code);
                assert!(backup::open_sealed(&spliced, &Door::Passkey(&old_prf)).is_none(), "{ctx}: old passkey wrap");
                assert!(backup::open_sealed(&spliced, &Door::Code(&old_pool)).is_none(), "{ctx}: old words' wrap");
            }
            // (e): the old phone is still running and sends meanwhile.
            sent += 1;
            let before = format!("before {cycle}");
            p.client.send(&friend_id, yo_tests::tagged(before.clone())).unwrap();
            // The phone is wiped: what the person has left opens the account again.
            let secret = match way {
                // (a) The passkey: the record by the user id (its user handle), K by the PRF output.
                0 => {
                    let id = yo_core::state::unhex(&p.user).unwrap();
                    let door = Door::Passkey(&p.prf);
                    let opened = Client::open_backup(&*Http::new(hub.url()), Some(&id), &door, &[hub_key()])
                        .unwrap()
                        .expect(&ctx);
                    let (account, code) = backup::parse_sealed(&opened.plain).expect(&ctx);
                    assert_eq!((account.username.as_str(), &code), (p.name.as_str(), &p.code), "{ctx}");
                    account.account_key
                }
                // (b), (d) The 12 words: the record by their locator, K by them.
                1 | 3 => {
                    let door = Door::Code(&yo_tests::backup::pool(&p.code));
                    let opened =
                        Client::open_backup(&*Http::new(hub.url()), None, &door, &[hub_key()]).unwrap().expect(&ctx);
                    backup::parse_sealed(&opened.plain).expect(&ctx).0.account_key
                }
                // (c), (e) The iCloud Keychain: the name and the secret on a fresh machine, nothing else.
                _ => p.secret,
            };
            assert_eq!(secret, p.secret, "{ctx}");
            let new = register(&hub, &p.name, Some(secret)).unwrap_or_else(|e| panic!("{ctx}: {e}"));
            assert_eq!(new.user_id(), p.user, "{ctx}: the same user");
            let mut old = std::mem::replace(&mut p.client, new);
            // The old phone learns it was replaced, and stops.
            // A sealed POST cannot discover sender revocation. The signed inbox does;
            // once observed, the old client refuses subsequent sends locally.
            assert_eq!(old.sync(0).map(|_| ()), Err(Error::Replaced), "{ctx}");
            assert_eq!(old.send(&friend_id, yo_tests::tagged("after".into())), Err(Error::Replaced), "{ctx}");
            // (g) The storage came back, merged: the friend as last named, the block, the icon.
            let friends = p.client.friends();
            let f = friends.iter().find(|f| f.user == friend_id).expect(&ctx);
            assert_eq!((f.name.clone(), f.color), (Some(format!("Friend {cycle}")), Some((cycle % 7) as u8)), "{ctx}");
            assert!(friends.iter().all(|f| f.user != pest_id), "{ctx}");
            assert!(p.client.contacts().iter().any(|c| c.user == pest_id && c.blocked), "{ctx}");
            let icon = if cycle % 2 == 0 { Some("Original".to_owned()) } else { None };
            assert_eq!(p.client.app_icon(), icon, "{ctx}");
            // Both ways, exactly once; the pest not at all.
            pest.send(&p.user, yo_tests::tagged(format!("spam {cycle}"))).unwrap();
            // What the friend receives on the way (a send receives first) counts too.
            let mut got =
                texts_from(&friend.send(&p.user, yo_tests::tagged(format!("to new {cycle}"))).unwrap(), &p.user);
            assert_eq!(drain(&mut p.client, &friend_id), [format!("to new {cycle}")], "{ctx}");
            assert!(drain(&mut p.client, &pest_id).is_empty(), "{ctx}: the pest got through");
            p.client.send(&friend_id, yo_tests::tagged(format!("from new {cycle}"))).unwrap();
            got.extend(texts_from(&friend.send(&p.user, Content::Yo).unwrap(), &p.user));
            got.extend(drain(&mut friend, &p.user));
            assert_eq!(got, [before, format!("from new {cycle}")], "{ctx}");
        }
        assert_eq!(hub.hub.audit().unwrap(), [], "cycle {cycle}: orphan rows");
    }
    // (f) Deleted: the backup goes with it; the name is anyone's, and the old secret takes nothing back.
    let p = &mut people[0];
    p.client.delete_account().unwrap();
    let record =
        Client::open_backup(&*Http::new(hub.url()), None, &Door::Code(&yo_tests::backup::pool(&p.code)), &[]).unwrap();
    assert!(record.is_none(), "the deleted account's backup is gone");
    let stranger = register(&hub, &p.name, None).unwrap();
    assert_ne!(stranger.user_id(), p.user);
    assert_eq!(register(&hub, &p.name, Some(p.secret)).map(|_| ()), Err(Error::Refused(409)));
    assert_eq!(friend.send(&p.user, Content::Yo).map(|_| ()), Err(Error::NoSuchAccount));
    assert_eq!(hub.hub.audit().unwrap(), []);
    assert!(sent >= 240);
}
