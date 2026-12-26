//! Photos and videos at the hub (spec 4.3): blobs uploaded signed, fetched by id, gone after their last fetch or their
//! time; quotas, the budget and the disk's free space; over HTTP against a real hub.

use oy_hub::config::Config;
use oyip::net::api;
use oyip::net::limits::{MAX_BLOB_FETCHES_ONE_DEVICE, MAX_BLOB_LEN};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use yo_core::media::{self, Media};
use yo_core::{Client, Error};
use yo_tests::{random_u64, register, ticket, username, Http, Inside, TestHub};

const DAY_MS: u64 = 24 * 3600 * 1000;

fn hub_with(change: impl FnOnce(&mut Config)) -> (TestHub, PathBuf) {
    let mut config = Config::for_tests();
    change(&mut config);
    let dir = config.blobs.dir.clone();
    (TestHub::start_with(config, "127.0.0.1:0"), dir)
}

fn someone(hub: &TestHub) -> (Client, Arc<Http>) {
    let http = Http::new(hub.url());
    (register(http.clone(), &username(random_u64() % 1_000_000_000), None), http)
}

fn noise(len: usize) -> Vec<u8> {
    let mut seed = random_u64() | 1;
    (0..len)
        .map(|_| {
            seed ^= seed << 13;
            seed ^= seed >> 7;
            seed ^= seed << 17;
            seed as u8
        })
        .collect()
}

/// Seals `len` bytes and uploads them for `fetches` fetches.
fn upload(client: &mut Client, len: usize, fetches: u32) -> (Media, Vec<u8>, Result<(), Error>) {
    let plain = noise(len);
    let (media, sealed) = media::seal(&plain, 1200, 1600).unwrap();
    let sent = client.upload(&media, fetches).unwrap().send(&sealed);
    (media, plain, sent)
}

/// Blob files on disk, and uploads under way.
fn files(dir: &Path) -> (usize, usize) {
    let mut stored = 0;
    for shard in std::fs::read_dir(dir).unwrap() {
        let shard = shard.unwrap();
        if shard.file_name() != "tmp" {
            stored += std::fs::read_dir(shard.path()).unwrap().count();
        }
    }
    (stored, std::fs::read_dir(dir.join("tmp")).unwrap().count())
}

/// No blob files left after the last acknowledgement or expiry.
fn all_gone(dir: &Path) {
    let until = std::time::Instant::now() + std::time::Duration::from_secs(5);
    while files(dir) != (0, 0) {
        assert!(std::time::Instant::now() < until, "{:?}", files(dir));
        std::thread::sleep(std::time::Duration::from_millis(10));
    }
}

fn status(request: reqwest::blocking::RequestBuilder) -> u16 {
    request.inside().unwrap().status().as_u16()
}

/// The answer to a PUT the hub refuses: asked for its ticket, or at its transfer.
fn refused(hub: &TestHub, path: &str, headers: &[(String, String)], length: usize) -> u16 {
    match ticket(&hub.url(), "PUT", path, headers, length, &[]) {
        Ok(path) => status(reqwest::blocking::Client::new().put(format!("{}{path}", hub.url())).body(vec![0; length])),
        Err(status) => status,
    }
}

/// Refused at the direct transfer, which anyone on the way could have said (spec 4.1): for the client no answer of the
/// hub's but a network error naming the status, so the app tries again later. A `429` is told as one: too many, not no
/// network, and it settles nothing either.
fn later<T: std::fmt::Debug>(result: Result<T, Error>, status: u16) {
    let error = result.unwrap_err();
    match status {
        429 => assert_eq!(error, Error::Refused(429)),
        _ => {
            assert!(matches!(&error, Error::Network(text) if text.contains(&format!("answered {status}"))), "{error:?}")
        }
    }
    assert!(media::retry_later(&error), "the app tries again later");
}

