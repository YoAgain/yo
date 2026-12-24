//! One photo sent to several chats at once is uploaded once (Oy spec 4.3, "One upload for several chats"): through
//! `YoClient`, as the apps do it, against a real hub. Whoever fetches when: nobody finds it gone, nobody gets it twice,
//! and the hub lets it go with the last.

use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::Arc;
use yo::{HttpResult, HttpTransport, MessageKind, SendTarget, YoClient, YoError, YoEvent, YoMedia};
use yo_tests::{random_u64, register_on, username, Disk, Http, Process, TestHub};

/// An app's transport that counts the uploads.
struct Counting(Arc<Http>, Arc<AtomicUsize>);

impl HttpTransport for Counting {
    fn opened(&self, _: String, _: String, _: u16) {}

    fn request(&self, method: String, path: String, headers: Vec<yo::Header>, body: Vec<u8>) -> HttpResult {
        if method == "PUT" && path.starts_with("/v1/blobs/") {
            self.1.fetch_add(1, Ordering::SeqCst);
        }
        let headers: Vec<(String, String)> = headers.into_iter().map(|h| (h.name, h.value)).collect();
        match yo_core::Transport::request_headers(self.0.as_ref(), &method, &path, &headers, &body) {
            Ok((r, said)) => {
                let headers = said.into_iter().map(|(name, value)| yo::Header { name, value }).collect();
                HttpResult { status: r.status, body: r.body, error: None, headers }
            }
            Err(e) => HttpResult { status: 0, body: Vec::new(), error: Some(e), headers: Vec::new() },
        }
    }
}

const PHOTO: &[u8] = b"JPEG of a dog";

/// Who sends, and what they uploaded.
struct Sender {
    hub: TestHub,
    disk: Arc<Disk>,
    uploads: Arc<AtomicUsize>,
    client: Arc<YoClient>,
}

impl Sender {
    fn new() -> Self {
        Self::on(TestHub::start())
    }

    fn on(hub: TestHub) -> Self {
        let (disk, uploads) = (Disk::new(), Arc::default());
        let client = someone(&hub, disk.clone(), &uploads);
        Sender { hub, disk, uploads, client }
    }

    fn friends(&self, n: usize) -> Vec<Arc<YoClient>> {
        (0..n).map(|_| someone(&self.hub, Disk::new(), &Arc::default())).collect()
    }

    /// Yo ends and starts again.
    fn restart(self) -> Self {
        let Sender { hub, disk, uploads, client } = self;
        drop(client);
        disk.thaw();
        let transport = Arc::new(Counting(Http::new(hub.url()), uploads.clone()));
        let client = YoClient::open_db(transport, disk.db(), vec![7; 32], false, Some(Process::new(&disk))).unwrap();
        Sender { hub, disk, uploads, client }
    }

    /// The photo picked once, for one more chat: sealed anew each time, as the apps do. What its Yo names.
    fn upload(&self, to: SendTarget) -> YoMedia {
        let sealed = yo::seal_media(PHOTO.to_vec(), 40, 30).unwrap();
        self.client.upload_media_shared(to, "pick".into(), sealed.media, sealed.ciphertext).unwrap().media
    }

    fn give(&self, to: SendTarget, again: SendTarget) {
        let media = self.upload(to);
        self.client.send(again, MessageKind::Photo { media }).unwrap();
    }

    fn give_to(&self, friend: &YoClient) {
        self.give(contact(friend), contact(friend));
    }

    /// A minute later: the app's next sync names the number.
    fn close(&self) {
        self.client.core_for_tests(|c| c.age_shared_media_for_tests());
        self.client.sync(0).unwrap();
    }

    fn uploads(&self) -> usize {
        self.uploads.load(Ordering::SeqCst)
    }
}

fn someone(hub: &TestHub, disk: Arc<Disk>, uploads: &Arc<AtomicUsize>) -> Arc<YoClient> {
    let transport = Arc::new(Counting(Http::new(hub.url()), uploads.clone()));
    let name = username(random_u64() % 1_000_000_000);
    register_on(transport, disk, vec![7; 32], name, None, None, None, 0, String::new()).unwrap()
}

