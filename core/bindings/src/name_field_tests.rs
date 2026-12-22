//! The sign-up name field (YoNameField, both apps') with answers that are not the hub's: a name is free only when the
//! hub says `204`. A Cloudflare block page (403, HTML), a server error, a page that says 200, no answer at all: the
//! field says Offline ("Couldn't check the name") and Sign Up shakes, never "available".
use super::*;

/// Answers every request alike: `status` 0 is a transport failure (no answer).
struct Answers(u16, &'static [u8]);

impl HttpTransport for Answers {
    fn request(&self, _: String, _: String, _: Vec<Header>, _: Vec<u8>) -> HttpResult {
        HttpResult {
            status: self.0,
            body: self.1.to_vec(),
            error: (self.0 == 0).then(|| "offline".into()),
            headers: vec![Header { name: "content-type".into(), value: "text/html".into() }],
        }
    }

    fn opened(&self, _: String, _: String, _: u16) {}
}

fn checked(status: u16, body: &'static [u8]) -> (YoNamePhase, YoSignUp) {
    let field = YoNameField::new(Arc::new(Answers(status, body)));
    field.start_device_check(); // no challenge from such a hub: not attested, nothing to wait for
    let seq = field.typed("Robin".into(), false).expect("a name to check");
    let state = field.check(seq);
    (state.phase, field.sign_up())
}

#[test]
fn only_the_hubs_204_is_free() {
    let _one = crate::attestation_tests::HUB_TEST.lock().unwrap_or_else(PoisonError::into_inner);
    use_hub("https://example.org".into(), false); // no pinned key: direct, the answers as they come
    let blocked = b"<!DOCTYPE html><title>Attention Required! | Cloudflare</title>Sorry, you have been blocked";
    for (status, body) in [
        (403, &blocked[..]),
        (500, &b""[..]),
        (502, &b"<html>Bad gateway</html>"[..]),
        (503, &b"<html>Service unavailable</html>"[..]),
        (200, &b"<html>a page, not the hub</html>"[..]),
        (0, &b""[..]),
    ] {
        let (phase, sign_up) = checked(status, body);
        assert!(matches!(phase, YoNamePhase::Offline), "{status}: {phase:?}, not Offline");
        assert!(matches!(sign_up, YoSignUp::Shake), "{status}: Sign Up must not go");
    }
    assert!(matches!(checked(204, b""), (YoNamePhase::Ok, YoSignUp::Go)));
    assert!(matches!(checked(409, b""), (YoNamePhase::Taken, YoSignUp::Shake)));
}

/// A hub whose least length is 4 with an open challenge named and 8 without. `during`: the attestation comes while the
/// first name check is at the hub.
struct Least {
    during: bool,
    field: std::sync::OnceLock<std::sync::Weak<YoNameField>>,
    /// Of each name check: whether it named the challenge.
    checks: Mutex<Vec<bool>>,
}

impl HttpTransport for Least {
    fn request(&self, _: String, path: String, headers: Vec<Header>, _: Vec<u8>) -> HttpResult {
        let answer = |status, min: &str, body| HttpResult {
            status,
            body,
            error: None,
            headers: vec![Header { name: "yo-name-min".into(), value: min.into() }],
        };
        if path == "/v1/attest/challenge" {
            return answer(200, "", [vec![32], vec![9; 32]].concat());
        }
        let named = headers.iter().any(|h| h.name.eq_ignore_ascii_case("yo-attest-challenge"));
        self.checks.lock().unwrap().push(named);
        if self.during && !named {
            self.field.get().unwrap().upgrade().unwrap().device_done(1, Some(vec![1]));
        }
        if named {
            answer(204, "4", vec![])
        } else {
            answer(400, "8", vec![])
        }
    }

    fn opened(&self, _: String, _: String, _: u16) {}
}

/// App Attest often takes longer than the field waits (`DEVICE_TIMEOUT_MS`): the name it finds too short, or is just
/// asking about, is checked again with the challenge, and `Register` gets the attestation.
#[test]
fn an_attestation_past_its_time_still_counts() {
    let _one = crate::attestation_tests::HUB_TEST.lock().unwrap_or_else(PoisonError::into_inner);
    use_hub("https://example.org".into(), false); // no pinned key: direct, the answers as they come
    for during in [false, true] {
        let hub = Arc::new(Least { during, field: Default::default(), checks: Mutex::default() });
        let field = YoNameField::new(hub.clone());
        hub.field.set(Arc::downgrade(&field)).unwrap();
        assert!(field.start_device_check().is_some());
        let seq = field.typed("Anna".into(), false).expect("a name to check");
        if during {
            assert_eq!(field.sign_up(), YoSignUp::Wait);
        }
        let mut state = field.check(seq); // waits for the device check until its time is up
        if !during {
            assert_eq!((state.phase, state.min), (YoNamePhase::TooShort, Some(8)));
            assert_eq!(field.check_again(), None, "the device check still runs");
            field.device_done(1, Some(vec![1]));
            assert_eq!(field.state().phase, YoNamePhase::TooShort, "nothing changes by itself");
            assert_eq!(field.sign_up(), YoSignUp::Shake);
            let again = field.check_again().expect("the same name once more");
            assert_eq!(field.state().phase, YoNamePhase::Checking);
            assert_eq!(field.sign_up(), YoSignUp::Wait);
            state = field.check(again);
        }
        assert_eq!((state.phase, state.min, state.decided), (YoNamePhase::Ok, Some(4), Some(YoSignUp::Go)));
        assert_eq!(field.check_again(), None);
        assert_eq!(*hub.checks.lock().unwrap(), [false, true], "once more, no oftener");
        assert_eq!(field.attestation().map(|a| a.challenge), Some(vec![9; 32]));
    }
}

/// `Least`, but the answer for "Anna" takes until `go` says so; `asked` says that it is at the hub.
struct SlowAnna {
    hub: Least,
    asked: Mutex<std::sync::mpsc::Sender<()>>,
    go: Mutex<std::sync::mpsc::Receiver<()>>,
}

impl HttpTransport for SlowAnna {
    fn request(&self, method: String, path: String, headers: Vec<Header>, body: Vec<u8>) -> HttpResult {
        if path.ends_with("/Anna") {
            self.asked.lock().unwrap().send(()).unwrap();
            self.go.lock().unwrap().recv().unwrap();
        }
        self.hub.request(method, path, headers, body)
    }

    fn opened(&self, _: String, _: String, _: u16) {}
}

/// Two checks at once, the older name's answered last: it leaves the newer name's second check to the app that shows
/// it. Taken by the older one, its answer would reach nobody, and a Sign Up waiting for it would wait for good.
#[test]
fn an_older_names_answer_never_takes_the_newer_names_second_check() {
    let _one = crate::attestation_tests::HUB_TEST.lock().unwrap_or_else(PoisonError::into_inner);
    use_hub("https://example.org".into(), false); // no pinned key: direct, the answers as they come
    let (asked, at_hub) = std::sync::mpsc::channel();
    let (answer, go) = std::sync::mpsc::channel();
    let hub = Least { during: false, field: Default::default(), checks: Mutex::default() };
    let field = YoNameField::new(Arc::new(SlowAnna { hub, asked: Mutex::new(asked), go: Mutex::new(go) }));
    assert!(field.start_device_check().is_some());
    let anna = field.typed("Anna".into(), false).unwrap();
    let older = std::thread::spawn({
        let field = field.clone();
        move || field.check(anna)
    });
    at_hub.recv().unwrap();
    let bert = field.typed("Bert".into(), false).unwrap();
    assert_eq!(field.check(bert).phase, YoNamePhase::TooShort);
    field.device_done(1, Some(vec![1]));
    answer.send(()).unwrap();
    assert_eq!(older.join().unwrap().decided, None);
    assert_eq!(field.state().phase, YoNamePhase::TooShort, "as shown");
    let again = field.check_again().expect("Bert once more, for the app to run");
    assert_eq!(field.sign_up(), YoSignUp::Wait);
    let state = field.check(again);
    assert_eq!((state.phase, state.signup_pending, state.decided), (YoNamePhase::Ok, false, Some(YoSignUp::Go)));
}
