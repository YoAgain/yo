//! Events handed over before the hub hears of them (spec 3.2): `sync` returns once what arrived is saved; the hub's
//! ack and the work after it (receipts, prekeys, the outbox, the storage) come with `after_sync` or the
//! next `sync`. A crash in between loses nothing and shows nothing twice; a guest only reads and acknowledges.

use oyip::net::api::deliver_path;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use yo_core::SendYo;
use yo_core::{Client, Content, Error, Event, Store};
use yo_tests::{random_u64, register, user_id, username, Fault, Http, TestHub};

const KEY: [u8; 32] = [3; 32];

/// A disk that can be full.
#[derive(Default)]
struct Disk {
    saved: Mutex<Option<yo_core::Saved>>,
    full: AtomicBool,
}

impl Store<yo_core::Content> for Disk {
    fn save_state(&self, state: &yo_core::state::State, records: yo_core::signal::Entries) -> Result<(), String> {
        let blob = Some(yo_core::Saved::of(state, &records));
        if self.full.load(Ordering::Relaxed) {
            return Err("disk full".into());
        }
        *self.saved.lock().unwrap() = blob;
        Ok(())
    }
}

impl Disk {
    fn blob(&self) -> yo_core::Saved {
        self.saved.lock().unwrap().clone().expect("saved")
    }
}

fn texts(events: &[Event]) -> Vec<String> {
    events
        .iter()
        .filter_map(|e| match e {
            Event::Message { content, .. } => yo_tests::tag_of(content),
            _ => None,
        })
        .collect()
}

fn text(t: &str) -> Content {
    yo_tests::tagged(t.into())
}

/// The requests sent since the last look, as "METHOD /path" without the query.
fn requests(http: &Http) -> Vec<String> {
    let sent = std::mem::take(&mut *http.sent.lock().unwrap());
    sent.into_iter().map(|(method, path, _)| format!("{method} {}", path.split('?').next().unwrap_or(""))).collect()
}

fn acked(requests: &[String]) -> bool {
    requests.iter().any(|r| r == "POST /v1/inbox/ack")
}

/// A and B with a chat in use; B saved to a disk, acknowledging each batch itself as the app does.
fn chat(hub: &TestHub) -> (Client, Client, Arc<Http>, Arc<Disk>) {
    let n = random_u64() % 1_000_000_000;
    let (pa, pb) = (username(n), username(n + 1));
    let hb = Http::new(hub.url());
    let mut a = register(Http::new(hub.url()), &pa, None);
    let mut b = register(hb.clone(), &pb, None);
    a.send_yo(&pb).unwrap();
    b.sync(0).unwrap();
    b.send_yo(&pa).unwrap();
    a.sync(0).unwrap();
    b.after_sync().unwrap();
    let disk = Arc::new(Disk::default());
    b.persist_to(disk.clone(), KEY).unwrap();
    (a, b, hb, disk)
}

fn restore(hub: &TestHub, disk: &Arc<Disk>) -> (Client, Arc<Http>) {
    let http = Http::new(hub.url());
    let mut client = Client::restore(http.clone(), &disk.blob()).unwrap();
    client.persist_to(disk.clone(), KEY).unwrap();
    (client, http)
}

