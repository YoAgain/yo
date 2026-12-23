use oy_hub::config::Config;
use oyip::net::api::Push;
use std::sync::{Arc, Mutex};
use yo::{Header, HttpResult, HttpTransport, StateDb, StateDiagnostics, YoClient, YoError};
use yo_core::own_device::{device_key_hex, OwnDeviceRecord};
use yo_core::{Client, Transport};
use yo_tests::{Http, TestHub};

fn multi_device_hub() -> TestHub {
    let mut cfg = Config::for_tests();
    cfg.yo_mut().add_devices = true;
    TestHub::start_with(cfg, "127.0.0.1:0")
}

#[test]
fn sign_in_loop_leaves_no_stray_device() {
    let hub = multi_device_hub();
    let http: Arc<dyn Transport> = Http::new(hub.url());

    let mut c1 = Client::register_username(http.clone(), "LoopUser", None, None, Push::none()).unwrap();
    let secret = c1.account_secret();
    let mut rec = OwnDeviceRecord::on_registered(None, c1.user_id(), &device_key_hex(&c1.device_key()));
    assert!(rec.cleanup(&mut c1).is_empty());
    assert_eq!(c1.own_devices().unwrap().len(), 1);

    // Register again without ever fetching on c1: c1 is removed.
    let mut c2 = Client::register_username(http.clone(), "LoopUser", Some(secret), None, Push::none()).unwrap();
    assert_ne!(c2.device_number(), c1.device_number());
    rec = OwnDeviceRecord::on_registered(Some(rec), c2.user_id(), &device_key_hex(&c2.device_key()));
    assert!(rec.cleanup(&mut c2).is_empty());
    let devices = c2.own_devices().unwrap();
    assert_eq!(devices.len(), 1, "c1 should have been removed: {devices:?}");
    assert_eq!(devices[0].number, c2.device_number());

    // Register a third time without ever fetching on c2: c2 is removed, only c3 remains.
    let mut c3 = Client::register_username(http.clone(), "LoopUser", Some(secret), None, Push::none()).unwrap();
    rec = OwnDeviceRecord::on_registered(Some(rec), c3.user_id(), &device_key_hex(&c3.device_key()));
    assert!(rec.cleanup(&mut c3).is_empty());
    let devices = c3.own_devices().unwrap();
    assert_eq!(devices.len(), 1, "only c3 should remain: {devices:?}");
    assert_eq!(devices[0].number, c3.device_number());
}

#[test]
fn fetched_device_is_never_removed() {
    let hub = multi_device_hub();
    let http: Arc<dyn Transport> = Http::new(hub.url());

    let mut c1 = Client::register_username(http.clone(), "FetchedUser", None, None, Push::none()).unwrap();
    let secret = c1.account_secret();
    let mut rec = OwnDeviceRecord::on_registered(None, c1.user_id(), &device_key_hex(&c1.device_key()));

    // First successful inbox fetch marks this device as fetched.
    c1.sync(0).unwrap();
    assert!(rec.mark_fetched(c1.user_id(), &device_key_hex(&c1.device_key())));

    // Re-registering on the same install must NOT remove c1.
    let mut c2 = Client::register_username(http.clone(), "FetchedUser", Some(secret), None, Push::none()).unwrap();
    rec = OwnDeviceRecord::on_registered(Some(rec), c2.user_id(), &device_key_hex(&c2.device_key()));
    assert!(rec.pending_remove.is_empty());
    assert!(rec.cleanup(&mut c2).is_empty());

    let mut numbers: Vec<u8> = c2.own_devices().unwrap().into_iter().map(|d| d.number).collect();
    numbers.sort();
    let mut expected = vec![c1.device_number(), c2.device_number()];
    expected.sort();
    assert_eq!(numbers, expected, "fetched device must stay");
}

#[test]
fn other_install_device_is_never_removed() {
    let hub = multi_device_hub();
    let http: Arc<dyn Transport> = Http::new(hub.url());

    // Install A registers device 1 and never fetches.
    let c1 = Client::register_username(http.clone(), "TwoInstalls", None, None, Push::none()).unwrap();
    let secret = c1.account_secret();
    let _install_a = OwnDeviceRecord::on_registered(None, c1.user_id(), &device_key_hex(&c1.device_key()));

    // Install B has its own empty record and registers device 2 for the same account.
    let mut c2 = Client::register_username(http.clone(), "TwoInstalls", Some(secret), None, Push::none()).unwrap();
    let mut install_b = OwnDeviceRecord::on_registered(None, c2.user_id(), &device_key_hex(&c2.device_key()));
    assert!(install_b.pending_remove.is_empty());
    assert!(install_b.cleanup(&mut c2).is_empty());

    let mut numbers: Vec<u8> = c2.own_devices().unwrap().into_iter().map(|d| d.number).collect();
    numbers.sort();
    let mut expected = vec![c1.device_number(), c2.device_number()];
    expected.sort();
    assert_eq!(numbers, expected, "another install's device must never be removed");
}

