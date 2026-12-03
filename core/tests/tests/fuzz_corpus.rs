//! Writes the seeds of Yo's fuzzers (core_receive, wire_content): a device's state before anyone wrote to it, and
//! the payloads of what arrives (a session's first message, a profile, Yos), framed as the core_receive target reads
//! them. Run when the formats change:
//!   dev/cargo test -p yo-tests --test e2e fuzz_corpus -- --ignored

use oyip::net::api;
use std::sync::{Arc, Mutex};
use yo_core::SendYo;
use yo_core::Store;
use yo_tests::{random_u64, register, username, Http, TestHub};

#[derive(Default)]
struct Saved(Mutex<Vec<u8>>);

impl Store<yo_core::Content> for Saved {
    fn save_state(&self, state: &yo_core::state::State, records: yo_core::signal::Entries) -> Result<(), String> {
        let blob = yo_tests::saved_bytes(state, records);
        *self.0.lock().unwrap() = blob;
        Ok(())
    }
}

/// The state key (the store here keeps the state as it is).
const KEY: [u8; 32] = [0x42; 32];

fn write(dir: &str, name: &str, bytes: &[u8]) {
    let dir = format!(
        "{}/fuzz/seeds/{}",
        env!("CARGO_MANIFEST_DIR"),
        dir.trim_start_matches("corpus/").trim_start_matches("seeds")
    );
    std::fs::create_dir_all(&dir).unwrap();
    std::fs::write(format!("{dir}/{name}"), bytes).unwrap();
}

#[test]
#[ignore]
fn write_fuzz_corpus() {
    let hub = TestHub::start();
    let n = random_u64() % 1_000_000_000;
    let (pa, pb) = (username(n), username(n + 1));
    let ha = Http::new(hub.url());
    let mut a = register(ha.clone(), &pa, Some("ALICE"));
    let mut b = register(Http::new(hub.url()), &pb, Some("BOB"));
    // B's state before anything arrives.
    let saved = Arc::new(Saved::default());
    b.persist_to(saved.clone(), KEY).unwrap();
    write("seeds", "core_state.bin", &saved.0.lock().unwrap());
    // What B's check of A's identity answers.
    let (account_key, device_key) = ha
        .sent
        .lock()
        .unwrap()
        .iter()
        .find(|(_, path, _)| path == api::REGISTER)
        .map(|(_, _, body)| {
            let device = oyip::decode::<api::Register>(body).unwrap().device;
            let certificate =
                oyip::net::cert::DeviceCertificate::verify(device.certificate.as_slice(), &device.device_key).unwrap();
            (certificate.account_key, device.device_key)
        })
        .unwrap();
    let lookup = api::LookupResult {
        user_id: yo_tests::user_id(a.user_id()),
        account_key,
        devices: vec![api::Device { key: device_key, id: 1 }],
        bundles: vec![],
    };
    let named = api::LookupNamed { found: lookup, username: Some(pa.as_bytes().to_vec().into()) };
    write("seeds", "core_lookup.bin", &oyip::encode(&api::LookupBot { named, bot: 0 }));
    // A's first message (with its profile), then more.
    a.send_yo(&pb).unwrap();
    a.send_yo(&pb).unwrap();
    a.send(&pb, yo_tests::tagged("hello".into())).unwrap();
    // Exercise authenticated group changes and group/direct media through the same receive entry point.
    let media = yo_core::media::seal(b"fuzz media", 1, 1).unwrap().0;
    a.send(&pb, yo_core::Content::Photo(media.clone())).unwrap();
    a.send(&pb, yo_core::Content::Video { media: media.clone(), duration_ms: 1 }).unwrap();
    let (group, _) = a.create_group("FUZZ", &[b.user_id().to_owned()]).unwrap();
    a.send_group(&group, yo_core::Content::Yo).unwrap();
    a.send_group(&group, yo_core::Content::Photo(media.clone())).unwrap();
    a.send_group(&group, yo_core::Content::Video { media, duration_ms: 1 }).unwrap();
    let to_b = api::deliver_path(&yo_tests::user_id(b.user_id()));
    let envelopes: Vec<Vec<u8>> = ha
        .sent
        .lock()
        .unwrap()
        .iter()
        .filter(|(method, path, _)| method == "POST" && *path == to_b)
        .map(|(_, _, body)| body.clone())
        .collect();
    assert!(envelopes.len() >= 3, "{}", envelopes.len());
    // core_receive: a sequence of payloads, out of their seals, each as u32 length + bytes.
    let mut framed = Vec::new();
    for envelope in &envelopes {
        let (payload, _) = yo_core::sealed::testing::open(&b.account_secret(), envelope).unwrap();
        framed.extend_from_slice(&(payload.len() as u32).to_be_bytes());
        framed.extend_from_slice(&payload);
    }
    write("corpus/core_receive", "chat", &framed);
    // wire_content: Yo contents as they go into the seal.
    for content in [yo_core::Content::Yo, yo_tests::tagged("hi".into())] {
        let bytes = yo_core::content::Message { sent_at_ms: 1, group: None, content }.encode().unwrap();
        write("corpus/wire_content", &format!("content-{}", bytes.len()), &bytes);
    }
}
