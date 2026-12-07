//! The app's version (spec 4.1): `Yo-App` kept per device, and an app older than the hub's minimum for its platform
//! answered `426`, so it asks to be updated.

use oy_hub::config::Config;
use oyip::net::api::{status, HEADER_APP};
use std::sync::Arc;
use yo_core::{Client, Error, Push, Response, Transport};
use yo_tests::{random_u64, Http, TestHub};

/// The platform's HTTP with the app's header on every request, as the apps send it.
struct App(Arc<Http>, &'static str);

impl Transport for App {
    fn request(&self, method: &str, path: &str, headers: &[(String, String)], body: &[u8]) -> Result<Response, String> {
        let mut headers = headers.to_vec();
        headers.push((HEADER_APP.into(), self.1.into()));
        self.0.request(method, path, &headers, body)
    }
}

fn register(hub: &TestHub, app: &'static str) -> Result<Client, Error> {
    let name = format!("App{}", random_u64() % 1_000_000);
    Client::register_username(Arc::new(App(Http::new(hub.url()), app)), &name, None, None, Push::none())
}

#[test]
fn the_app_is_kept_per_device() {
    let hub = TestHub::start();
    let mut a = register(&hub, "ios/202611140619").unwrap();
    a.sync(0).unwrap();
    let mut b = register(&hub, "android/12").unwrap();
    b.sync(0).unwrap();
    assert_eq!(hub.hub.builds().unwrap(), [("android/12".into(), 1), ("ios/202611140619".into(), 1)]);
}

/// Yo's clients name the app (`yo/PLATFORM/BUILD VERSION`, YoIP 4.1); the form of before apps still names `yo`. Both
/// are kept per device alike, the version's build metadata (the install source) too, and a development build's minute
/// after a 0 is a build the minimum compares by its minute.
#[test]
fn both_forms_of_the_header_are_yos() {
    let config = {
        let mut c = Config { ..Config::for_tests() };
        c.yo_mut().min_app = vec![("android".into(), 202612070000)];
        c
    };
    let hub = TestHub::start_with(config, "127.0.0.1:0");
    for app in ["yo/ios/202612071200 1.0.4", "yo/android/202612071200 1.0.4+play", "android/202612071201 1.0.3+fdroid"]
    {
        register(&hub, app).unwrap().sync(0).unwrap();
    }
    register(&hub, "yo/android/0202612071202").unwrap().sync(0).unwrap();
    assert!(matches!(register(&hub, "yo/android/0202612061200"), Err(Error::Refused(status::UPGRADE_REQUIRED))));
    let builds: Vec<String> = hub.hub.builds().unwrap().into_iter().map(|(build, _)| build).collect();
    assert_eq!(
        builds,
        ["android/0202612071202", "android/202612071200", "android/202612071201", "ios/202612071200"],
        "kept without the app's name"
    );
}

/// The app's header on the registration alone.
struct Registering(Arc<Http>);

impl Transport for Registering {
    fn request(&self, method: &str, path: &str, headers: &[(String, String)], body: &[u8]) -> Result<Response, String> {
        let mut headers = headers.to_vec();
        if path == oyip::net::api::REGISTER {
            headers.push((HEADER_APP.into(), "ios/202611140619".into()));
        }
        self.0.request(method, path, &headers, body)
    }
}

#[test]
fn the_app_is_kept_from_the_registration_on() {
    let hub = TestHub::start();
    let name = format!("App{}", random_u64() % 1_000_000);
    let mut a = Client::register_username(Arc::new(Registering(Http::new(hub.url()))), &name, None, None, Push::none())
        .unwrap();
    a.sync(0).unwrap();
    assert_eq!(hub.hub.builds().unwrap(), [("ios/202611140619".into(), 1)]);
}

#[test]
fn an_app_older_than_the_minimum_is_told_to_update() {
    let config = {
        let mut c = Config { ..Config::for_tests() };
        c.yo_mut().min_app = vec![("ios".into(), 202611140619)];
        c
    };
    let hub = TestHub::start_with(config, "127.0.0.1:0");
    assert!(matches!(register(&hub, "ios/202611130000"), Err(Error::Refused(status::UPGRADE_REQUIRED))));
    // The minimum itself, a newer build, another platform and no header at all pass.
    for app in ["ios/202611140619", "ios/202611150000", "android/1"] {
        register(&hub, app).unwrap().sync(0).unwrap();
    }
    Client::register_username(
        Http::new(hub.url()),
        &format!("NoApp{}", random_u64() % 1_000_000),
        None,
        None,
        Push::none(),
    )
    .unwrap();
}
