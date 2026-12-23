//! Sealed sender (spec 4.1): what the hub sees of a chat is envelopes to inboxes, nothing that ties them together.

use yo_core::{Client, Event, Push};
use yo_tests::{random_u64, Http, TestHub};

fn texts(c: &mut Client) -> Vec<String> {
    (0..3)
        .flat_map(|_| c.sync(0).unwrap())
        .filter_map(|e| match e {
            Event::Message { content, .. } => yo_tests::tag_of(&content),
            _ => None,
        })
        .collect()
}

/// The envelopes a client posted to a user's inbox.
fn delivered(http: &Http, to: &str) -> Vec<Vec<u8>> {
    let path = oyip::net::api::deliver_path(&yo_tests::user_id(to));
    let sent = http.sent.lock().unwrap();
    sent.iter().filter(|(m, p, _)| m == "POST" && *p == path).map(|(_, _, b)| b.clone()).collect()
}

/// A first message each way (a request is signed, unsealed: spec 3.3), then both take in each other's profile key
/// and sender certificate (the work after a sync): from here on every delivery is sealed. How many envelopes each
/// inbox got by then, to look only at what came after.
fn contacts(a: &mut Client, ha: &Http, b: &mut Client, hb: &Http) -> (usize, usize) {
    a.send(b.user_id(), yo_tests::tagged("hi".into())).unwrap();
    assert_eq!(texts(b), ["hi"]);
    b.send(a.user_id(), yo_tests::tagged("hi".into())).unwrap();
    assert_eq!(texts(a), ["hi"]);
    for _ in 0..2 {
        a.after_sync().unwrap();
        assert!(texts(b).is_empty());
        b.after_sync().unwrap();
        assert!(texts(a).is_empty());
    }
    (delivered(ha, b.user_id()).len(), delivered(hb, a.user_id()).len())
}

/// Between contacts, both ways: no envelope carries anything of the sender (its user id, account key,
/// device key), and each opens only for the account it went to.
#[test]
fn the_hub_cannot_tell_which_envelopes_belong_to_one_chat() {
    let hub = TestHub::start();
    let n = random_u64() % 100_000;
    let (ha, hb) = (Http::new(hub.url()), Http::new(hub.url()));
    let mut a = Client::register_username(ha.clone(), &format!("Ann{n}"), None, None, Push::none()).unwrap();
    let mut b = Client::register_username(hb.clone(), &format!("Ben{n}"), None, None, Push::none()).unwrap();
    let (skip_b, skip_a) = contacts(&mut a, &ha, &mut b, &hb);
    for i in 0..3 {
        a.send(b.user_id(), yo_tests::tagged(format!("a{i}"))).unwrap();
        assert_eq!(texts(&mut b), [format!("a{i}")]);
        b.send(a.user_id(), yo_tests::tagged(format!("b{i}"))).unwrap();
        assert_eq!(texts(&mut a), [format!("b{i}")]);
    }
    let (to_b, to_a) = (delivered(&ha, b.user_id()).split_off(skip_b), delivered(&hb, a.user_id()).split_off(skip_a));
    assert!(to_b.len() >= 3 && to_a.len() >= 3, "{} {}", to_b.len(), to_a.len());
    let account = |c: &Client| yo_tests::account_key(&c.account_secret()).to_vec();
    for (envelopes, sender) in [(&to_b, &a), (&to_a, &b)] {
        let marks = [yo_tests::user_id(sender.user_id()).to_vec(), account(sender)];
        for envelope in envelopes.iter() {
            for mark in &marks {
                assert!(!envelope.windows(mark.len()).any(|w| w == mark.as_slice()), "the sender is in an envelope");
            }
        }
    }
    for envelope in &to_b {
        assert_eq!(envelope[0], oyip::seal::envelope::SEALED);
        assert!(yo_core::sealed::testing::open(&b.account_secret(), envelope).is_ok());
        assert!(yo_core::sealed::testing::open(&a.account_secret(), envelope).is_err());
    }
    for envelope in &to_a {
        assert!(yo_core::sealed::testing::open(&a.account_secret(), envelope).is_ok());
    }
    // The session's first message (its PQXDH, a Kyber ciphertext: 4 KiB) went with the request; once answered, every
    // text is the same 1 KiB bucket.
    assert!(to_b.iter().chain(&to_a).all(|e| e.len() == 1024), "{:?}", to_b.iter().map(Vec::len).collect::<Vec<_>>());
}