fn contact(friend: &YoClient) -> SendTarget {
    SendTarget::Contact { id: friend.user_id() }
}

/// The photos that came for `friend`.
fn photos(friend: &YoClient) -> Vec<YoMedia> {
    let mut photos = Vec::new();
    loop {
        let events = friend.sync(0).unwrap();
        if events.is_empty() {
            return photos;
        }
        photos.extend(events.into_iter().filter_map(|event| match event {
            YoEvent::Message { kind: MessageKind::Photo { media }, .. }
            | YoEvent::GroupMessage { kind: MessageKind::Photo { media }, .. } => Some(media),
            _ => None,
        }));
    }
}

/// `friend` has exactly one photo and fetches it; not acknowledged yet.
fn fetched(friend: &YoClient) -> YoMedia {
    let mut photos = photos(friend);
    assert_eq!(photos.len(), 1, "once, never twice");
    let media = photos.remove(0);
    assert_eq!(friend.fetch_media(media.clone()).unwrap().as_deref(), Some(PHOTO), "never lost");
    media
}

fn took(friend: &YoClient) -> YoMedia {
    let media = fetched(friend);
    friend.ack_media(media.id.clone()).unwrap();
    media
}

/// The first has it, fetched three times and acknowledged twice (an answer lost), before the second is sent it.
#[test]
fn the_first_may_have_it_before_the_second_is_sent_it() {
    let sender = Sender::new();
    let friends = sender.friends(2);
    sender.give_to(&friends[0]);
    let media = fetched(&friends[0]);
    for _ in 0..2 {
        assert!(friends[0].fetch_media(media.clone()).unwrap().is_some());
    }
    for _ in 0..2 {
        friends[0].ack_media(media.id.clone()).unwrap();
    }
    sender.give_to(&friends[1]);
    sender.close();
    // Named by now, and the first says it once more: the second's is still there.
    friends[0].ack_media(media.id.clone()).unwrap();
    assert_eq!(took(&friends[1]).id, media.id, "the same file");
    assert_eq!(friends[1].fetch_media(media).unwrap(), None, "gone with the last");
    assert_eq!(sender.uploads(), 1);
}

/// Ten contacts and a group, some there at once, one only days later: one upload, and it waits for that one.
#[test]
fn ten_contacts_and_a_group_get_one_upload() {
    let sender = Sender::new();
    let friends = sender.friends(10);
    let members = sender.friends(2);
    let group = sender.client.create_group("FAMILY".into(), members.iter().map(|m| m.user_id()).collect()).unwrap().id;
    for member in &members {
        photos(member);
    }
    let mut media = None;
    for friend in &friends[..9] {
        sender.give_to(friend);
        media = Some(took(friend));
    }
    sender.give_to(&friends[9]);
    let to = || SendTarget::Group { id: group.clone() };
    sender.give(to(), to());
    assert_eq!(sender.uploads(), 1);
    sender.close();
    for member in &members {
        took(member);
    }
    let media = media.unwrap();
    assert!(friends[0].fetch_media(media.clone()).unwrap().is_some(), "the tenth has not yet");
    took(&friends[9]);
    assert_eq!(friends[9].fetch_media(media).unwrap(), None);
}

/// Everybody has it before the number is named: gone as it is named, not before.
#[test]
fn all_there_before_the_number_is_named() {
    let sender = Sender::new();
    let friends = sender.friends(2);
    for friend in &friends {
        sender.give_to(friend);
        took(friend);
    }
    // Sent it a second time: that is an upload of its own.
    sender.give_to(&friends[0]);
    assert_eq!(sender.uploads(), 2);
    let own = took(&friends[0]);
    assert_eq!(friends[0].fetch_media(own).unwrap(), None);
    // The next is sent the first upload, still there though the two so far have it.
    let third = sender.friends(1).remove(0);
    sender.give_to(&third);
    let media = took(&third);
    assert!(third.fetch_media(media.clone()).unwrap().is_some(), "not named");
    sender.close();
    assert_eq!(third.fetch_media(media).unwrap(), None);
    assert_eq!(sender.uploads(), 2);
}