/// A previous device's number went to another device before it could be removed: that one stays.
#[test]
fn a_number_given_to_another_device_is_never_removed() {
    let hub = multi_device_hub();
    let http: Arc<dyn Transport> = Http::new(hub.url());

    // This install's first device never fetches; its second one could not remove it yet (offline).
    let c1 = Client::register_username(http.clone(), "Reassigned", None, None, Push::none()).unwrap();
    let secret = c1.account_secret();
    let rec = OwnDeviceRecord::on_registered(None, c1.user_id(), &device_key_hex(&c1.device_key()));
    let mut c2 = Client::register_username(http.clone(), "Reassigned", Some(secret), None, Push::none()).unwrap();
    let mut rec = OwnDeviceRecord::on_registered(Some(rec), c2.user_id(), &device_key_hex(&c2.device_key()));
    assert_eq!(rec.pending_remove.len(), 1);

    // The first goes another way, and a phone of the account takes its number.
    c2.remove_device(c1.device_number()).unwrap();
    hub.hub.numbers_rested();
    let mut phone = Client::register_username(http.clone(), "Reassigned", Some(secret), None, Push::none()).unwrap();
    assert_eq!(phone.device_number(), c1.device_number(), "the test's point: the number is given again");

    assert!(rec.cleanup(&mut c2).is_empty());
    assert!(rec.pending_remove.is_empty());
    phone.sync(0).expect("the phone with the old number is still the account's");
    assert_eq!(c2.own_devices().unwrap().len(), 2);
}

struct NoDiag;
impl StateDiagnostics for NoDiag {
    fn failure(&self, _kind: String) {}
}

struct SwitchableTransport {
    inner: Arc<dyn Transport>,
    gone_body: Mutex<Option<Vec<u8>>>,
}

impl HttpTransport for SwitchableTransport {
    fn request(&self, method: String, path: String, headers: Vec<Header>, body: Vec<u8>) -> HttpResult {
        if let Some(gone) = self.gone_body.lock().unwrap().clone() {
            return HttpResult { status: 410, body: gone, headers: Vec::new(), error: None };
        }
        let hdrs: Vec<(String, String)> = headers.into_iter().map(|h| (h.name, h.value)).collect();
        match self.inner.request_headers(&method, &path, &hdrs, &body) {
            Ok((resp, resp_headers)) => HttpResult {
                status: resp.status,
                body: resp.body,
                headers: resp_headers.into_iter().map(|(name, value)| Header { name, value }).collect(),
                error: None,
            },
            Err(error) => HttpResult { status: 0, body: Vec::new(), headers: Vec::new(), error: Some(error) },
        }
    }

    fn opened(&self, _method: String, _path: String, _status: u16) {}
}

#[test]
fn bindings_expose_removed_as_inactive_and_device_key() {
    let hub = multi_device_hub();
    for (body, expected_inactive) in [(b"inactive".to_vec(), true), (Vec::new(), false)] {
        let transport = Arc::new(SwitchableTransport { inner: Http::new(hub.url()), gone_body: Mutex::new(None) });
        let db_path = std::env::temp_dir()
            .join(format!("yo-inactive-{}.sqlite", yo_tests::random_u64()))
            .to_string_lossy()
            .into_owned();
        let key = vec![7u8; 32];
        let db = StateDb::open_fresh(db_path, key.clone(), Arc::new(NoDiag)).unwrap();
        let name = format!("Gone{}", yo_tests::random_u64() % 1_000_000);
        let client = YoClient::register_username_db(
            transport.clone(),
            db,
            key,
            None,
            name,
            None,
            None,
            None,
            None,
            0,
            String::new(),
            None,
        )
        .unwrap();

        assert_eq!(client.device_key().len(), 64);
        assert!(client.device_key().chars().all(|c| c.is_ascii_hexdigit()));
        assert!(!client.removed_as_inactive());

        *transport.gone_body.lock().unwrap() = Some(body.clone());
        let err = client.own_devices().unwrap_err();
        assert!(matches!(err, YoError::Replaced), "expected Replaced, got {err:?}");
        assert_eq!(client.removed_as_inactive(), expected_inactive, "body={body:?}");
    }
}
