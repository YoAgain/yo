//! Requests as the apps send them (OyIP 4.1): the hub takes its `/v1/` routes only inside OHTTP, a blob's bytes by a
//! ticket asked for inside. A test says the request inside; `Http` and `Inside` wrap it to that hub's key.

use oyip::net::api;
use reqwest::blocking::{Body, Client, RequestBuilder};
use std::sync::{Arc, Mutex, PoisonError, RwLock};
use std::time::Duration;
use yo_core::ohttp::Ohttp;
use yo_core::{Response, Transport};

/// Whether the hub takes a path only inside: not OHTTP and its tickets themselves, discovery, the operator's.
/// Help it takes both ways (direct from apps from before); the apps send it inside, so do the tests.
pub fn wrapped(path: &str) -> bool {
    path.starts_with("/v1/")
        && !["/v1/ohttp", "/v1/blobs/t/", "/v1/admin/"].iter().any(|outside| path.starts_with(outside))
}

/// Requests as they are, over one connection pool.
pub(crate) struct Direct {
    pub client: Client,
    pub base: Arc<RwLock<String>>,
    /// Named on the request outside: what the proxy in front of a hub adds.
    pub outside: Vec<(String, String)>,
    pub timeout: Option<Duration>,
    /// The last status outside: what `Ohttp` takes for no answer of the hub's.
    pub status: Mutex<Option<u16>>,
}

impl Transport for Direct {
    fn request(&self, method: &str, path: &str, headers: &[(String, String)], body: &[u8]) -> Result<Response, String> {
        self.request_headers(method, path, headers, body).map(|(response, _)| response)
    }

    fn request_headers(
        &self,
        method: &str,
        path: &str,
        headers: &[(String, String)],
        body: &[u8],
    ) -> Result<(Response, Vec<(String, String)>), String> {
        let said = |e: reqwest::Error| if e.is_timeout() { TIMED_OUT.to_owned() } else { e.to_string() };
        let url = format!("{}{path}", self.base.read().unwrap_or_else(PoisonError::into_inner));
        let mut request = self.client.request(method.parse().map_err(|_| "method")?, url).body(body.to_vec());
        for (name, value) in headers.iter().chain(&self.outside) {
            request = request.header(name, value);
        }
        if let Some(timeout) = self.timeout {
            request = request.timeout(timeout);
        }
        let response = request.send().map_err(said)?;
        let status = response.status().as_u16();
        *self.status.lock().unwrap_or_else(PoisonError::into_inner) = Some(status);
        let headers = response
            .headers()
            .iter()
            .map(|(name, value)| (name.to_string(), String::from_utf8_lossy(value.as_bytes()).into_owned()))
            .collect();
        let body = response.bytes().map_err(said)?.to_vec();
        Ok((Response { status, body }, headers))
    }
}

/// What a request cut off by its timeout says.
pub const TIMED_OUT: &str = "timed out";

/// The OHTTP keys of the hub at `url`: the pinned ones where the core has some (a deployed hub), else the test hubs'.
fn keys(url: &str) -> Vec<Vec<u8>> {
    let pinned = yo_core::ohttp::pinned(url);
    match pinned.is_empty() {
        true => vec![crate::ohttp_config()],
        false => pinned,
    }
}

/// `Ohttp` to the keys of the hub `line` goes to.
pub(crate) fn ohttp(line: &Arc<Direct>) -> Ohttp {
    let keys = keys(&line.base.read().unwrap_or_else(PoisonError::into_inner));
    Ohttp::new(line.clone(), line.clone(), keys)
}

pub trait Inside {
    /// `send`, the request inside OHTTP where the hub wants it there: the answer is the one inside, or, when the hub
    /// refused it outside already, that one without its body.
    fn inside(self) -> Result<reqwest::blocking::Response, String>;
}

impl Inside for RequestBuilder {
    fn inside(self) -> Result<reqwest::blocking::Response, String> {
        let (client, request) = self.build_split();
        let request = request.map_err(|e| e.to_string())?;
        let url = request.url();
        let path = url.query().map_or(url.path().to_owned(), |query| format!("{}?{query}", url.path()));
        let (outside, headers): (Vec<_>, Vec<_>) = request
            .headers()
            .iter()
            .map(|(name, value)| (name.to_string(), value.to_str().expect("a header of text").to_owned()))
            .partition(|(name, _)| name == "cf-connecting-ip");
        let line = Arc::new(Direct {
            client,
            base: Arc::new(RwLock::new(url.origin().ascii_serialization())),
            outside,
            timeout: request.timeout().copied(),
            status: Mutex::default(),
        });
        let body = request.body().and_then(Body::as_bytes).unwrap_or_default();
        let method = request.method().as_str();
        let answer = match wrapped(&path) {
            true => ohttp(&line).request_headers(method, &path, &headers, body),
            false => line.request_headers(method, &path, &headers, body),
        };
        let (response, headers) = match (answer, *line.status.lock().unwrap()) {
            (Ok(answer), _) => answer,
            (Err(error), Some(status)) if status != 200 && error != TIMED_OUT => {
                (Response { status, body: Vec::new() }, Vec::new())
            }
            (Err(error), _) => return Err(error),
        };
        let mut answer = axum::http::Response::builder().status(response.status);
        for (name, value) in headers {
            answer = answer.header(name, value);
        }
        Ok(answer.body(response.body).map_err(|e| e.to_string())?.into())
    }
}

/// The ticket a blob's transfer goes by, asked for inside OHTTP (`method` and `path` of the blob, for `length` bytes):
/// its path, or the status the hub refused it with. The transfer itself is the caller's: whole, cut off, or never.
pub fn ticket(
    url: &str,
    method: &str,
    path: &str,
    headers: &[(String, String)],
    length: usize,
    outside: &[(String, String)],
) -> Result<String, u16> {
    /// Sends what is wrapped, and keeps the transfer's path instead of the transfer.
    struct Asked(Arc<Direct>, Mutex<Option<String>>);
    impl Transport for Asked {
        fn request(&self, m: &str, path: &str, h: &[(String, String)], body: &[u8]) -> Result<Response, String> {
            if path.starts_with(api::TICKETS) {
                *self.1.lock().unwrap() = Some(path.to_owned());
                return Err("the transfer is the caller's".into());
            }
            self.0.request(m, path, h, body)
        }
    }
    let line = Direct {
        client: Client::new(),
        base: Arc::new(RwLock::new(url.to_owned())),
        outside: outside.to_vec(),
        timeout: None,
        status: Mutex::default(),
    };
    let asked = Arc::new(Asked(Arc::new(line), Mutex::default()));
    let ohttp = Ohttp::new(asked.clone(), asked.clone(), keys(url));
    let answer = ohttp.request(method, path, headers, &vec![0; length]);
    let path = asked.1.lock().unwrap().take();
    path.ok_or_else(|| answer.expect("an answer inside").status)
}

#[cfg(test)]
mod tests {
    /// A deployed hub does not hold the test hubs' key: wrapped to it, every request there is refused (`422`).
    #[test]
    fn a_deployed_hub_is_asked_by_its_pinned_keys() {
        let pinned = yo_core::ohttp::pinned("dev.justyo.app");
        assert!(!pinned.is_empty() && !pinned.contains(&crate::ohttp_config()));
        assert_eq!(super::keys("https://dev.justyo.app"), pinned);
        assert_eq!(super::keys("http://127.0.0.1:4000"), [crate::ohttp_config()]);
    }
}
