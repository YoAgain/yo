//! Oblivious HTTP end to end (spec 4.1): the main flows with every request wrapped, media by tickets, each line its
//! own connection; what the proxy sees is a bucket, and a delivery of one Yo fills the smallest bucket with small envelopes.

use oyip::net::{api, limits};
use std::sync::{Arc, Mutex};
use yo_core::media;
use yo_core::ohttp::Ohttp;
use yo_core::SendYo;
use yo_core::{Client, Content, Event, Push, Response, Transport};
use yo_tests::{ohttp_config, random_u64, username, Http, TestHub};

/// A line that notes what goes out on it: path and size.
struct Seen(Arc<Http>, Mutex<Vec<(String, String, usize, usize)>>);

impl Transport for Seen {
    fn request(&self, method: &str, path: &str, headers: &[(String, String)], body: &[u8]) -> Result<Response, String> {
        let response = self.0.request(method, path, headers, body)?;
        self.1.lock().unwrap().push((method.into(), path.into(), body.len(), response.body.len()));
        Ok(response)
    }
}

struct Phone {
    client: Client,
    signed: Arc<Seen>,
    anonymous: Arc<Seen>,
}

fn phone(hub: &TestHub, name: &str) -> Phone {
    let line = || Arc::new(Seen(Http::unrecorded(hub.url()), Mutex::default()));
    let (signed, anonymous) = (line(), line());
    let transport = Arc::new(Ohttp::new(signed.clone(), anonymous.clone(), vec![ohttp_config()]));
    let mut client = Client::register_username(transport, name, None, None, Push::none()).unwrap();
    client.set_trust_roots(vec![yo_tests::trust_root()]);
    client.set_small_envelopes(true);
    Phone { client, signed, anonymous }
}

fn everything(p: &Phone) -> Vec<(String, String, usize, usize)> {
    let mut all = p.signed.1.lock().unwrap().clone();
    all.extend(p.anonymous.1.lock().unwrap().iter().cloned());
    all
}

#[test]
fn yos_lookups_and_media_go_wrapped_and_padded() {
    let hub = TestHub::start();
    let n = random_u64() % 1_000_000_000;
    let (na, nb) = (username(n), username(n + 1));
    let mut a = phone(&hub, &na);
    let mut b = phone(&hub, &nb);
    a.client.send_yo(&nb).unwrap();
    b.client.sync(0).unwrap();
    b.client.send_yo(&na).unwrap();
    a.client.sync(0).unwrap();
    // Each takes in the other's profile key and a sender certificate: from here on deliveries are sealed.
    for _ in 0..2 {
        a.client.after_sync().unwrap();
        b.client.sync(0).unwrap();
        b.client.after_sync().unwrap();
        a.client.sync(0).unwrap();
    }
    // An established session: one Yo, one device.
    a.signed.1.lock().unwrap().clear();
    a.anonymous.1.lock().unwrap().clear();
    a.client.send_yo(&nb).unwrap();
    let delivered: Vec<_> = a.anonymous.1.lock().unwrap().clone();
    assert_eq!(delivered.len(), 1, "{delivered:?}");
    assert_eq!(delivered[0].2, limits::OHTTP_PQ_REQUEST_BUCKETS[0], "a one-device Yo fills the smallest ML-KEM bucket");
    let events = b.client.sync(0).unwrap();
    assert!(events.iter().any(|e| matches!(e, Event::Message { content: Content::Yo, .. })), "{events:?}");

    // A photo: a ticket inside, the transfer outside.
    let photo = b"a JPEG".repeat(5000);
    let (sealed_media, sealed) = media::seal(&photo, 10, 10).unwrap();
    let fetches = a.client.media_fetches(&nb).unwrap();
    a.client.upload(&sealed_media, fetches).unwrap().send(&sealed).unwrap();
    a.client.send(&nb, Content::Photo(sealed_media.clone())).unwrap();
    let events = b.client.sync(0).unwrap();
    let got = events.iter().find_map(|e| match e {
        Event::Message { content: Content::Photo(m), .. } => Some(m.clone()),
        _ => None,
    });
    let transport = b.client.transport();
    assert_eq!(media::fetch_open(transport.as_ref(), &got.unwrap()).unwrap().unwrap(), photo);
    media::ack(transport.as_ref(), &sealed_media.id).unwrap();

    // What the proxy saw: only `/v1/ohttp` in buckets, and ticket transfers.
    for p in [&a, &b] {
        for (method, path, sent, answered) in everything(p) {
            if path.starts_with(api::TICKETS) {
                continue;
            }
            assert_eq!((method.as_str(), path.as_str()), ("POST", api::OHTTP));
            assert!(limits::OHTTP_PQ_REQUEST_BUCKETS.contains(&sent), "{sent}");
            assert!(limits::OHTTP_BUCKETS.contains(&answered), "{answered}");
        }
    }
    // Sealed deliveries never on the signed line, inbox fetches never on the anonymous one.
    assert!(a.anonymous.1.lock().unwrap().iter().any(|(_, path, ..)| path == api::OHTTP));
    assert_eq!(a.client.dropped() + b.client.dropped(), 0);
}

