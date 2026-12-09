//! The nearest node's relay (OyIP §4.1 Relay) end to end against a hub: an answer lost behind the relay (the hub took
//! the request, the phone never heard: no answer, or a `522` after the node had it) never makes a second Yo, never
//! loses a link's bundle to a retry, never uploads a photo twice. Only what is safe twice goes once more.

use std::sync::{Arc, Mutex};
use yo_core::media;
use yo_core::ohttp::Ohttp;
use yo_core::relay::{Relay, Relayed, HEADER_HOST};
use yo_core::SendYo;
use yo_core::{Client, Content, Event, Push, Response, Transport};
use yo_tests::{ohttp_config, random_u64, username, Http, TestHub};

/// How the edge loses the answer of the next request to the relay whose path starts with a prefix, once the hub took
/// it: no answer at all (the connection cut), or a status of the proxy's (a `522` after the node had it).
#[derive(Clone, Copy)]
enum Lost {
    NoAnswer,
    Status(u16),
}

/// The proxy in front of the hub: every answer names the relay `hub-2.hub.example`; a request to the relay
/// (`HEADER_HOST`) goes to the hub all the same, and its answer may be lost (`lose`).
struct Edge {
    hub: Arc<Http>,
    lose: Mutex<Option<(Lost, &'static str)>>,
    sent: Mutex<Vec<(String, String, bool, bool)>>,
}

impl Edge {
    fn new(hub: &TestHub) -> Arc<Edge> {
        Arc::new(Edge { hub: Http::unrecorded(hub.url()), lose: Mutex::default(), sent: Mutex::default() })
    }

    fn lose(&self, how: Lost, prefix: &'static str) {
        *self.lose.lock().unwrap() = Some((how, prefix));
    }

    /// (method, path, to the relay, its answer lost) of each request since the last call.
    fn sent(&self) -> Vec<(String, String, bool, bool)> {
        std::mem::take(&mut self.sent.lock().unwrap())
    }
}

impl Transport for Edge {
    fn request(&self, method: &str, path: &str, headers: &[(String, String)], body: &[u8]) -> Result<Response, String> {
        self.request_headers(method, path, headers, body).map(|(r, _)| r)
    }

    fn request_headers(
        &self,
        method: &str,
        path: &str,
        headers: &[(String, String)],
        body: &[u8],
    ) -> Result<(Response, Vec<(String, String)>), String> {
        let to_relay = headers.iter().any(|(n, _)| n == HEADER_HOST);
        let headers: Vec<_> = headers.iter().filter(|(n, _)| n != HEADER_HOST).cloned().collect();
        // The hub takes it either way.
        let answer = self.hub.request(method, path, &headers, body);
        let lost = {
            let mut lose = self.lose.lock().unwrap();
            match *lose {
                Some((how, prefix)) if to_relay && path.starts_with(prefix) => lose.take().map(|_| how),
                _ => None,
            }
        };
        self.sent.lock().unwrap().push((method.to_owned(), path.to_owned(), to_relay, lost.is_some()));
        let named = vec![("oy-relay".to_owned(), "hub-2.hub.example".to_owned())];
        match lost {
            Some(Lost::NoAnswer) => Err("timed out".into()),
            Some(Lost::Status(status)) => Ok((Response { status, body: Vec::new() }, named)),
            None => Ok((answer?, named)),
        }
    }
}

struct Phone {
    client: Client,
    signed: Arc<Edge>,
    anonymous: Arc<Edge>,
}

impl Phone {
    fn lose(&self, how: Lost, prefix: &'static str) {
        self.signed.lose(how, prefix);
        self.anonymous.lose(how, prefix);
    }