#[test]
fn a_crash_between_the_hand_over_and_the_ack_loses_nothing_and_shows_nothing_twice() {
    let hub = TestHub::start();
    let (mut a, mut b, hb, disk) = chat(&hub);
    for t in ["one", "two", "three"] {
        a.send(b.user_id(), text(t)).unwrap();
    }
    requests(&hb);
    // Handed over before the hub is told: no ack on the way.
    assert_eq!(texts(&b.sync(0).unwrap()), ["one", "two", "three"]);
    assert!(!acked(&requests(&hb)));
    // Killed before the app stored them: they come again, once, in order; the hub's copies are skipped as seen.
    drop(b);
    let (mut again, http) = restore(&hub, &disk);
    assert_eq!(texts(&again.sync(0).unwrap()), ["one", "two", "three"]);
    // The app stores them, and is killed before the hub heard of them: the hub repeats, nothing shows twice.
    again.acknowledge_only(|_| true);
    assert!(!acked(&requests(&http)));
    drop(again);
    let (mut again, http) = restore(&hub, &disk);
    assert!(texts(&again.sync(0).unwrap()).is_empty());
    again.after_sync().unwrap();
    assert!(acked(&requests(&http)));
    // Acknowledged now: the next start reads an empty inbox.
    drop(again);
    let (mut b, http) = restore(&hub, &disk);
    assert!(texts(&b.sync(0).unwrap()).is_empty());
    b.after_sync().unwrap();
    assert!(!acked(&requests(&http)), "nothing left to acknowledge");
    a.send(b.user_id(), text("four")).unwrap();
    assert_eq!(texts(&b.sync(0).unwrap()), ["four"]);
    assert_eq!(b.dropped(), 0, "{:?}", b.drop_reasons());
}

#[test]
fn the_next_sync_acknowledges_what_the_last_one_handed_over() {
    let hub = TestHub::start();
    let (mut a, mut b, hb, _) = chat(&hub);
    a.send(b.user_id(), text("one")).unwrap();
    let first = b.sync(0).unwrap();
    assert_eq!(texts(&first), ["one"]);
    requests(&hb);
    a.send(b.user_id(), text("two")).unwrap();
    // A batch the app has not acknowledged yet stays handed; the hub is told before the next wait.
    let second = b.sync(0).unwrap();
    assert_eq!(texts(&second), ["two"]);
    let sent = requests(&hb);
    let ack = sent.iter().position(|r| r == "POST /v1/inbox/ack").expect("acknowledged");
    assert!(sent[..ack].iter().all(|r| r != "GET /v1/inbox"), "before the inbox is read again: {sent:?}");
    // Both batches still handed: a crash brings both, in order.
    let blob = b.saved();
    let mut again = Client::restore(Http::new(hub.url()), &blob).unwrap();
    assert_eq!(texts(&again.sync(0).unwrap()), ["one", "two"]);
    b.acknowledge_only(|e| first.contains(e));
    let blob = b.saved();
    let mut again = Client::restore(Http::new(hub.url()), &blob).unwrap();
    assert_eq!(texts(&again.sync(0).unwrap()), ["two"]);
}

#[test]
fn what_was_not_saved_is_not_acknowledged() {
    let hub = TestHub::start();
    let (mut a, mut b, hb, disk) = chat(&hub);
    a.send(b.user_id(), text("not saved")).unwrap();
    requests(&hb);
    let wait = b.sync_begin(0).unwrap();
    disk.full.store(true, Ordering::Relaxed);
    let answer = wait.send();
    assert!(matches!(b.sync_end(&wait, answer), Err(Error::Save(_))));
    assert!(matches!(b.after_sync(), Err(Error::Save(_))));
    assert!(!acked(&requests(&hb)));
    // The state on disk is from before: the hub still has it.
    disk.full.store(false, Ordering::Relaxed);
    drop(b);
    let (mut b, _) = restore(&hub, &disk);
    assert_eq!(texts(&b.sync(0).unwrap()), ["not saved"]);
}

