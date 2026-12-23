use oy_hub::{config::Config, Hub};
use oyip::net::api::Push;
use std::{net::SocketAddr, sync::Arc};
use yo_core::SendYo;
use yo_core::{media, Client, Content, Event, Response, Transport};
use yo_tests::{Http, TestHub};

fn config() -> Config {
    {
        let mut c = Config { ..Config::for_tests() };
        c.yo_mut().add_devices = true;
        c
    }
}

fn exercise(http: Arc<dyn Transport>) {
    let register = |name, secret| Client::register_username(http.clone(), name, secret, None, Push::none()).unwrap();
    let mut a2 = register("First", None);
    let mut b = register("Second", None);
    let yos =
        |events: &[Event]| events.iter().filter(|e| matches!(e, Event::Message { content: Content::Yo, .. })).count();
    let added = |events: &[Event]| events.iter().filter(|e| matches!(e, Event::DeviceAdded { .. })).count();
    b.send_yo(a2.user_id()).unwrap();
    assert_eq!(yos(&a2.sync(0).unwrap()), 1);
    a2.accept(b.user_id()).unwrap();
    a2.maintenance().unwrap();

    // A1 joins the account: A2, there before it, is trusted at once; A1's first word (a storage hint) tells A2 of
    // the new device.
    let mut a1 = register("First", Some(a2.account_secret()));
    assert_eq!(a1.user_id(), a2.user_id());
    assert_eq!(a1.saved().state.siblings.len(), 1);
    assert!(a1.saved().state.siblings_retired.is_empty());
    a1.maintenance().unwrap();
    let events = a2.sync(0).unwrap();
    assert_eq!(added(&events), 1, "{events:?}");
    assert_eq!(a2.saved().state.siblings.len(), 1);
    assert!(a2.saved().state.siblings_retired.is_empty());

    // B has only the first slot. Its next delivery sees a signed 409 and opens the added session; each device gets
    // its own copy.
    b.send_yo(a2.user_id()).unwrap();
    assert_eq!(b.sessions_with(a2.user_id()).len(), 2);
    for a in [&mut a1, &mut a2] {
        assert_eq!(yos(&a.sync(0).unwrap()), 1);
        assert_eq!(yos(&a.sync(0).unwrap()), 0);
    }
    // What A2 sends goes to B, and to A1 as a sent transcript: A1's thread shows it as sent.
    a2.send_yo(b.user_id()).unwrap();
    assert_eq!(yos(&b.sync(0).unwrap()), 1);
    let sent = a1.sync(0).unwrap();
    assert!(matches!(&sent[..], [Event::Sent { user, content: Content::Yo, .. }] if user == b.user_id()), "{sent:?}");
    assert_eq!(yos(&sent), 0);

    // A2 shows B's thread: A1 lets its notifications of it go, through B's Yo (its sent time, not a clock).
    let through = a2.saved().state.last_in[b.user_id()];
    assert_eq!((a1.unread(), a2.unread()), (1, 2), "B's Yos counted where they came (A1 joined after the first)");
    a2.mark_seen(&[b.user_id().to_owned()]).unwrap();
    assert_eq!(a2.unread(), 0, "shown here: off this badge");
    a2.mark_seen(&[b.user_id().to_owned()]).unwrap();
    assert!(a2.sync(0).unwrap().is_empty(), "never back to the sending device");
    assert!(a1.sync(0).unwrap().is_empty());
    assert_eq!(a1.take_seen().unwrap(), [(b.user_id().to_owned(), through)]);
    assert!(a1.take_seen().unwrap().is_empty());
    assert_eq!(a1.unread(), 0, "shown on A2: off A1's badge too");

    // A storage change: read on A1 once its inbox is.
    a2.set_app_icon(Some("test".into())).unwrap();
    a2.write_storage().unwrap();
    a2.maintenance().unwrap();
    assert!(a1.sync(0).unwrap().is_empty());
    a1.maintenance().unwrap();
    assert_eq!(a1.app_icon().as_deref(), Some("test"));

    let mut c = register("Third", None);
    let (group, _) = b.create_group("Group", &[a1.user_id().to_owned(), c.user_id().to_owned()]).unwrap();
    for peer in [&mut a1, &mut a2, &mut c] {
        peer.sync(0).unwrap();
    }
    b.send_group(&group, Content::Yo).unwrap();
    let (photo, ciphertext) = media::seal(b"photo", 1, 1).unwrap();
    let (fetches, _) = b.open_group(&group).unwrap();
    assert_eq!(fetches, 3);
    b.upload(&photo, fetches).unwrap().send(&ciphertext).unwrap();
    b.send_group(&group, Content::Photo(photo.clone())).unwrap();
    for peer in [&mut a1, &mut a2, &mut c] {
        let events = peer.sync(0).unwrap();
        let contents: Vec<_> = events
            .into_iter()
            .filter_map(|e| match e {
                Event::GroupMessage { group: id, content, .. } if id == group => Some(content),
                _ => None,
            })
            .collect();
        assert_eq!(contents, [Content::Yo, Content::Photo(photo.clone())]);
        assert_eq!(media::fetch_open(&*http, &photo).unwrap().unwrap(), b"photo");
        media::ack(&*http, &photo.id).unwrap();
    }
    assert!(media::fetch(&*http, &photo).unwrap().is_none());
    a1.accept_group(&group).unwrap();
    a1.send_group(&group, Content::Yo).unwrap();
    assert!(!a2.sync(0).unwrap().iter().any(|e| matches!(e, Event::GroupMessage { .. })));
    assert_eq!(yos(&b.sync(0).unwrap()), 0);

    // A3 joins: told on A1 and A2 once it writes. (A roster is asked at most
    // once a minute a user, and A2 asked for A1's: a minute on.)
    let mut a3 = register("First", Some(a1.account_secret()));
    a3.maintenance().unwrap();
    for a in [&mut a1, &mut a2] {
        a.set_clock(Arc::new(|| oy_hub::now_ms() + 2 * 60 * 1000));
        let events = a.sync(0).unwrap();
        assert_eq!(added(&events), 1, "{events:?}");
        assert_eq!(a.saved().state.siblings.len(), 2);
        assert!(a.saved().state.siblings_retired.is_empty());
    }
    // A3 restored the account's storage (its groups); no message of A1's reached it.
    let left = a3.sync(0).unwrap();
    assert!(!left.iter().any(|e| matches!(e, Event::Message { .. } | Event::GroupMessage { .. })), "{left:?}");

    // A1 lists the account's devices and removes A3: A3 gets 410 (Replaced) and forgets.
    let devices = a1.own_devices().unwrap();
    assert_eq!(devices.len(), 3);
    let number = a3.saved().state.device_number;
    assert!(devices.iter().any(|d| d.number == number && d.last_seen_at > 0));
    assert_eq!(a1.remove_device(a1.saved().state.device_number), Err(yo_core::Error::Refused(400)));
    a1.remove_device(number).unwrap();
    assert_eq!(a1.remove_device(number), Err(yo_core::Error::Refused(404)));
    assert_eq!(a1.own_devices().unwrap().len(), 2);
    assert_eq!(a3.sync(0), Err(yo_core::Error::Replaced));
}

