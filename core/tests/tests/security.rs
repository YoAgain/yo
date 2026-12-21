//! What a stranger tries at the hub: spending someone else's requests, filling the disk without an identity
//! (SECURITY.md, Hub).

use oy_hub::config::Config;
use oyip::net::api;
use yo_tests::{devices_hash, random_u64, register, user_id, username, Http, Inside, TestHub};

fn now_ms() -> u64 {
    oy_hub::now_ms()
}

/// Posts an envelope to a user as a stranger, with the device check and any extra headers; the status.
fn post_envelope(url: &str, user: &str, hash: &[u8; 32], extra: &[(&str, &str)]) -> u16 {
    let mut request = reqwest::blocking::Client::new()
        .post(format!("{url}{}", api::deliver_path(&user_id(user))))
        .header(api::HEADER_COPIES, "1")
        .header(api::HEADER_DEVICES, oyip::b64(hash))
        .body(yo_tests::copies(&[1], &yo_tests::junk(7)));
    for (name, value) in extra {
        request = request.header(*name, *value);
    }
    request.inside().unwrap().status().as_u16()
}

#[test]
fn a_stranger_who_knows_a_device_id_cannot_spend_its_requests() {
    let mut config = Config::for_tests();
    config.limits.signed_per_device_minute = 5;
    let hub = TestHub::start_with(config, "127.0.0.1:0");
    let mut a = register(Http::new(hub.url()), &username(random_u64() % 1_000_000_000), None);
    let device = oyip::b64(&a.device_id());
    let client = reqwest::blocking::Client::new();
    for _ in 0..20 {
        let status = client
            .get(format!("{}{}", hub.url(), api::inbox_path(0)))
            .header(oyip::net::request::HEADER_DEVICE, &device)
            .header(oyip::net::request::HEADER_TIME, now_ms().to_string())
            .header(oyip::net::request::HEADER_SIGNATURE, oyip::b64(&[1; 64]))
            .inside()
            .unwrap()
            .status()
            .as_u16();
        assert_eq!(status, 401, "a bad signature is no request of the device's");
    }
    a.sync(0).expect("the device's own requests still go through");
}

#[test]
fn anonymous_requests_are_limited_per_address_except_for_the_servers_own() {
    let mut config = Config::for_tests();
    // Three unsigned requests a minute.
    config.limits.anonymous_per_ip_minute = 3;
    config.trust_cloudflare = true;
    let hub = TestHub::start_with(config, "127.0.0.1:0");
    let b = register(Http::new(hub.url()), &username(random_u64() % 1_000_000_000), None);
    let url = hub.url();
    let hash = devices_hash(&url, b.user_id()).unwrap();
    // From 127.0.0.1 without CF-Connecting-IP: the server's own service (YoGPT), not limited.
    for _ in 0..5 {
        assert_eq!(post_envelope(&url, b.user_id(), &hash, &[]), 202);
    }
    // Through Cloudflare: by the client's address.
    let from = [("cf-connecting-ip", "203.0.113.9")];
    let statuses: Vec<u16> = (0..4).map(|_| post_envelope(&url, b.user_id(), &hash, &from)).collect();
    assert_eq!(statuses, [202, 202, 202, 429]);
    // Another address has its own budget; an address in the same IPv6 /64 shares one.
    assert_eq!(post_envelope(&url, b.user_id(), &hash, &[("cf-connecting-ip", "203.0.113.10")]), 202);
    let v6 = |ip: &'static str| [("cf-connecting-ip", ip)];
    let statuses: Vec<u16> = ["2001:db8:1:2::1", "2001:db8:1:2::2", "2001:db8:1:2::3", "2001:db8:1:2:ffff::4"]
        .into_iter()
        .map(|ip| post_envelope(&url, b.user_id(), &hash, &v6(ip)))
        .collect();
    assert_eq!(statuses, [202, 202, 202, 429]);
}

#[test]
fn nothing_is_stored_without_identity_while_the_disk_is_nearly_full() {
    let dir = std::env::temp_dir().join(format!("yo-hub-security-{}-{}", std::process::id(), random_u64()));
    std::fs::create_dir_all(&dir).unwrap();
    let mut config = Config::for_tests();
    config.db_path = dir.join("hub.sqlite").to_string_lossy().into_owned();
    config.limits.db_min_free_bytes = u64::MAX;
    let hub = TestHub::start_with(config, "127.0.0.1:0");
    // Registration is signed and small, and goes on: an account can still be made and read its mail.
    let b = register(Http::new(hub.url()), &username(random_u64() % 1_000_000_000), None);
    let url = hub.url();
    let probe = reqwest::blocking::Client::new()
        .post(format!("{url}{}", api::deliver_path(&user_id(b.user_id()))))
        .header(api::HEADER_COPIES, "1")
        .header(api::HEADER_DEVICES, oyip::b64(&[0; 32]))
        .body(yo_tests::copies(&[1], &yo_tests::junk(0)))
        .inside()
        .unwrap();
    assert_eq!(probe.status().as_u16(), 507);
    hub.stop();
    let _ = std::fs::remove_dir_all(&dir);
}