/// Yo ends between two Yos, and once more before the number is named: the second shares the upload, and both count.
#[test]
fn a_crash_between_two_yos_loses_nothing_and_uploads_nothing_again() {
    let sender = Sender::new();
    let friends = sender.friends(3);
    sender.give_to(&friends[0]);
    took(&friends[0]);
    // Uploaded, but its Yo not queued as Yo ended: sent after it.
    let media = sender.upload(contact(&friends[1]));
    let sender = sender.restart();
    sender.client.send(contact(&friends[1]), MessageKind::Photo { media }).unwrap();
    sender.give_to(&friends[2]);
    let sender = sender.restart();
    sender.close();
    took(&friends[1]);
    let media = took(&friends[2]);
    assert_eq!(friends[2].fetch_media(media).unwrap(), None);
    assert_eq!(sender.uploads(), 1);
}

/// One that waited here until the number was named: refused with nothing queued, then uploaded for itself. What was
/// uploaded and undone before its Yo counts for nobody.
#[test]
fn one_too_late_gets_an_upload_of_its_own() {
    let sender = Sender::new();
    let friends = sender.friends(3);
    sender.give_to(&friends[0]);
    let late = sender.upload(contact(&friends[1]));
    sender.upload(contact(&friends[2])); // undone
    sender.close();
    took(&friends[0]);
    let sent = sender.client.send(contact(&friends[1]), MessageKind::Photo { media: late.clone() });
    assert!(matches!(sent, Err(YoError::MediaClosed)));
    assert_eq!(sender.client.waiting(), 0);
    assert!(photos(&friends[1]).is_empty());
    assert_eq!(friends[1].fetch_media(late.clone()).unwrap(), None, "the first was all it was for");
    // As the apps: the same sealed bytes under a new id. (Sealed anew here, the test has not kept them.)
    let again = yo::media_again(late.clone()).unwrap();
    assert!(again.id != late.id && again.key == late.key && again.sha256 == late.sha256);
    let own = yo::seal_media(PHOTO.to_vec(), 40, 30).unwrap();
    sender.client.upload_media_to(contact(&friends[1]), own.media.clone(), own.ciphertext).unwrap();
    sender.client.send(contact(&friends[1]), MessageKind::Photo { media: own.media }).unwrap();
    let media = took(&friends[1]);
    assert_eq!(friends[1].fetch_media(media).unwrap(), None);
}

/// Tapped at the same moment, before the first upload is through: the others wait for it, none uploads beside it.
#[test]
fn several_at_the_same_moment_share_one_upload() {
    let sender = Sender::new();
    let friends = sender.friends(5);
    std::thread::scope(|s| {
        for friend in &friends {
            s.spawn(|| sender.give_to(friend));
        }
    });
    assert_eq!(sender.uploads(), 1);
    sender.close();
    let took: Vec<_> = friends.iter().map(|friend| took(friend)).collect();
    assert!(took.iter().all(|media| media.id == took[0].id));
    assert_eq!(friends[0].fetch_media(took[0].clone()).unwrap(), None);
}

/// A friend with two phones, one of them new to the sender: both have it before it goes, whichever comes last.
#[test]
fn every_phone_of_a_friend_counts() {
    let mut config = oy_hub::config::Config::for_tests();
    config.yo_mut().add_devices = true;
    let sender = Sender::on(TestHub::start_with(config, "127.0.0.1:0"));
    let friends = sender.friends(2);
    sender.give_to(&friends[0]);
    took(&friends[0]);
    let name = username(random_u64() % 1_000_000_000);
    let phone = |secret| {
        let transport = Arc::new(Counting(Http::new(sender.hub.url()), Arc::default()));
        register_on(transport, Disk::new(), vec![7; 32], name.clone(), secret, None, None, 0, String::new()).unwrap()
    };
    let first = phone(None);
    // The sender knows this one.
    sender.client.send(contact(&first), MessageKind::Yo).unwrap();
    let second = phone(Some(first.core_for_tests(|c| c.account_secret().to_vec())));
    assert_eq!(second.user_id(), first.user_id());
    sender.give_to(&first);
    sender.close();
    took(&first);
    let media = took(&second);
    assert_eq!(second.fetch_media(media).unwrap(), None, "gone with the last phone");
    assert_eq!(sender.uploads(), 1);
}

