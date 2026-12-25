use super::*;
use std::time::{SystemTime, UNIX_EPOCH};

struct Hub(u16, Vec<u8>);

impl HttpTransport for Hub {
    fn request(&self, method: String, path: String, headers: Vec<Header>, body: Vec<u8>) -> HttpResult {
        assert!(headers.iter().any(|h| h.name.eq_ignore_ascii_case("yo-device")));
        match method.as_str() {
            "GET" => {
                assert_eq!(path, "/v1/attest/challenge");
                assert!(body.is_empty());
            }
            "POST" => {
                assert_eq!(path, "/v1/attest");
                assert_eq!(body, [2, 1, 42]); // Platform, VLBytes length, token.
            }
            _ => panic!("unexpected method"),
        }
        HttpResult {
            status: self.0,
            body: self.1.clone(),
            error: (self.0 == 0).then(|| "offline".into()),
            headers: Vec::new(),
        }
    }

    fn opened(&self, _: String, _: String, _: u16) {}
}

fn now() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_millis() as u64
}

#[test]
fn attestation_schedule_survives_reopen() {
    const HOUR: u64 = 3_600_000;
    let path = std::env::temp_dir().join(format!("yo-attest-test-{}-{}", std::process::id(), now()));
    let key = [7; 32];
    // Direct, whatever another test set the global hub to meanwhile (`HUB_TEST`).
    let _one = HUB_TEST.lock().unwrap_or_else(PoisonError::into_inner);
    let open = || {
        StateDb(
            Arc::new(yo_core::statedb::StateDb::open_fresh(&path, key, Arc::new(|_| {})).unwrap()),
            Default::default(),
            Default::default(),
        )
    };
    let shared = Shared::new(&open(), None, None);
    let state = yo_core::state::State::default();
    let transport = Arc::new(Http(Arc::new(Hub(204, vec![]))));
    let (unregistered, _) = Client::from_snapshot(transport.clone(), state.clone(), Default::default(), false).unwrap();
    assert!(!unregistered.attest_due(u64::MAX));
    let mut state = state;
    state.user_id = "01".repeat(16);
    let (mut client, _) = Client::from_snapshot(transport, state, Default::default(), false).unwrap();
    client.persist_to(shared.store.clone(), key).unwrap();
    let reopen = |status, body| {
        YoClient::open_db(Arc::new(Hub(status, body)), Arc::new(open()), key.to_vec(), false, None).unwrap()
    };

    assert!(reopen(204, vec![]).attest_due(0));
    for status in [204, 404] {
        let before = now();
        assert_eq!(reopen(status, vec![]).attest_challenge().unwrap(), None);
        let client = reopen(status, vec![]);
        assert!(!client.attest_due(before + 24 * HOUR - 1));
        assert!(client.attest_due(now() + 24 * HOUR));
    }
    let challenge = vec![7; 32];
    let body = [vec![32], challenge.clone()].concat();
    assert_eq!(reopen(200, body).attest_challenge().unwrap(), Some(challenge));

    // Device failure, both negative verdicts and a lost reply each count once.
    for (attempt, hours) in [1, 2, 4, 8, 16, 32, 64, 128, 168, 168].into_iter().enumerate() {
        let before = now();
        match attempt {
            1 | 2 => {
                let verdict = attempt as u8 + 1;
                assert_eq!(reopen(200, vec![verdict]).attest_send(2, vec![42]).unwrap(), verdict);
            }
            3 => assert!(reopen(0, vec![]).attest_send(2, vec![42]).is_err()),
            _ => reopen(200, vec![]).attest_failed(before).unwrap(),
        }
        let client = reopen(200, vec![]);
        assert!(!client.attest_due(before + hours * HOUR - 1));
        assert!(client.attest_due(now() + hours * HOUR));
    }
    assert_eq!(reopen(200, vec![1]).attest_send(2, vec![42]).unwrap(), 1);
    assert!(!reopen(204, vec![]).attest_due(u64::MAX));
    std::fs::remove_file(path).unwrap();
}

/// Records what the app is asked to send; answers 503 outside (a transport failure since the hub's answer is only the
/// one inside, Oy spec 4.1): only what was sent is checked here.
struct Seen(Mutex<Vec<(String, String, Vec<Header>)>>);