#[test]
fn siblings_over_http() {
    let hub = TestHub::start_with(config(), "127.0.0.1:0");
    exercise(Http::new(hub.url()));
}

/// The same requests, inside OHTTP too, against the hub's service directly, including its real database writer.
#[test]
fn siblings_at_the_hub_router() {
    use axum::{
        body::{to_bytes, Body},
        extract::ConnectInfo,
        http::Request,
    };
    use tower::ServiceExt;
    struct Local(axum::Router, tokio::runtime::Runtime);
    impl Transport for Local {
        fn request(
            &self,
            method: &str,
            path: &str,
            headers: &[(String, String)],
            bytes: &[u8],
        ) -> Result<Response, String> {
            let mut request = Request::builder()
                .method(method)
                .uri(path)
                .extension(ConnectInfo(SocketAddr::from(([127, 0, 0, 1], 1))));
            for (name, value) in headers {
                request = request.header(name, value);
            }
            let request = request.header("content-length", bytes.len()).body(Body::from(bytes.to_vec())).unwrap();
            self.1.block_on(async {
                let response = self.0.clone().oneshot(request).await.unwrap();
                Ok(Response {
                    status: response.status().as_u16(),
                    body: to_bytes(response.into_body(), usize::MAX).await.unwrap().to_vec(),
                })
            })
        }
    }
    let hub = Hub::new(config(), Arc::new(oy_hub::push::Recorder::default())).unwrap();
    let runtime = tokio::runtime::Builder::new_multi_thread().worker_threads(2).enable_all().build().unwrap();
    let local = Arc::new(Local(hub.router(), runtime));
    exercise(Arc::new(yo_core::ohttp::Ohttp::new(local.clone(), local, vec![yo_tests::ohttp_config()])));
}

