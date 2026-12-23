//! The nearest node's relay host (Oy spec 4.1 Relay) through `wire`: learned from the hub's answers, kept in the app's
//! file, used for OHTTP posts only, the shared host again once it fails, never for a direct request.
use super::*;

/// Answers every request outside with `status` and `Oy-Relay: named`; a request to the relay (`oy-relay-host`) with
/// `relay_status`. Records each request's path and relay hint.
struct Edge {
    seen: Mutex<Vec<(String, Option<String>)>>,
    status: u16,
    relay_status: u16,
    named: &'static str,
}

impl Edge {
    fn new(status: u16, relay_status: u16, named: &'static str) -> Arc<Edge> {
        Arc::new(Edge { seen: Mutex::default(), status, relay_status, named })
    }

    fn seen(&self) -> Vec<(String, Option<String>)> {
        std::mem::take(&mut self.seen.lock().unwrap())
    }
}

impl HttpTransport for Edge {
    fn request(&self, _: String, path: String, headers: Vec<Header>, _: Vec<u8>) -> HttpResult {
        let relay = headers.iter().find(|h| h.name == yo_core::relay::HEADER_HOST).map(|h| h.value.clone());
        let status = if relay.is_some() { self.relay_status } else { self.status };
        self.seen.lock().unwrap().push((path, relay));
        let headers = vec![Header { name: "Oy-Relay".into(), value: self.named.into() }];
        HttpResult { status, body: Vec::new(), error: None, headers }
    }

    fn opened(&self, _: String, _: String, _: u16) {}
}

#[test]
fn the_relay_is_learned_kept_and_used_for_wrapped_requests_only() {
    let _one = super::attestation_tests::HUB_TEST.lock().unwrap_or_else(PoisonError::into_inner);
    let dir = std::env::temp_dir().join(format!("yo-relay-test-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let store = dir.join("oy-relay");
    use_relay_store(store.to_string_lossy().into_owned());
    use_hub("https://dev.justyo.app".into(), false);
    let device = [("yo-device".to_owned(), "d".to_owned())];
    let to = |host: &str| Some(host.to_owned());

    // None known: the shared host; its answer names the relay, kept in the app's file.
    assert_eq!(connected_node(), None);
    let edge = Edge::new(200, 200, "hub-9.justyo.app");
    let _ = wire(edge.clone()).request("GET", "/v1/certificate", &device, &[]);
    assert_eq!(edge.seen(), [("/v1/ohttp".to_owned(), None)]);
    assert_eq!(std::fs::read_to_string(&store).unwrap().trim(), "dev.justyo.app hub-9.justyo.app");
    // Then wrapped requests go there, on both lines, by any client of the process.
    assert_eq!(connected_node(), Some(YoNode::Named { name: "hub-9".into() }));
    let _ = wire(edge.clone()).request("GET", "/v1/certificate", &device, &[]);
    let _ = wire(edge.clone()).request("POST", "/v1/inbox/abc", &[], &[1]);
    assert_eq!(edge.seen(), vec![("/v1/ohttp".to_owned(), to("hub-9.justyo.app")); 2]);

    // Kept across a launch: a new process's relay, from the file.
    *RELAY.lock().unwrap() = None;
    let _ = wire(edge.clone()).request("POST", "/v1/inbox/abc", &[], &[1]);
    assert_eq!(edge.seen(), [("/v1/ohttp".to_owned(), to("hub-9.justyo.app"))]);

    // The relay failing (a 5xx from the edge, its tunnel down): the same request once more to the shared host, and the
    // relay rests; the shared host's answer names it again, kept.
    let failing = Edge::new(200, 530, "hub-9.justyo.app");
    let _ = wire(failing.clone()).request("POST", "/v1/inbox/abc", &[], &[1]);
    assert_eq!(failing.seen(), [("/v1/ohttp".to_owned(), to("hub-9.justyo.app")), ("/v1/ohttp".to_owned(), None)]);
    let _ = wire(failing.clone()).request("POST", "/v1/inbox/abc", &[], &[1]);
    assert_eq!(failing.seen(), [("/v1/ohttp".to_owned(), None)], "resting");
    assert_eq!(connected_node(), None, "resting: the shared host");
    // Another node named meanwhile: there at once.
    let moved = Edge::new(200, 200, "hub-nrt-2.justyo.app");
    let _ = wire(moved.clone()).request("POST", "/v1/inbox/abc", &[], &[1]);
    assert_eq!(connected_node(), Some(YoNode::Tokyo));

    // Never direct: the same hub sent direct (the debug override) goes to the shared host whatever is known.
    use_hub("https://dev.justyo.app".into(), true);
    assert_eq!(connected_node(), None, "direct");
    let direct = Edge::new(200, 200, "hub-9.justyo.app");
    let _ = wire(direct.clone()).request("GET", "/v1/certificate", &device, &[]);
    let _ = wire(direct.clone()).request("GET", "/.well-known/yo-hub", &[], &[]);
    assert_eq!(direct.seen(), [("/v1/certificate".to_owned(), None), ("/.well-known/yo-hub".to_owned(), None)]);

    // Another hub (another shared host): the kept relay is not its; nor is one outside its domain taken.
    use_hub("https://hub.justyo.app".into(), false);
    let other = Edge::new(200, 200, "hub-9.evil.example");
    let _ = wire(other.clone()).request("POST", "/v1/inbox/abc", &[], &[1]);
    let _ = wire(other.clone()).request("POST", "/v1/inbox/abc", &[], &[1]);
    assert_eq!(other.seen(), vec![("/v1/ohttp".to_owned(), None); 2]);

    // As the other tests of the global hub leave it: direct.
    use_relay_store(String::new());
    use_hub("https://dev.justyo.app".into(), true);
    let _ = std::fs::remove_dir_all(dir);
}

#[test]
fn a_node_is_shown_by_its_place_or_its_name() {
    assert_eq!(YoNode::of("hub-fra-2.justyo.app"), YoNode::Frankfurt);
    assert_eq!(YoNode::of("hub-ord.justyo.app"), YoNode::Chicago);
    assert_eq!(YoNode::of("hub-3.justyo.app"), YoNode::Named { name: "hub-3".into() });
    // The code is a part of its own, and only the node's name counts, not its domain.
    assert_eq!(YoNode::of("hub-frankly.fra.example"), YoNode::Named { name: "hub-frankly".into() });
}
