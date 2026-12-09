//! The nearest node's relay (OyIP §4.1 Relay) end to end against a hub: an answer lost on the way back from the relay
//! (the hub took the request, the phone never heard) never makes a second Yo. A delivery is not sent again by the
//! relay layer; a fetch, safe twice, is, and its Yo comes once.

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use yo_core::ohttp::Ohttp;
use yo_core::relay::{Relay, Relayed, HEADER_HOST};
use yo_core::SendYo;
use yo_core::{Client, Content, Event, Push, Response, Transport};
use yo_tests::{ohttp_config, random_u64, username, Http, TestHub};

/// The proxy in front of the hub: every answer names the relay `hub-2.hub.example`; a request to the relay
/// (`HEADER_HOST`) goes to the hub, and with `drop` armed its answer is lost (the phone gets a timeout).
struct Edge {
    hub: Arc<Http>,
    drop: AtomicBool,
    sent: Mutex<Vec<(String, bool, bool)>>,
}

impl Edge {
    fn new(hub: &TestHub) -> Arc<Edge> {
        Arc::new(Edge { hub: Http::unrecorded(hub.url()), drop: AtomicBool::new(false), sent: Mutex::default() })
    }

    /// (path, to the relay, its answer lost) of each request since the last call.
    fn sent(&self) -> Vec<(String, bool, bool)> {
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
        let answer = self.hub.request(method, path, &headers, body);
        let lost = to_relay && self.drop.swap(false, Ordering::SeqCst);
        self.sent.lock().unwrap().push((path.to_owned(), to_relay, lost));
        if lost {
            return Err("timed out".into());
        }
        Ok((answer?, vec![("oy-relay".to_owned(), "hub-2.hub.example".to_owned())]))
    }
}

struct Phone {
    client: Client,
    signed: Arc<Edge>,
    anonymous: Arc<Edge>,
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

fn yos(events: &[Event]) -> usize {
    events.iter().filter(|e| matches!(e, Event::Message { content: Content::Yo, .. })).count()
}

#[test]
fn an_answer_lost_behind_the_relay_never_makes_a_second_yo() {
    let hub = TestHub::start();
    let n = random_u64() % 1_000_000_000;
    let (na, nb) = (username(n), username(n + 1));
    let mut a = phone(&hub, &na);
    let mut b = phone(&hub, &nb);
    // The first Yo learns the relay on both phones; from here on OHTTP goes there.
    a.client.send_yo(&nb).unwrap();
    assert_eq!(yos(&b.client.sync(0).unwrap()), 1);
    a.client.sync(0).unwrap();
    // Each takes in the other's profile key and a sender certificate.
    for _ in 0..2 {
        a.client.after_sync().unwrap();
        b.client.sync(0).unwrap();
        b.client.after_sync().unwrap();
        a.client.sync(0).unwrap();
    }
    for edge in [&a.signed, &a.anonymous, &b.signed, &b.anonymous] {
        edge.sent();
    }

    // A's next Yo: the hub takes it through the relay, its answer is lost. Not sent again (it may have been taken).
    // One request carries the Yo (sealed on the anonymous line, or identified on the signed one): its answer lost.
    a.anonymous.drop.store(true, Ordering::SeqCst);
    a.signed.drop.store(true, Ordering::SeqCst);
    let _ = a.client.send_yo(&nb);
    let sent: Vec<_> = a.anonymous.sent().into_iter().chain(a.signed.sent()).collect();
    let lost: Vec<_> = sent.iter().filter(|(_, _, lost)| *lost).collect();
    assert_eq!(lost.len(), 1, "{sent:?}");
    assert!(
        !sent.iter().any(|(path, to_relay, _)| path == "/v1/ohttp" && !to_relay),
        "the delivery whose answer was lost never went again, to the shared host or anywhere: {sent:?}"
    );

    // B's fetch: its answer lost behind the relay too; a fetch is safe twice: once more to the shared host.
    b.signed.drop.store(true, Ordering::SeqCst);
    let mut got = yos(&b.client.sync(0).unwrap_or_default());
    let sent = b.signed.sent();
    assert!(sent.iter().any(|(_, _, lost)| *lost), "{sent:?}");
    assert!(sent.iter().any(|(_, to_relay, _)| !to_relay), "sent once more, to the shared host: {sent:?}");
    // A goes on as an app does (its own work after a sync, whatever it keeps to send).
    for _ in 0..2 {
        let _ = a.client.sync(0);
        let _ = a.client.after_sync();
    }
    // However often B looks now: the Yo the hub took once is there once.
    for _ in 0..3 {
        got += yos(&b.client.sync(0).unwrap());
    }
    assert_eq!(got, 1, "the Yo whose answer was lost: one, never two");
}