/// Sent transcripts reach every own device the roster lists, also one linked after the sender and one that has not
/// written to it yet (spec 2.5): a device linked later is told to the app, not held.
#[test]
fn transcripts_reach_every_own_device() {
    let hub = TestHub::start_with(config(), "127.0.0.1:0");
    let http = Http::new(hub.url());
    let register = |name, secret| Client::register_username(http.clone(), name, secret, None, Push::none()).unwrap();
    let sent_to = |events: &[Event], to: &str| {
        events.iter().filter(|e| matches!(e, Event::Sent { user, content: Content::Yo, .. } if user == to)).count()
    };
    let mut a = register("First", None);
    let mut c = register("Second", None);
    c.send_yo(a.user_id()).unwrap();
    a.sync(0).unwrap();
    a.accept(c.user_id()).unwrap();
    a.send_yo(c.user_id()).unwrap();
    c.sync(0).unwrap();
    let to = c.user_id().to_owned();

    // (a) B is linked: its first send shows on A as sent.
    let mut b = register("First", Some(a.account_secret()));
    b.sync(0).unwrap();
    b.send_yo(&to).unwrap();
    let events = a.sync(0).unwrap();
    assert_eq!(sent_to(&events, &to), 1, "{events:?}");

    // (b) D is linked and its first word (the storage hint) is lost: once A's roster lists it, A's send reaches it.
    let mut d = register("First", Some(a.account_secret()));
    let mut saved = d.saved();
    saved.state.outbox.clear();
    d.reload(&saved).unwrap();
    d.sync(0).unwrap();
    a.set_clock(Arc::new(|| oy_hub::now_ms() + 25 * 3600 * 1000));
    a.sync(0).unwrap();
    assert_eq!(a.saved().state.siblings.len(), 2);
    a.send_yo(&to).unwrap();
    let events = d.sync(0).unwrap();
    assert_eq!(sent_to(&events, &to), 1, "{events:?}");

    // (c) B and D both joined after A: transcripts go between them both ways.
    for x in [&mut b, &mut d] {
        x.set_clock(Arc::new(|| oy_hub::now_ms() + 25 * 3600 * 1000));
        x.sync(0).unwrap();
        assert_eq!(x.saved().state.siblings.len(), 2);
    }
    b.send_yo(&to).unwrap();
    let events = d.sync(0).unwrap();
    assert_eq!(sent_to(&events, &to), 1, "{events:?}");
    d.send_yo(&to).unwrap();
    let events = b.sync(0).unwrap();
    assert_eq!(sent_to(&events, &to), 1, "{events:?}");
    for x in [&mut a, &mut b, &mut d] {
        x.sync(0).unwrap();
    }
    a.send_yo(&to).unwrap();
    for x in [&mut b, &mut d] {
        let events = x.sync(0).unwrap();
        assert_eq!(sent_to(&events, &to), 1, "{events:?}");
    }
}

/// OyIP 3.2 (sent transcripts): a Yo to a contact found by name carries the name, sealed, in its transcript, so the
/// account's other device, which does not know the contact yet, shows it by that name once the storage brings it,
/// without looking the contact up.
#[test]
fn a_transcript_names_a_contact_the_other_device_does_not_know_yet() {
    transcript_names_a_contact(true);
}

/// The same where the other device made the account's profile key, linked before the first one ran: C is a stranger
/// still, so it does not look C up to tell it the key.
#[test]
fn a_transcript_names_a_contact_to_the_device_that_made_the_profile_key() {
    transcript_names_a_contact(false);
}