/// An envelope not sealed to the account (bare, or sealed to someone else) is dropped, and the chat goes on.
#[test]
fn an_envelope_not_sealed_to_the_account_is_dropped() {
    let hub = TestHub::start();
    let n = random_u64() % 100_000;
    let (ha, hb) = (Http::new(hub.url()), Http::new(hub.url()));
    let mut a = Client::register_username(ha.clone(), &format!("Amy{n}"), None, None, Push::none()).unwrap();
    let mut b = Client::register_username(hb.clone(), &format!("Bob{n}"), None, None, Push::none()).unwrap();
    contacts(&mut a, &ha, &mut b, &hb);
    b.send(a.user_id(), yo_tests::tagged("1".into())).unwrap();
    assert_eq!(texts(&mut a), ["1"]);
    b.send(a.user_id(), yo_tests::tagged("2".into())).unwrap();
    let last = delivered(&hb, a.user_id()).pop().unwrap();
    let (payload, certificate) = yo_core::sealed::testing::open(&a.account_secret(), &last).unwrap();
    let stranger = yo_tests::account_key(&[9; 32]);
    let dropped = a.dropped();
    let key = a.access_key_for_tests();
    // Bare: the hub refuses it. Sealed to someone else: taken, and dropped by A.
    let bare = oyip::seal::envelope::pad(&payload, &oyip::seal::envelope::BUCKETS).unwrap();
    assert_eq!(yo_tests::deliver_raw_with(&hub.url(), a.user_id(), a.access_key_for_tests().as_deref(), bare), 400);
    assert_eq!(
        yo_tests::deliver_raw_with(
            &hub.url(),
            a.user_id(),
            key.as_deref(),
            yo_core::sealed::testing::seal(&b.account_secret(), &certificate, &stranger, &payload).unwrap()
        ),
        202
    );
    assert_eq!(texts(&mut a), ["2"], "the real one still comes");
    assert_eq!(a.dropped(), dropped + 1, "{:?}", a.drop_reasons());
    b.send(a.user_id(), yo_tests::tagged("3".into())).unwrap();
    assert_eq!(texts(&mut a), ["3"]);
}

const HOUR: u64 = 3600 * 1000;
const DAY: u64 = 24 * HOUR;

fn wall() -> u64 {
    std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_millis() as u64
}

/// A clock `ms` off the real time (tests: days gone by, or a phone set wrong).
fn clock(ms: i64) -> yo_core::Clock {
    std::sync::Arc::new(move || wall().saturating_add_signed(ms))
}

/// How often `of` asked for a sender certificate.
fn certificates(of: &Http) -> usize {
    of.sent.lock().unwrap().iter().filter(|(_, p, _)| p == oyip::net::api::CERTIFICATE).count()
}

/// Whether each envelope is sealed.
fn sealed(envelopes: &[Vec<u8>]) -> Vec<bool> {
    envelopes.iter().map(|e| e[0] == oyip::seal::envelope::SEALED).collect()
}

fn pair(hub: &TestHub, tag: &str) -> (Client, Client, std::sync::Arc<Http>, std::sync::Arc<Http>) {
    let n = random_u64() % 100_000;
    let (ha, hb) = (Http::new(hub.url()), Http::new(hub.url()));
    let mut a = Client::register_username(ha.clone(), &format!("A{tag}{n}"), None, None, Push::none()).unwrap();
    let mut b = Client::register_username(hb.clone(), &format!("B{tag}{n}"), None, None, Push::none()).unwrap();
    a.send(b.user_id(), yo_tests::tagged("hi".into())).unwrap();
    assert_eq!(texts(&mut b), ["hi"]);
    b.send(a.user_id(), yo_tests::tagged("hello".into())).unwrap();
    assert_eq!(texts(&mut a), ["hello"]);
    (a, b, ha, hb)
}

fn account_key(c: &Client) -> [u8; 32] {
    yo_tests::account_key(&c.account_secret())
}