#[test]
fn a_blob_is_fetched_by_each_device_and_gone_after_the_last() {
    let (hub, dir) = hub_with(|_| {});
    let (mut alice, _) = someone(&hub);
    let (media, plain, sent) = upload(&mut alice, 300_000, 2);
    sent.unwrap();
    assert_eq!(files(&dir), (1, 0));
    // Fetched without identity, by its id alone: twice, then gone, file and all.
    let stranger = Http::new(hub.url());
    assert_eq!(media::fetch_open(stranger.as_ref(), &media).unwrap().unwrap(), plain);
    media::ack(stranger.as_ref(), &media.id).unwrap();
    assert_eq!(media::fetch_open(stranger.as_ref(), &media).unwrap().unwrap(), plain);
    media::ack(stranger.as_ref(), &media.id).unwrap();
    assert_eq!(media::fetch(stranger.as_ref(), &media).unwrap(), None);
    all_gone(&dir);
    // A wrong key or hash opens nothing.
    let (other, _, sent) = upload(&mut alice, 1000, 2);
    sent.unwrap();
    let wrong = Media { key: [0; 32], ..other.clone() };
    assert_eq!(media::fetch_open(stranger.as_ref(), &wrong), Err(Error::Protocol("media")));
    let lied = Media { sha256: [0; 32], ..other };
    assert_eq!(media::fetch(stranger.as_ref(), &lied), Err(Error::Protocol("media hash")));
}

#[test]
fn the_largest_blob_goes_and_comes_and_a_larger_one_is_refused() {
    let (hub, dir) = hub_with(|_| {});
    let (mut alice, _) = someone(&hub);
    let (media, plain, sent) = upload(&mut alice, media::MAX_MEDIA_LEN, 1);
    sent.unwrap();
    assert_eq!(media::fetch_open(Http::new(hub.url()).as_ref(), &media).unwrap().unwrap(), plain);
    media::ack(Http::new(hub.url()).as_ref(), &media.id).unwrap();
    assert!(media::seal(&noise(media::MAX_MEDIA_LEN + 1), 1, 1).is_err());
    // Refused by its length, before anyone is asked who sends it.
    assert_eq!(refused(&hub, &api::blob_put_path(&[9; 16], 1), &[], MAX_BLOB_LEN + 1), 400);
    all_gone(&dir);
}

/// Concurrent GETs reserve the budget (the fetches and three more); a cut-off stream returns its slot.
#[test]
fn concurrent_gets_reserve_the_budget_and_cutoff_returns_a_slot() {
    let (hub, dir) = hub_with(|_| {});
    let (mut alice, _) = someone(&hub);
    // The largest blob: more than the sockets hold, so a fetch not read is not complete.
    let (media, plain, sent) = upload(&mut alice, media::MAX_MEDIA_LEN, 1);
    sent.unwrap();
    let path = api::blob_path(&media.id);
    let fetch = || ticket(&hub.url(), "GET", &path, &[], 0, &[]);
    let started: Vec<_> =
        (0..4).map(|_| reqwest::blocking::get(format!("{}{}", hub.url(), fetch().unwrap())).unwrap()).collect();
    assert!(started.iter().all(|response| response.status().as_u16() == 200));
    assert_eq!(fetch(), Err(404), "all four GET slots are reserved");
    drop(started);
    let until = std::time::Instant::now() + std::time::Duration::from_secs(5);
    let stranger = Http::new(hub.url());
    let opened = loop {
        if let Some(opened) = media::fetch_open(stranger.as_ref(), &media).unwrap() {
            break opened;
        }
        assert!(std::time::Instant::now() < until, "the fetch cut off was given back");
        std::thread::sleep(std::time::Duration::from_millis(20));
    };
    assert_eq!(opened, plain);
    media::ack(stranger.as_ref(), &media.id).unwrap();
    assert_eq!(media::fetch(stranger.as_ref(), &media).unwrap(), None);
    all_gone(&dir);
}