fn transcript_names_a_contact(first_made_the_key: bool) {
    let hub = TestHub::start_with(config(), "127.0.0.1:0");
    let n = yo_tests::random_u64() % 1_000_000_000;
    let (an, cn) = (yo_tests::username(n), yo_tests::username(n + 1));
    let mut a1 = yo_tests::register(Http::new(hub.url()), &an, None);
    // The first phone made the account's profile key, as one that ran before another is linked; else the other one does.
    if first_made_the_key {
        a1.maintenance().unwrap();
    }
    let h2 = Http::new(hub.url());
    let mut a2 = yo_tests::new_phone(h2.clone(), &an, &a1);
    a2.maintenance().unwrap();
    a1.sync(0).unwrap();
    assert_eq!(a1.saved().state.siblings.len(), 1);
    let mut c = yo_tests::register(Http::new(hub.url()), &cn, None);
    let user = c.user_id().to_owned();
    a2.sync(0).unwrap();
    h2.sent.lock().unwrap().clear();

    // A1 finds C by name and sends a Yo: C gets it, A2 a transcript for a contact it does not know, and the storage
    // (A1 keeps C as a friend) changed.
    a1.send_yo(&cn).unwrap();
    a1.write_storage().unwrap();
    assert_eq!(c.sync(0).unwrap().iter().filter(|e| matches!(e, Event::Message { .. })).count(), 1);
    assert!(a2.contacts().iter().all(|contact| contact.user != user));
    // A2 takes the transcript (no thread made of it: C is not known yet), and after the inbox reads the storage,
    // which brings C: named, and nothing asked of the hub about C.
    let events = a2.sync(0).unwrap();
    assert!(!events.iter().any(|e| matches!(e, Event::Sent { .. })), "{events:?}");
    a2.after_sync().unwrap();
    assert!(a2.friends().iter().any(|f| f.user == user), "the storage brought C");
    let contact = a2.contacts().into_iter().find(|contact| contact.user == user).expect("C");
    assert_eq!(contact.handles, [cn]);
    let id = oyip::net::handle::Handle::user(&<[u8; 16]>::try_from(hex(&user)).unwrap());
    let asked = h2
        .sent
        .lock()
        .unwrap()
        .iter()
        .filter(|(m, p, body)| m == "POST" && p == oyip::net::api::LOOKUP && contains(body, id.value.as_slice()))
        .count();
    assert_eq!(asked, 0, "no lookup of C by its user id");
    // Nor anything sent to C: its request is A1's Yo, once.
    let path = oyip::net::api::deliver_path(&yo_tests::user_id(&user));
    assert_eq!(h2.sent.lock().unwrap().iter().filter(|(_, p, _)| *p == path).count(), 0, "nothing to C");
    assert!(c.sync(0).unwrap().iter().all(|e| !matches!(e, Event::Message { .. })), "the Yo once");
}

fn hex(text: &str) -> Vec<u8> {
    (0..text.len()).step_by(2).map(|i| u8::from_str_radix(&text[i..i + 2], 16).unwrap()).collect()
}

fn contains(haystack: &[u8], needle: &[u8]) -> bool {
    haystack.windows(needle.len()).any(|w| w == needle)
}

/// Spec 3.1, 3.2: a Yo to a contact by its pinned name asks the hub nothing; a device the contact added since comes
/// back as `409 Devices`, is looked up and gets the Yo; a name no contact has is looked up.
#[test]
fn a_known_contact_gets_a_yo_without_a_lookup() {
    let hub = TestHub::start_with(config(), "127.0.0.1:0");
    let n = yo_tests::random_u64() % 1_000_000_000;
    let (an, bn, cn) = (yo_tests::username(n), yo_tests::username(n + 1), yo_tests::username(n + 2));
    let ha = Http::new(hub.url());
    let mut a = yo_tests::register(ha.clone(), &an, None);
    let mut b = yo_tests::register(Http::new(hub.url()), &bn, None);
    yo_tests::register(Http::new(hub.url()), &cn, None);
    let lookups = || {
        let mut sent = ha.sent.lock().unwrap();
        let n = sent.iter().filter(|(m, p, _)| m == "POST" && p == oyip::net::api::LOOKUP).count();
        sent.clear();
        n
    };
    let yos =
        |events: &[Event]| events.iter().filter(|e| matches!(e, Event::Message { content: Content::Yo, .. })).count();
    a.send_yo(&bn).unwrap();
    assert!(lookups() > 0, "first contact: looked up");
    assert_eq!(yos(&b.sync(0).unwrap()), 1);
    b.accept(a.user_id()).unwrap();
    b.send_yo(&an).unwrap();
    a.sync(0).unwrap();
    lookups();
    for typed in [bn.clone(), bn.to_lowercase()] {
        a.send_yo(&typed).unwrap();
        assert_eq!(lookups(), 0, "known contact {typed}: no lookup");
    }
    assert_eq!(yos(&b.sync(0).unwrap()), 2);

    // B's new device: the delivery's 409 Devices, one lookup for its bundle, and the Yo reaches both.
    let mut b2 = yo_tests::new_phone(Http::new(hub.url()), &bn, &b);
    b2.sync(0).unwrap();
    a.send_yo(&bn).unwrap();
    assert_eq!(lookups(), 1, "409 Devices: the bundle of the new device");
    assert_eq!(yos(&b2.sync(0).unwrap()), 1);
    assert_eq!(yos(&b.sync(0).unwrap()), 1);
    a.send_yo(&bn).unwrap();
    assert_eq!(lookups(), 0, "the new device known now");

    // A name no contact has: asked of the hub.
    a.send_yo(&cn).unwrap();
    assert!(lookups() > 0, "unknown name: looked up");
}