/// The hub's clock (or the phone's) more than the OHTTP window off (Oy#2): a Yo wrapped then was refused for good and
/// dropped while the app said "sent". Now the hub tells its time, the Yo goes again dated by it: each one arrives,
/// with the clock ahead, behind and right again, nothing dropped.
#[test]
fn a_yo_while_the_clocks_are_minutes_apart_arrives() {
    let hub = TestHub::start();
    let n = random_u64() % 1_000_000_000;
    let (na, nb) = (username(n), username(n + 1));
    let mut a = phone(&hub, &na);
    let mut b = phone(&hub, &nb);
    a.client.send_yo(&nb).unwrap();
    b.client.sync(0).unwrap();
    let off = limits::OHTTP_SKEW_MS as i64 + 60_000;
    for shift in [off, -off, 0] {
        hub.hub.shift_clock(shift);
        a.client.send_yo(&nb).unwrap();
        assert_eq!((a.client.dropped(), a.client.waiting()), (0, 0), "{shift}: {:?}", a.client.drop_reasons());
        let events = b.client.sync(0).unwrap();
        assert!(events.iter().any(|e| matches!(e, Event::Message { content: Content::Yo, .. })), "{shift}: {events:?}");
    }
}

/// Help (messages, the thread, read, a user reported, crash and error reports) as the apps send it: every route inside
/// OHTTP on the anonymous line, in buckets, a full crash report too; the hub's own refusals come back as they are.
#[test]
fn every_help_route_goes_wrapped() {
    use yo_core::help::{self, Diagnostic};
    let hub = TestHub::start();
    let n = random_u64() % 1_000_000_000;
    let reported = phone(&hub, &username(n));
    let line = || Arc::new(Seen(Http::unrecorded(hub.url()), Mutex::default()));
    let (signed, anonymous) = (line(), line());
    let ohttp = Ohttp::new(signed.clone(), anonymous.clone(), vec![ohttp_config()]);
    let install = help::new_install_id();

    help::send_message(&ohttp, &install, "More colors, please", "1.1 (1)").unwrap();
    let thread = help::thread(&ohttp, &install).unwrap();
    assert_eq!(thread.messages.len(), 1);
    help::read(&ohttp, &install, thread.messages[0].id).unwrap();
    help::report(&ohttp, &install, yo_tests::user_id(reported.client.user_id()), api::REPORT_SPAM).unwrap();
    // As large as the hub takes a report (60 KiB), one byte more, and what is no report.
    let report = |own: &str, size: usize| {
        let head = format!(r#"{{"app":"ios/202612211700","os":"26.1","model":"iPhone17,1",{own},"details":""#);
        format!("{head}{}\"}}", "x".repeat(size - head.len() - 2)).into_bytes()
    };
    for (kind, own) in [
        (Diagnostic::Crash, r#""exception":"E","frames":"YoApp +0x1","termination":"t""#),
        (Diagnostic::Error, r#""domain":"D","code":"C","place":"p""#),
    ] {
        for (body, status) in [(report(own, 60 * 1024), 204), (report(own, 60 * 1024 + 1), 413), (b"{}".to_vec(), 400)]
        {
            assert_eq!(help::send_diagnostic(&ohttp, &install, kind, &body), Ok(status), "{kind:?}");
        }
    }

    assert!(signed.1.lock().unwrap().is_empty(), "help names no account: never on the signed line");
    let seen = anonymous.1.lock().unwrap();
    assert_eq!(seen.len(), 10);
    for (method, path, sent, answered) in seen.iter() {
        assert_eq!((method.as_str(), path.as_str()), ("POST", api::OHTTP));
        assert!(limits::OHTTP_PQ_REQUEST_BUCKETS.contains(sent), "{sent}");
        assert!(limits::OHTTP_BUCKETS.contains(answered), "{answered}");
    }
}

/// OHTTP not working (a key the hub does not have, no way to it): help says "no answer", so the app keeps the report
/// and sends it later; nothing ever goes direct instead.
#[test]
fn help_never_falls_back_to_direct() {
    use yo_core::help::{self, Diagnostic};
    use yo_core::Error;
    /// Answers every request outside with one status (none: no answer), noting its path.
    struct Broken(Option<u16>, Mutex<Vec<String>>);
    impl Transport for Broken {
        fn request(&self, _: &str, path: &str, _: &[(String, String)], _: &[u8]) -> Result<Response, String> {
            self.1.lock().unwrap().push(path.to_owned());
            self.0.map(|status| Response { status, body: Vec::new() }).ok_or_else(|| "offline".to_owned())
        }
    }
    let install = help::new_install_id();
    let report = br#"{"app":"ios/1","os":"1","model":"m","domain":"HTTP","code":"422","place":"p"}"#;
    // 422: the hub has none of the pinned keys; 204 and 400 outside are not the hub's word (anyone may forge them).
    for outer in [None, Some(422), Some(204), Some(400), Some(426), Some(502)] {
        let line = Arc::new(Broken(outer, Mutex::default()));
        let ohttp = Ohttp::new(line.clone(), line.clone(), vec![ohttp_config()]);
        for kind in [Diagnostic::Crash, Diagnostic::Error] {
            let answer = help::send_diagnostic(&ohttp, &install, kind, report);
            assert!(matches!(answer, Err(Error::Network(_))), "{outer:?}: {answer:?}");
        }
        assert!(matches!(help::send_message(&ohttp, &install, "hi", "1"), Err(Error::Network(_))), "{outer:?}");
        assert!(line.1.lock().unwrap().iter().all(|path| path == api::OHTTP), "{outer:?}");
    }
}

/// Apps from before send help direct: the hub still takes it so.
#[test]
fn help_from_before_is_still_taken_direct() {
    let hub = TestHub::start();
    let client = reqwest::blocking::Client::new();
    let body = r#"{"app":"ios/1","os":"1","model":"m","domain":"D","code":"C","place":"p"}"#;
    let answer = client
        .post(format!("{}{}", hub.url(), api::HELP_ERROR))
        .header(api::HEADER_INSTALL, yo_core::help::new_install_id())
        .body(body)
        .send()
        .unwrap();
    assert_eq!(answer.status().as_u16(), 204);
}