/// 1, 10 and 50 contacts and a group: what is uploaded and how long until every Yo is out, shared and as before.
/// `cargo test … how_much -- --ignored --nocapture`.
#[test]
#[ignore = "a measurement"]
fn how_much_it_saves() {
    let plain: Vec<u8> = (0..400_000u32).map(|n| (n.wrapping_mul(2_654_435_761) >> 13) as u8).collect();
    for contacts in [1, 10, 50] {
        for shared in [false, true] {
            let sender = Sender::new();
            let friends = sender.friends(contacts);
            let members = sender.friends(2);
            let ids = members.iter().map(|m| m.user_id()).collect();
            let group = sender.client.create_group("FAMILY".into(), ids).unwrap().id;
            let targets: Vec<Box<dyn Fn() -> SendTarget + '_>> = (friends.iter())
                .map(|f| Box::new(|| contact(f)) as Box<dyn Fn() -> SendTarget>)
                .chain([Box::new(|| SendTarget::Group { id: group.clone() }) as Box<dyn Fn() -> SendTarget>])
                .collect();
            let (began, mut first) = (std::time::Instant::now(), None);
            for to in &targets {
                let sealed = yo::seal_media(plain.clone(), 40, 30).unwrap();
                let media = if shared {
                    let up = sender.client.upload_media_shared(to(), "pick".into(), sealed.media, sealed.ciphertext);
                    up.unwrap().media
                } else {
                    sender.client.upload_media_to(to(), sealed.media.clone(), sealed.ciphertext).unwrap();
                    sealed.media
                };
                sender.client.send(to(), MessageKind::Photo { media }).unwrap();
                first.get_or_insert(began.elapsed());
            }
            let all = began.elapsed();
            sender.close();
            let mut last = None;
            for who in friends.iter().chain(&members) {
                let mut got = photos(who);
                assert_eq!(got.len(), 1, "once");
                let media = got.remove(0);
                assert_eq!(who.fetch_media(media.clone()).unwrap().as_deref(), Some(&plain[..]), "never lost");
                who.ack_media(media.id.clone()).unwrap();
                last = Some(media);
            }
            assert_eq!(friends[0].fetch_media(last.unwrap()).unwrap(), None, "none left");
            let uploads = sender.uploads();
            println!(
                "{contacts} contacts and a group, shared {shared}: {uploads} uploads, {} KB, first Yo {first:?}, all {all:?}",
                uploads * plain.len() / 1000
            );
        }
    }
}

/// What becomes of the upload that is shared (`open=1`); any other gets through.
#[derive(Clone, Copy, PartialEq)]
enum First {
    Arrives,
    /// The hub never sees it.
    Lost,
    /// The hub has it, the app never hears so: ended for the one beside it, or the line broke.
    Unheard,
}
struct Losing(Counting, Arc<std::sync::Mutex<First>>);
impl HttpTransport for Losing {
    fn opened(&self, _: String, _: String, _: u16) {}

    fn request(&self, method: String, path: String, headers: Vec<yo::Header>, body: Vec<u8>) -> HttpResult {
        let first = if method == "PUT" && path.contains("open=1") { *self.1.lock().unwrap() } else { First::Arrives };
        let gone = || HttpResult { status: 0, body: Vec::new(), error: Some("gone".into()), headers: Vec::new() };
        match first {
            First::Arrives => self.0.request(method, path, headers, body),
            First::Lost => gone(),
            First::Unheard => {
                assert_eq!(self.0.request(method, path, headers, body).status, 201, "the hub took it");
                gone()
            }
        }
    }
}

