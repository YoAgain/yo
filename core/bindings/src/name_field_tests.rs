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
