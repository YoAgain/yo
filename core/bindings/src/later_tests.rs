use super::*;
use std::sync::Mutex;

/// What the app is told of each answer, and whether it is the hub's "later".
#[derive(Default)]
struct Told(Mutex<Vec<(u16, bool)>>);

impl HttpTransport for Told {
    fn request(&self, _: String, _: String, _: Vec<Header>, _: Vec<u8>) -> HttpResult {
        unreachable!()
    }

    fn opened(&self, _: String, _: String, status: u16) {
        self.0.lock().unwrap().push((status, opened_later()));
    }
}

#[test]
fn only_a_503_that_names_a_wait_is_the_hubs_later() {
    let app = Told::default();
    let wait = [("Retry-After".to_owned(), "1".to_owned())];
    for (status, headers) in [(503, &wait[..]), (503, &[]), (429, &wait[..]), (200, &[])] {
        tell_opened(&app, "PUT", "/v1/push", status, headers);
    }
    assert_eq!(*app.0.lock().unwrap(), [(503, true), (503, false), (429, false), (200, false)]);
    assert!(!opened_later(), "said of that answer only");
}