/// One photo for two friends whose shared upload has a second try beside it under the same id, an upload of its own
/// (Android's `UploadRace`). Whichever gets there, and in whichever order: each friend has it once, it counts once
/// against the sender's room at the hub, and nothing of it is left there once both took it.
/// Not `beside`: the second is the same upload tried again.
fn two_tries(first: First, second_before: bool, beside: bool) {
    let sealed = || yo::seal_media(vec![7; 40_000], 40, 30).unwrap();
    let size = sealed().ciphertext.len() as u64;
    let mut config = oy_hub::config::Config::for_tests();
    // Room for the photo of both friends if each has its own, not for a third.
    config.limits.blob_bytes_stored_per_user = size * 5 / 2;
    let hub = TestHub::start_with(config, "127.0.0.1:0");
    let way = Arc::new(std::sync::Mutex::new(first));
    let transport = Arc::new(Losing(Counting(Http::new(hub.url()), Arc::default()), way.clone()));
    let name = username(random_u64() % 1_000_000_000);
    let ann = register_on(transport, Disk::new(), vec![7; 32], name, None, None, None, 0, String::new()).unwrap();
    let friends = [(); 2].map(|()| someone(&hub, Disk::new(), &Arc::default()));

    let one = sealed();
    let to = || contact(&friends[0]);
    let own = |c: &YoClient| c.upload_media_to(to(), one.media.clone(), one.ciphertext.clone());
    let shared = |c: &YoClient| c.upload_media_shared(to(), "pick".into(), one.media.clone(), one.ciphertext.clone());
    if second_before {
        own(&ann).unwrap();
    }
    let named = shared(&ann);
    assert_eq!(named.is_ok(), first == First::Arrives);
    if !second_before && first == First::Unheard && !beside {
        *way.lock().unwrap() = First::Arrives;
        assert_eq!(shared(&ann).unwrap().media.id, one.media.id);
    } else if !second_before {
        own(&ann).unwrap();
    }
    let media = named.map_or(one.media.clone(), |shared| shared.media);
    assert_eq!(media.id, one.media.id, "one id, whichever was first");
    ann.send(to(), MessageKind::Photo { media }).unwrap();
    // The other friend's, after it.
    *way.lock().unwrap() = First::Arrives;
    let two = sealed();
    let media = ann.upload_media_shared(contact(&friends[1]), "pick".into(), two.media, two.ciphertext).unwrap().media;
    ann.send(contact(&friends[1]), MessageKind::Photo { media }).unwrap();
    let close = || {
        ann.core_for_tests(|c| c.age_shared_media_for_tests());
        ann.sync(0).unwrap();
    };
    close();
    let took: Vec<YoMedia> = (friends.iter())
        .map(|friend| {
            let mut photos = photos(friend);
            assert_eq!(photos.len(), 1, "once");
            let media = photos.remove(0);
            assert!(friend.fetch_media(media.clone()).unwrap().is_some(), "there");
            friend.ack_media(media.id.clone()).unwrap();
            media
        })
        .collect();
    close();
    for (friend, media) in friends.iter().zip(took) {
        assert_eq!(friend.fetch_media(media).unwrap(), None, "nothing left at the hub");
    }
    // The whole room is there again: two more fit.
    for _ in 0..2 {
        let more = sealed();
        ann.upload_media_to(to(), more.media, more.ciphertext).expect("its room is free");
    }
}

#[test]
fn beside_a_shared_upload_the_second_is_there_alone() {
    two_tries(First::Lost, false, true);
}

#[test]
fn beside_a_shared_upload_the_second_is_there_first() {
    two_tries(First::Arrives, true, true);
}

#[test]
fn beside_a_shared_upload_the_second_comes_after_it() {
    two_tries(First::Arrives, false, true);
}

#[test]
fn beside_a_shared_upload_nobody_heard_of_the_second_counts() {
    two_tries(First::Unheard, false, true);
}

#[test]
fn a_shared_upload_nobody_heard_of_is_tried_again() {
    two_tries(First::Unheard, false, false);
}