impl HttpTransport for Seen {
    fn request(&self, method: String, path: String, headers: Vec<Header>, _: Vec<u8>) -> HttpResult {
        self.0.lock().unwrap().push((method, path, headers));
        HttpResult { status: 503, body: Vec::new(), error: None, headers: Vec::new() }
    }

    fn opened(&self, _: String, _: String, _: u16) {}
}

/// The hub's limit by address, however it was told, is "too many tries" to the apps: never no connection, and tried
/// again by itself.
#[test]
fn a_limit_is_no_network_failure() {
    let limited = YoError::from(yo_core::Error::Limited(5_000));
    assert!(matches!(limited, YoError::Refused { status: 429 }), "{limited:?}");
    assert!(retry_later(&limited));
    // What an app keeps waits for the hub; the core queued nothing with that error.
    let wait = crate::product::product_media_wait_of(&limited).expect("it waits");
    assert_eq!((wait.text, wait.queued), (yo_ui::Text::WaitingToSend, false));
    assert!(crate::product::product_wait_of(&limited).is_none());
    let held = crate::product::product_media_wait_of(&YoError::Held).expect("as a Yo");
    assert!(held.queued);
}

/// What an app's line of photos and videos tries again by itself waits to be sent; what is refused, or needs a newer app,
/// does not.
#[test]
fn media_that_is_tried_again_waits() {
    let text = |error: &YoError| crate::product::product_media_wait_of(error).map(|wait| wait.text);
    let refused = |status| YoError::Refused { status };
    let gone = || YoError::Network { message: "gone".into() };
    for passing in [gone(), YoError::Save { message: "Full".into() }, refused(408), refused(503), refused(507)] {
        assert_eq!(text(&passing), Some(yo_ui::Text::WaitingToSend), "{passing:?}");
        assert!(crate::product::product_wait_of(&passing).is_none(), "a Yo is never told that: {passing:?}");
    }
    for over in [refused(400), refused(413), refused(426), YoError::Blocked, YoError::NotOnYo] {
        assert_eq!(text(&over), None, "{over:?}");
    }
}

/// One test at a time that sets the global hub (`use_hub`): another test's answers must not go wrapped meanwhile.
pub(crate) static HUB_TEST: Mutex<()> = Mutex::new(());

#[test]
fn a_pinned_hub_goes_wrapped_on_separate_lines() {
    let _one = HUB_TEST.lock().unwrap_or_else(PoisonError::into_inner);
    let header = |headers: &[Header], name: &str| headers.iter().find(|h| h.name == name).map(|h| h.value.clone());
    let device = [("yo-device".to_owned(), "d".to_owned())];
    let seen = Arc::new(Seen(Mutex::new(Vec::new())));
    use_hub("https://dev.justyo.app".into(), false);
    let wired = wire(seen.clone());
    assert!(yo_core::Transport::authenticated(&*wired));
    let _ = wired.request("GET", "/v1/certificate", &device, &[]);
    let _ = wired.request("POST", "/v1/inbox/abc", &[], &[1]);
    {
        let seen = seen.0.lock().unwrap();
        assert!(seen.iter().all(|(method, path, headers)| method == "POST"
            && path == "/v1/ohttp"
            && header(headers, "yo-device").is_none()));
        assert_eq!(header(&seen[0].2, HEADER_LINE).as_deref(), Some("signed"));
        assert_eq!(header(&seen[0].2, HEADER_INNER).as_deref(), Some("GET /v1/certificate"));
        assert_eq!(header(&seen[1].2, HEADER_LINE).as_deref(), Some("anonymous"));
    }
    // A hub without a pinned key, or the debug override: direct as before.
    for (hub, direct) in [("https://example.org", false), ("https://dev.justyo.app", true)] {
        use_hub(hub.into(), direct);
        let seen = Arc::new(Seen(Mutex::new(Vec::new())));
        let _ = wire(seen.clone()).request("GET", "/v1/certificate", &device, &[]);
        assert_eq!(seen.0.lock().unwrap()[0].1, "/v1/certificate");
    }
}