/// A's next text to B goes with `certificate` in place of its own: dropped by B (not shown), the chat goes on once A
/// has its own again.
fn refused_with(a: &mut Client, b: &mut Client, certificate: Vec<u8>) {
    let dropped = b.dropped();
    a.set_sender_certificate_for_tests(Some(certificate));
    a.send(b.user_id(), yo_tests::tagged("forged".into())).unwrap();
    assert!(texts(b).is_empty());
    assert_eq!(b.dropped(), dropped + 1, "{:?}", b.drop_reasons());
    a.set_sender_certificate_for_tests(None);
    a.maintenance().unwrap();
    a.send(b.user_id(), yo_tests::tagged("real".into())).unwrap();
    let got = texts(b);
    assert!(got.contains(&"real".to_owned()), "{got:?}");
}

/// A certificate that expired before the hub took the envelope: refused.
#[test]
fn an_expired_certificate_is_refused() {
    let hub = TestHub::start();
    let (mut a, mut b, _, _) = pair(&hub, "Exp");
    let old = yo_tests::sender_certificate(&yo_tests::user_id(a.user_id()), 1, &account_key(&a), wall() - 2 * DAY);
    refused_with(&mut a, &mut b, old);
}

/// A certificate from a server certificate of another trust root: refused; and the hub's answer from another root is
/// not taken as this device's own (it sends identified meanwhile).
#[test]
fn a_certificate_of_another_trust_root_is_refused() {
    let hub = TestHub::start();
    let (mut a, mut b, _, _) = pair(&hub, "Root");
    let (other, other_public) = oy_hub::certificate::new_root();
    let signer =
        oy_hub::certificate::Signer::from_bytes(&oy_hub::certificate::server_file(&other, 1).unwrap()).unwrap();
    let foreign = signer.issue(&yo_tests::user_id(a.user_id()), 1, &account_key(&a), wall()).unwrap();
    refused_with(&mut a, &mut b, foreign);
    // A device pinning another root takes no certificate of this hub's: none in date, its Yos go identified.
    a.set_trust_roots(vec![other_public]);
    a.set_sender_certificate_for_tests(None);
    a.maintenance().unwrap();
    assert!(a.sender_certificate_for_tests().is_none());
}

/// A hub whose server certificate comes from the service seed (`oy service-keys`): taken by every device that pins the
/// seed's trust root, beside others and in any place, whatever the certificate's key id; one of a root not pinned is
/// not. Yos sealed under the certificate of before still open.
#[test]
fn a_server_certificate_of_any_pinned_root_counts_whatever_its_key_id() {
    use oy_hub::certificate::Signer;
    use oy_hub::service_keys::{Choice, Seed};
    let hub = TestHub::start();
    let (mut a, mut b, ha, _) = pair(&hub, "Seed");
    let (seed, spare, stranger) = (Seed::new().unwrap(), Seed::new().unwrap(), Seed::new().unwrap());
    let root = |seed: &Seed| seed.public(&Choice::default()).trust_root;
    let roots = vec![yo_tests::trust_root(), oy_hub::certificate::new_root().1, root(&seed), root(&spare)];
    a.set_trust_roots(roots.clone());
    b.set_trust_roots(roots);
    let issued = |seed: &Seed, server_key_id: u32| {
        let choice = Choice { server_key_id, ..Choice::default() };
        let signer = Signer::from_bytes(&seed.server_certificate(&choice).unwrap()).unwrap();
        assert_eq!(signer.key_id(), server_key_id);
        signer.issue(&yo_tests::user_id(a.user_id()), 1, &account_key(&a), wall()).unwrap()
    };
    // 2 and 3 are Signal's own server certificates' ids: a certificate that brings its own is not taken for theirs.
    let mut certificates = vec![a.sender_certificate_for_tests().unwrap()];
    for seed in [&seed, &spare] {
        certificates.extend([0, 1, 2, 3, 7, 1000, u32::MAX].map(|id| issued(seed, id)));
    }
    let foreign = issued(&stranger, 1);
    let dropped = b.dropped();
    for (i, certificate) in certificates.into_iter().enumerate() {
        a.set_sender_certificate_for_tests(Some(certificate));
        a.send(b.user_id(), yo_tests::tagged(format!("{i}"))).unwrap();
        assert_eq!(delivered(&ha, b.user_id()).last().unwrap()[0], oyip::seal::envelope::SEALED);
        assert_eq!(texts(&mut b), [i.to_string()]);
    }
    assert_eq!(b.dropped(), dropped, "{:?}", b.drop_reasons());
    refused_with(&mut a, &mut b, foreign);
}