#[test]
fn the_work_after_a_sync_waits_until_its_events_are_out() {
    let hub = TestHub::start();
    let (mut a, mut b, hb, _) = chat(&hub);
    // A friend changed and a message waiting in the outbox (no network for it a moment ago).
    b.set_friend(a.user_id(), Some("Al".into()), None).unwrap();
    hb.fault(&deliver_path(&user_id(a.user_id())), Fault::Answer(503));
    b.send(a.user_id(), text("waited")).unwrap();
    assert_eq!(b.waiting(), 1);
    a.send(b.user_id(), text("one")).unwrap();
    // The first sync's wait goes out after the outbox, as ever; its answer comes back at once with the event.
    b.sync_begin(0).unwrap();
    assert_eq!(b.waiting(), 0);
    requests(&hb);
    a.send(b.user_id(), text("two")).unwrap();
    b.set_friend(a.user_id(), Some("Alex".into()), None).unwrap();
    assert_eq!(texts(&b.sync(0).unwrap()), ["one", "two"]);
    let sent = requests(&hb);
    assert!(sent.iter().all(|r| r == "GET /v1/inbox"), "{sent:?}");
    // Then the rest: the ack, the storage.
    b.after_sync().unwrap();
    let sent = requests(&hb);
    assert!(acked(&sent), "{sent:?}");
    assert!(sent.iter().any(|r| r == "PUT /v1/storage"), "{sent:?}");
    // A change written at once, beside the wait: the friend's page first, then the record (which keeps the friends
    // that fit, for a reader of before the pages; Oy 0.7.0, spec 4.3).
    b.set_friend(a.user_id(), Some("Alexa".into()), None).unwrap();
    b.write_storage().unwrap();
    assert_eq!(requests(&hb), ["PUT /v1/storage/pages", "PUT /v1/storage"]);
    assert!(b.storage_saved_at().is_some());
}

#[test]
fn a_guest_only_reads_and_acknowledges() {
    let hub = TestHub::start();
    let (mut a, mut b, hb, disk) = chat(&hub);
    // The app has work waiting: a friend changed, a message in the outbox.
    b.set_friend(a.user_id(), Some("Al".into()), None).unwrap();
    hb.fault(&deliver_path(&user_id(a.user_id())), Fault::Answer(503));
    b.send(a.user_id(), text("waited")).unwrap();
    assert_eq!(b.waiting(), 1);
    a.send(b.user_id(), text("for the guest")).unwrap();
    let guest_http = Http::new(hub.url());
    let mut guest = Client::restore_guest(guest_http.clone(), &disk.blob()).unwrap();
    guest.persist_to(disk.clone(), KEY).unwrap();
    assert_eq!(texts(&guest.sync(0).unwrap()), ["for the guest"]);
    assert_eq!(requests(&guest_http), ["GET /v1/inbox"]);
    guest.after_sync().unwrap();
    assert_eq!(requests(&guest_http), ["POST /v1/inbox/ack"]);
    assert_eq!(guest.waiting(), 1, "the outbox is the app's");
    drop(guest);
    // The app takes the event in as ever, and does its work.
    b.reload(&disk.blob()).unwrap();
    assert_eq!(texts(&b.sync(0).unwrap()), ["for the guest"]);
    b.after_sync().unwrap();
    assert_eq!(b.waiting(), 0);
    assert!(b.storage_saved_at().is_some());
    assert_eq!(texts(&a.sync(0).unwrap()), ["waited"]);
}

/// A guest whose call fails after it received, with a save failing too (a full disk): what it received was not saved,
/// so the hub is not told to forget it; after a crash the app still gets it.
#[test]
fn a_guest_acknowledges_nothing_it_could_not_save() {
    let hub = TestHub::start();
    let (mut a, mut b, _, disk) = chat(&hub);
    a.send(b.user_id(), text("keep me")).unwrap();
    let guest_http = Http::new(hub.url());
    let mut guest = Client::restore_guest(guest_http.clone(), &disk.blob()).unwrap();
    guest.persist_to(disk.clone(), KEY).unwrap();
    disk.full.store(true, Ordering::Relaxed);
    // The send takes the inbox in first, then its lookup is refused: the call fails, and its save too.
    guest_http.fault(oyip::net::api::LOOKUP, Fault::Answer(400));
    assert!(guest.send_yo(&username(random_u64() % 1_000_000_000)).is_err());
    requests(&guest_http);
    let _ = guest.after_sync();
    assert!(!acked(&requests(&guest_http)), "nothing saved, nothing acknowledged");
    drop(guest);
    disk.full.store(false, Ordering::Relaxed);
    b.reload(&disk.blob()).unwrap();
    assert_eq!(texts(&b.sync(0).unwrap()), ["keep me"]);
}