    fn sent(&self) -> Vec<(String, String, bool, bool)> {
        self.signed.sent().into_iter().chain(self.anonymous.sent()).collect()
    }
}

fn phone(hub: &TestHub, name: &str) -> Phone {
    let relay = Arc::new(Relay::new("https://hub.hub.example", None));
    let (signed, anonymous) = (Edge::new(hub), Edge::new(hub));
    let line = |edge: &Arc<Edge>| -> Arc<dyn Transport> { Arc::new(Relayed::new(edge.clone(), relay.clone())) };
    let transport = Arc::new(Ohttp::new(line(&signed), line(&anonymous), vec![ohttp_config()]));
    let mut client = Client::register_username(transport, name, None, None, Push::none()).unwrap();
    client.set_hub_keys(vec![yo_tests::hub_key()]);
    client.set_trust_roots(vec![yo_tests::trust_root()]);
    Phone { client, signed, anonymous }
}

fn count(events: &[Event], photo: bool) -> usize {
    let wanted = |c: &Content| if photo { matches!(c, Content::Photo(_)) } else { matches!(c, Content::Yo) };
    events.iter().filter(|e| matches!(e, Event::Message { content, .. } if wanted(content))).count()
}

/// Two phones that know each other, both on the relay; nothing sent noted.
fn pair(hub: &TestHub) -> (Phone, Phone, String) {
    let n = random_u64() % 1_000_000_000;
    let (na, nb) = (username(n), username(n + 1));
    let mut a = phone(hub, &na);
    let mut b = phone(hub, &nb);
    a.client.send_yo(&nb).unwrap();
    assert_eq!(count(&b.client.sync(0).unwrap(), false), 1);
    b.client.send_yo(&na).unwrap();
    a.client.sync(0).unwrap();
    for _ in 0..2 {
        a.client.after_sync().unwrap();
        b.client.sync(0).unwrap();
        b.client.after_sync().unwrap();
        a.client.sync(0).unwrap();
    }
    a.sent();
    b.sent();
    (a, b, nb)
}

/// Both go on as apps do, a few rounds: whatever they keep to send goes, whatever is there arrives.
fn settle(a: &mut Phone, b: &mut Phone, photo: bool) -> usize {
    let mut got = 0;
    for _ in 0..3 {
        let _ = a.client.sync(0);
        let _ = a.client.after_sync();
        got += count(&b.client.sync(0).unwrap(), photo);
        let _ = b.client.after_sync();
    }
    got
}

#[test]
fn a_yo_whose_answer_is_lost_behind_the_relay_arrives_exactly_once() {
    for how in [Lost::NoAnswer, Lost::Status(522)] {
        let hub = TestHub::start();
        let (mut a, mut b, nb) = pair(&hub);
        // The hub takes A's Yo through the relay; the answer never reaches A.
        a.lose(how, "/v1/ohttp");
        let _ = a.client.send_yo(&nb);
        let sent = a.sent();
        assert_eq!(sent.iter().filter(|s| s.3).count(), 1, "{sent:?}");
        assert!(sent.iter().all(|s| s.2), "the delivery was not sent again, to the shared host or anywhere: {sent:?}");
        // B's fetch: its answer lost too; a fetch is safe twice, so once more to the shared host.
        b.lose(how, "/v1/ohttp");
        let mut got = count(&b.client.sync(0).unwrap_or_default(), false);
        let sent = b.sent();
        assert!(sent.iter().any(|s| s.3) && sent.iter().any(|s| !s.2), "lost, then the shared host: {sent:?}");
        got += settle(&mut a, &mut b, false);
        assert_eq!(got, 1, "the Yo whose answer was lost: exactly one");
    }
}

#[test]
fn a_link_bundles_take_whose_answer_is_lost_is_never_sent_again() {
    let hub = TestHub::start();
    let (a, _, _) = pair(&hub);
    // `GET /v1/link/ID` hands its bundle out once: its answer lost, the relay layer does not ask again (a second ask
    // would find it gone). Asked here for a link that is not there: what counts is what goes out.
    a.lose(Lost::NoAnswer, "/v1/ohttp");
    let transport = a.client.transport();
    assert!(transport.request("GET", "/v1/link/AAAAAAAAAAAAAAAAAAAAAA", &[], &[]).is_err());
    let sent = a.sent();
    assert_eq!(sent.len(), 1, "once, to the relay, its answer lost: {sent:?}");
    assert!(sent[0].2 && sent[0].3);
}

#[test]
fn a_photo_whose_upload_answer_is_lost_behind_the_relay_is_stored_and_arrives_once() {
    for how in [Lost::NoAnswer, Lost::Status(522)] {
        let hub = TestHub::start();
        let (mut a, mut b, nb) = pair(&hub);
        let photo = b"a JPEG".repeat(5000);
        let (sealed_media, sealed) = media::seal(&photo, 10, 10).unwrap();
        let fetches = a.client.media_fetches(&nb).unwrap();
        // The hub stores the upload by ticket; its answer never reaches A: not sent again by the relay layer.
        a.lose(how, oyip::net::api::TICKETS);
        assert!(a.client.upload(&sealed_media, fetches).unwrap().send(&sealed).is_err());
        let sent = a.sent();
        let puts: Vec<_> = sent.iter().filter(|s| s.0 == "PUT" && s.1.starts_with(oyip::net::api::TICKETS)).collect();
        assert_eq!(puts.len(), 1, "one upload, its answer lost, none again: {sent:?}");
        // A's own retry (a new ticket, to the shared host now): the hub holds the blob, nothing stored twice.
        a.client.upload(&sealed_media, fetches).unwrap().send(&sealed).unwrap();
        a.client.send(&nb, Content::Photo(sealed_media.clone())).unwrap();
        let events = b.client.sync(0).unwrap();
        let got = events.iter().find_map(|e| match e {
            Event::Message { content: Content::Photo(m), .. } => Some(m.clone()),
            _ => None,
        });
        let transport = b.client.transport();
        assert_eq!(media::fetch_open(transport.as_ref(), &got.unwrap()).unwrap().unwrap(), photo);
        assert_eq!(count(&events, true) + settle(&mut a, &mut b, true), 1, "one photo Yo");
    }
}