/// A certificate naming A's user and device with another identity than the one that sealed: refused.
#[test]
fn a_certificate_for_another_identity_is_refused() {
    let hub = TestHub::start();
    let (mut a, mut b, _, _) = pair(&hub, "Idn");
    let other = yo_tests::account_key(&[5; 32]);
    let wrong = yo_tests::sender_certificate(&yo_tests::user_id(a.user_id()), 1, &other, wall());
    refused_with(&mut a, &mut b, wrong);
    // And one naming another user (B's) with A's own identity: refused too.
    let wrong = yo_tests::sender_certificate(&yo_tests::user_id(b.user_id()), 1, &account_key(&a), wall());
    refused_with(&mut a, &mut b, wrong);
}

/// A certificate is fetched again long before it expires (3 h old, whenever the hub is asked anyway), not after: every
/// Yo stays sealed, also while the hub gives none for most of a day.
#[test]
fn the_certificate_is_refreshed_before_it_expires() {
    let hub = TestHub::start();
    let (mut a, mut b, ha, _) = pair(&hub, "Ref");
    let first = a.sender_certificate_for_tests().unwrap();
    a.set_clock(clock((2 * HOUR) as i64));
    a.maintenance().unwrap();
    assert!(a.sender_certificate_for_tests().unwrap() == first, "2 h: still the first");
    a.set_clock(clock((20 * HOUR) as i64));
    ha.fault(oyip::net::api::CERTIFICATE, yo_tests::Fault::Answer(503));
    a.maintenance().unwrap();
    assert!(a.sender_certificate_for_tests().unwrap() == first, "20 h, none to be had: the first is still good");
    let before = delivered(&ha, b.user_id()).len();
    a.send(b.user_id(), yo_tests::tagged("sealed".into())).unwrap();
    assert_eq!(texts(&mut b), ["sealed"]);
    a.set_clock(clock((20 * HOUR + 61_000) as i64));
    a.maintenance().unwrap();
    assert!(a.sender_certificate_for_tests().unwrap() != first, "a new one");
    a.send(b.user_id(), yo_tests::tagged("after".into())).unwrap();
    assert_eq!(texts(&mut b), ["after"]);
    let sent = sealed(&delivered(&ha, b.user_id())[before..]);
    assert!(sent.len() >= 2 && sent.iter().all(|sealed| *sealed), "{sent:?}");
}

/// Offline for 31 days (its certificate long expired): what goes first (a receipt, a Yo) fetches a certificate and goes
/// at once, sealed. What a contact sealed 20 days ago with a certificate good then still opens (checked at the time the
/// hub took it).
#[test]
fn back_after_a_month_offline() {
    let hub = TestHub::start();
    let shift = |c: &mut Client, ms: i64| c.set_clock(clock(ms));
    hub.hub.shift_clock(-31 * DAY as i64);
    let (mut a, mut b, ha, hb) = pair(&hub, "Away");
    for (c, ms) in [(&mut a, -31 * DAY as i64), (&mut b, -31 * DAY as i64)] {
        shift(c, ms);
        c.maintenance().unwrap();
    }
    // Eleven days on, A writes; its certificate is from then: a new one first, both sealed.
    hub.hub.shift_clock(-20 * DAY as i64);
    shift(&mut a, -20 * DAY as i64);
    let (before, asked) = (delivered(&ha, b.user_id()).len(), certificates(&ha));
    a.send(b.user_id(), yo_tests::tagged("one".into())).unwrap();
    a.send(b.user_id(), yo_tests::tagged("two".into())).unwrap();
    assert_eq!((a.waiting(), certificates(&ha)), (0, asked + 1), "one certificate for both");
    let to_b = sealed(&delivered(&ha, b.user_id())[before..]);
    assert!(to_b.len() >= 2 && to_b.iter().all(|sealed| *sealed), "{to_b:?}");
    // Today: B, offline since, receives both (sealed with a certificate that expired 19 days ago).
    hub.hub.shift_clock(0);
    shift(&mut b, 0);
    let before = delivered(&hb, a.user_id()).len();
    assert_eq!(texts(&mut b), ["one", "two"]);
    b.send(a.user_id(), yo_tests::tagged("back".into())).unwrap();
    b.send(a.user_id(), yo_tests::tagged("again".into())).unwrap();
    shift(&mut a, 0);
    assert_eq!(texts(&mut a), ["back", "again"]);
    let to_a = sealed(&delivered(&hb, a.user_id())[before..]);
    assert!(to_a.len() >= 2 && to_a.iter().all(|sealed| *sealed), "{to_a:?}");
    assert_eq!(a.dropped() + b.dropped(), 0, "{:?} {:?}", a.drop_reasons(), b.drop_reasons());
}