/// A guest's inbox as the notification service reads it: a page a sync, until none waits (Oy #54's `inbox_more`).
fn every_page(guest: &mut Client) -> Vec<Event> {
    let mut events = guest.sync(0).unwrap();
    while guest.inbox_more() {
        events.extend(guest.sync(0).unwrap());
    }
    events
}

/// A guest holds at most `GUEST_EVENTS` events for the app (an app not opened for long, the notification service
/// woken again and again): past them the oldest go, the guest still reads every envelope, and a push always shows its
/// Yo. The app gets the newest `GUEST_EVENTS`, once.
#[test]
fn a_guest_past_its_bound_still_reads_the_newest() {
    let hub = TestHub::start();
    let (mut a, mut b, _, disk) = chat(&hub);
    let n = yo_core::GUEST_EVENTS + 40;
    let mut guest = Client::restore_guest(Http::new(hub.url()), &disk.blob()).unwrap();
    guest.persist_to(disk.clone(), KEY).unwrap();
    // Two bursts, a push after each: the second goes past the bound.
    let mut shown = Vec::new();
    for burst in [0..yo_core::GUEST_EVENTS, yo_core::GUEST_EVENTS..n] {
        for i in burst {
            a.send(b.user_id(), text(&format!("{i}"))).unwrap();
        }
        shown.extend(texts(&every_page(&mut guest)));
        guest.after_sync().unwrap();
    }
    assert_eq!(shown, (0..n).map(|i| i.to_string()).collect::<Vec<_>>(), "the guest reads and shows every one");
    assert_eq!(guest.dropped(), 40, "the oldest held for the app went");
    // The next push: its Yo is read and shown, though the app has not taken the others.
    a.send(b.user_id(), text("newest")).unwrap();
    assert_eq!(texts(&guest.sync(0).unwrap()), ["newest"]);
    guest.after_sync().unwrap();
    assert_eq!(texts(&guest.sync(0).unwrap()), Vec::<String>::new(), "nothing twice");
    drop(guest);
    b.reload(&disk.blob()).unwrap();
    let mut all = Vec::new();
    for _ in 0..3 {
        all.extend(texts(&b.sync(0).unwrap()));
        b.acknowledge_events();
    }
    let newest: Vec<String> =
        (n + 1 - yo_core::GUEST_EVENTS..n).map(|i| i.to_string()).chain(["newest".into()]).collect();
    assert_eq!(all, newest, "the app gets the newest, once");
}

/// The notification service ends after its sync, before any ack: the next one is read again, seen, and passed over;
/// the new one shows, also with more waiting than one fetch brings.
#[test]
fn a_guest_after_one_that_did_not_acknowledge_shows_the_new_one() {
    let hub = TestHub::start();
    let (mut a, b, _, disk) = chat(&hub);
    let n = 2 * oyip::net::limits::MAX_INBOX_FETCH + 10;
    for i in 0..n {
        a.send(b.user_id(), text(&format!("{i}"))).unwrap();
    }
    let mut guest = Client::restore_guest(Http::new(hub.url()), &disk.blob()).unwrap();
    guest.persist_to(disk.clone(), KEY).unwrap();
    assert_eq!(texts(&every_page(&mut guest)).len(), n);
    drop(guest);
    for round in 0..2 {
        a.send(b.user_id(), text(&format!("new {round}"))).unwrap();
        let mut guest = Client::restore_guest(Http::new(hub.url()), &disk.blob()).unwrap();
        guest.persist_to(disk.clone(), KEY).unwrap();
        assert_eq!(texts(&every_page(&mut guest)), [format!("new {round}")]);
    }
}