#[test]
fn an_upload_must_be_signed_whole_and_once() {
    let (hub, dir) = hub_with(|_| {});
    let (mut alice, http) = someone(&hub);
    let (media, sealed) = media::seal(&noise(5000), 10, 10).unwrap();
    let path = api::blob_put_path(&media.id, 1);
    let hash = vec![(api::HEADER_BODY_HASH.to_string(), oyip::b64(&media.sha256))];
    // Checked before anything else: a length of a tag at least (`400`), fetches from 1 to the limit
    // (a group's members while each has one device), then the signature (`401` unsigned).
    assert_eq!(refused(&hub, &path, &hash, 15), 400);
    let most = MAX_BLOB_FETCHES_ONE_DEVICE;
    for (n, status) in [(0, 400), (most + 1, 400), (most, 401)] {
        assert_eq!(refused(&hub, &api::blob_put_path(&media.id, n), &hash, sealed.len()), status);
    }
    // A body that is not the signed one: refused, nothing kept.
    let tampered = {
        let mut bytes = sealed.clone();
        bytes[100] ^= 1;
        bytes
    };
    later(alice.upload(&media, 1).unwrap().send(&tampered), 400);
    assert_eq!(files(&dir), (0, 0));
    // Stored once; the same signed request again is a replay.
    alice.upload(&media, 1).unwrap().send(&sealed).unwrap();
    let (method, path, headers, body) = http.recorded.lock().unwrap().last().cloned().unwrap();
    assert_eq!(method, "PUT");
    assert_eq!(refused(&hub, &path, &headers, body.len()), 401);
    // The same id again, signed anew: taken (the core takes that for its own lost answer).
    let again = media::seal(&noise(10), 1, 1).unwrap();
    let same_id = Media { id: media.id, ..again.0 };
    assert_eq!(alice.upload(&same_id, 1).unwrap().send(&again.1), Ok(()));
    assert_eq!(files(&dir), (1, 0));
    // Not a blob id: no such route.
    assert_eq!(status(reqwest::blocking::Client::new().get(format!("{}/v1/blobs/AAAA", hub.url()))), 404);
}

#[test]
fn quotas_per_user_and_day_and_waiting_bytes() {
    let (hub, _) = hub_with(|config| {
        config.limits.blobs_per_user_day = 3;
        config.limits.blob_bytes_stored_per_user = 25_000;
    });
    let (mut alice, _) = someone(&hub);
    let (mut bob, _) = someone(&hub);
    for _ in 0..3 {
        upload(&mut alice, 100, 1).2.unwrap();
    }
    later(upload(&mut alice, 100, 1).2, 429);
    // Someone else's quota is their own.
    let (waiting, _, sent) = upload(&mut bob, 20_000, 1);
    sent.unwrap();
    // Bytes waiting for their fetches: more only once these are fetched.
    later(upload(&mut bob, 10_000, 1).2, 429);
    media::fetch(Http::new(hub.url()).as_ref(), &waiting).unwrap().unwrap();
    media::ack(Http::new(hub.url()).as_ref(), &waiting.id).unwrap();
    upload(&mut bob, 10_000, 1).2.unwrap();
}

#[test]
fn the_budget_and_the_free_disk_hold_uploads_until_there_is_room() {
    let (hub, _) = hub_with(|config| config.blobs.budget_bytes = 30_000);
    let (mut alice, _) = someone(&hub);
    let (first, _, sent) = upload(&mut alice, 20_000, 1);
    sent.unwrap();
    later(upload(&mut alice, 20_000, 1).2, 507);
    // Fetched, deleted: room again.
    media::fetch(Http::new(hub.url()).as_ref(), &first).unwrap().unwrap();
    media::ack(Http::new(hub.url()).as_ref(), &first.id).unwrap();
    upload(&mut alice, 20_000, 1).2.unwrap();

    let (hub, _) = hub_with(|config| config.blobs.min_free_bytes = u64::MAX / 4);
    let (mut alice, _) = someone(&hub);
    later(upload(&mut alice, 100, 1).2, 507);
}

#[test]
fn a_blob_lives_thirty_days_at_most() {
    let (hub, dir) = hub_with(|_| {});
    let (mut alice, _) = someone(&hub);
    let (media, _, sent) = upload(&mut alice, 1000, 3);
    sent.unwrap();
    let http = Http::new(hub.url());
    media::fetch(http.as_ref(), &media).unwrap().unwrap();
    let now = oy_hub::now_ms();
    hub.hub.prune(now + 29 * DAY_MS).unwrap();
    assert!(media::fetch(http.as_ref(), &media).unwrap().is_some(), "within its time");
    hub.hub.prune(now + 31 * DAY_MS).unwrap();
    assert_eq!(media::fetch(http.as_ref(), &media).unwrap(), None);
    assert_eq!(files(&dir), (0, 0));
}

