//! Help and the services' catalog through the apps' calls: always inside OHTTP to the app's hub, never direct instead.
use super::*;

/// Fails every request with a 503 outside; notes each path and the request inside.
struct Down(Mutex<Vec<(String, Option<String>)>>);

impl HttpTransport for Down {
    fn request(&self, _: String, path: String, headers: Vec<Header>, _: Vec<u8>) -> HttpResult {
        let inner = headers.iter().find(|h| h.name == HEADER_INNER).map(|h| h.value.clone());
        self.0.lock().unwrap().push((path, inner));
        HttpResult { status: 503, body: Vec::new(), error: None, headers: Vec::new() }
    }

    fn opened(&self, _: String, _: String, _: u16) {
        panic!("nothing of the hub's was opened");
    }
}

/// Every such call once; each must fail as "no answer" (the app keeps what it was sending).
fn all(transport: &Arc<Down>) {
    let install = yo_core::help::new_install_id();
    let refused = [
        help_send(transport.clone(), install.clone(), "hi".into(), "1".into()).err(),
        help_thread(transport.clone(), install.clone()).err(),
        help_read(transport.clone(), install.clone(), 1).err(),
        help_diagnostic(transport.clone(), install.clone(), true, "{}".into()).err(),
        help_diagnostic(transport.clone(), install, false, "{}".into()).err(),
        services_catalog(transport.clone()).err(),
        service_logo(transport.clone(), "/services/ifttt.png?v=1f7f3249".into()).err(),
    ];
    assert!(refused.iter().all(|e| matches!(e, Some(YoError::Network { .. }))), "{refused:?}");
}

#[test]
fn help_and_the_catalog_go_inside_ohttp_or_not_at_all() {
    let _one = super::attestation_tests::HUB_TEST.lock().unwrap_or_else(PoisonError::into_inner);
    let down = Arc::new(Down(Mutex::default()));
    // No hub named yet: nothing goes, least of all direct.
    let before = HUB.lock().unwrap().take();
    all(&down);
    assert!(down.0.lock().unwrap().is_empty());

    use_hub("https://hub.justyo.app".into(), false);
    all(&down);
    let inside = [
        "POST /v1/help/messages",
        "GET /v1/help/messages",
        "POST /v1/help/read",
        "POST /v1/help/crash",
        "POST /v1/help/error",
        "GET /v1/services",
        "GET /v1/services/ifttt.png?v=1f7f3249",
    ];
    let sent: Vec<_> = inside.iter().map(|inner| ("/v1/ohttp".to_owned(), Some((*inner).to_owned()))).collect();
    assert_eq!(*down.0.lock().unwrap(), sent);
    *HUB.lock().unwrap() = before;
}