/// Phones whose clocks are 3 h off (one ahead, one behind): certificates count from when they came by the phone's
/// own clock, and are checked at the hub's time: everything goes sealed and opens.
#[test]
fn clocks_hours_off_still_seal() {
    let hub = TestHub::start();
    let (mut a, mut b, ha, hb) = pair(&hub, "Clk");
    a.set_clock(clock(3 * HOUR as i64));
    b.set_clock(clock(-3 * HOUR as i64));
    a.maintenance().unwrap();
    b.maintenance().unwrap();
    let (sent_a, sent_b) = (delivered(&ha, b.user_id()).len(), delivered(&hb, a.user_id()).len());
    a.send(b.user_id(), yo_tests::tagged("ahead".into())).unwrap();
    assert_eq!(texts(&mut b), ["ahead"]);
    b.send(a.user_id(), yo_tests::tagged("behind".into())).unwrap();
    assert_eq!(texts(&mut a), ["behind"]);
    assert!(delivered(&ha, b.user_id())[sent_a..].iter().all(|e| e[0] == oyip::seal::envelope::SEALED));
    assert!(delivered(&hb, a.user_id())[sent_b..].iter().all(|e| e[0] == oyip::seal::envelope::SEALED));
}

/// The hub answers the certificate request with an error: the Yo is taken and waits, it never goes identified (that
/// names its sender); once the hub gives one again it goes by itself, sealed, once.
#[test]
fn without_a_certificate_a_yo_waits_and_goes_sealed_once() {
    let hub = TestHub::start();
    let (mut a, mut b, ha, _) = pair(&hub, "Idf");
    a.set_sender_certificate_for_tests(None);
    ha.fault(oyip::net::api::CERTIFICATE, yo_tests::Fault::Answer(500));
    let before = delivered(&ha, b.user_id()).len();
    a.send(b.user_id(), yo_tests::tagged("waits".into())).expect("taken");
    assert!(a.sender_certificate_for_tests().is_none(), "the hub refused it");
    assert_eq!(a.waiting_unheld(), 1, "the app says that it waits");
    assert!(texts(&mut b).is_empty());
    assert_eq!(delivered(&ha, b.user_id()).len(), before, "nothing went");
    // A minute on, the hub gives one: the Yo goes, and the next after it, each once.
    a.set_clock(clock(61_000));
    a.maintenance().unwrap();
    a.send(b.user_id(), yo_tests::tagged("next".into())).unwrap();
    assert_eq!((a.waiting(), a.dropped()), (0, 0), "{:?}", a.drop_reasons());
    assert_eq!(texts(&mut b), ["waits", "next"]);
    let sent = sealed(&delivered(&ha, b.user_id())[before..]);
    assert!(sent.len() >= 2 && sent.iter().all(|sealed| *sealed), "{sent:?}");
}

/// A clock set back after the certificate came does not stretch its day: noticed, a new certificate is fetched first, and
/// all goes sealed.
#[test]
fn a_clock_set_back_is_noticed() {
    let hub = TestHub::start();
    let (mut a, mut b, ha, _) = pair(&hub, "Back");
    a.set_clock(clock((12 * HOUR) as i64));
    a.maintenance().unwrap();
    a.send(b.user_id(), yo_tests::tagged("noon".into())).unwrap();
    a.set_clock(clock((6 * HOUR) as i64));
    let (before, asked) = (delivered(&ha, b.user_id()).len(), certificates(&ha));
    a.send(b.user_id(), yo_tests::tagged("morning".into())).unwrap();
    a.send(b.user_id(), yo_tests::tagged("later".into())).unwrap();
    assert_eq!(certificates(&ha), asked + 1, "a new one, once");
    assert_eq!(texts(&mut b), ["noon", "morning", "later"]);
    assert_eq!(sealed(&delivered(&ha, b.user_id())[before..]), [true, true]);
}