#[test]
fn a_deleted_account_takes_its_blobs_and_strays_are_swept() {
    let (hub, dir) = hub_with(|_| {});
    let (mut alice, _) = someone(&hub);
    let (mut bob, _) = someone(&hub);
    let (media, _, sent) = upload(&mut alice, 1000, 1);
    sent.unwrap();
    let (kept, _, sent) = upload(&mut bob, 1000, 1);
    sent.unwrap();
    alice.delete_account().unwrap();
    let http = Http::new(hub.url());
    assert_eq!(media::fetch(http.as_ref(), &media).unwrap(), None);
    assert_eq!(files(&dir), (1, 0));
    // A file no blob owns, an upload left behind long ago: gone with the hourly cleanup. Bob's stays.
    std::fs::create_dir_all(dir.join("ab")).unwrap();
    std::fs::write(dir.join("ab").join("ab".repeat(16)), b"stray").unwrap();
    let left = std::fs::File::create(dir.join("tmp").join("cut-off")).unwrap();
    left.set_modified(std::time::SystemTime::now() - std::time::Duration::from_secs(2 * 3600)).unwrap();
    std::fs::write(dir.join("tmp").join("under-way"), b"").unwrap();
    assert_eq!(files(&dir), (2, 2));
    hub.hub.prune(oy_hub::now_ms()).unwrap();
    assert_eq!(files(&dir), (1, 1), "the recent upload stays");
    assert!(media::fetch(http.as_ref(), &kept).unwrap().is_some());
}

#[test]
fn fetches_are_limited_per_address_and_uploads_by_device() {
    let (hub, _) = hub_with(|config| config.limits.anonymous_per_ip_minute = 2);
    let (mut alice, _) = someone(&hub);
    let (media, _, sent) = upload(&mut alice, 100, 5);
    sent.unwrap();
    // Uploads are signed: the device's rate, not the address's.
    for _ in 0..3 {
        upload(&mut alice, 100, 1).2.unwrap();
    }
    let http = Http::new(hub.url());
    media::fetch(http.as_ref(), &media).unwrap().unwrap();
    media::fetch(http.as_ref(), &media).unwrap().unwrap();
    later(media::fetch(http.as_ref(), &media), 429);
}

#[test]
fn get_budget_does_not_consume_fetches_but_ack_does() {
    let (hub, dir) = hub_with(|_| {});
    let (mut sender, _) = someone(&hub);
    let (m, plain, sent) = upload(&mut sender, 100, 1);
    sent.unwrap();
    let http = Http::new(hub.url());
    for _ in 0..4 {
        assert_eq!(media::fetch_open(http.as_ref(), &m).unwrap(), Some(plain.clone()));
    }
    assert_eq!(media::fetch(http.as_ref(), &m).unwrap(), None, "GET budget exhausted");
    assert_eq!(files(&dir), (1, 0), "still stored until acknowledgement or expiry");
    media::ack(http.as_ref(), &m.id).unwrap();
    media::ack(http.as_ref(), &m.id).unwrap();
    all_gone(&dir);
}

#[test]
fn raw_gets_never_consume_fetches_and_unacknowledged_blobs_expire() {
    let (hub, dir) = hub_with(|_| {});
    let (mut sender, _) = someone(&hub);
    let (m, _, sent) = upload(&mut sender, 100, 1);
    sent.unwrap();
    let url = format!("{}{}", hub.url(), api::blob_path(&m.id));
    for _ in 0..4 {
        assert_eq!(
            reqwest::blocking::Client::new().get(&url).inside().unwrap().bytes().unwrap().len(),
            m.size as usize
        );
    }
    assert_eq!(status(reqwest::blocking::Client::new().get(&url)), 404);
    assert_eq!(files(&dir), (1, 0));
    hub.hub.prune(oy_hub::now_ms() + 31 * 24 * 60 * 60 * 1000).unwrap();
    all_gone(&dir);
}
