//! HTTP/3 to the hub (its front advertises `alt-svc: h3`): one QUIC endpoint and connection per line (spec 1.1: the
//! lines share no socket, connection or TLS session), no 0-RTT, kept warm by QUIC PINGs as HTTP/2 is by its own.
//! UDP that does not get through costs one short try: the process then stays on HTTP/2 (`YO_HTTP3=0` from the
//! start).

use bytes::{Buf, Bytes};
use std::net::SocketAddr;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::Duration;
use tokio::sync::Mutex as AsyncMutex;

/// A QUIC handshake the hub's front answers in a round trip; past this, UDP is taken as blocked.
const HANDSHAKE: Duration = Duration::from_millis(1500);
/// QUIC PINGs keep the connection (and the NAT's mapping) for the first Yo after a pause.
const KEEPALIVE: Duration = Duration::from_secs(15);
/// Silence past this ends a connection (PINGs unanswered: the path is gone), so the next request makes a new one.
const IDLE: Duration = Duration::from_secs(40);

/// Off for the process: UDP did not get through once, or `YO_HTTP3=0`.
static OFF: AtomicBool = AtomicBool::new(false);

/// An answer's headers as the core reads them: lowercase names, what is no text left out.
pub fn readable(headers: &http::HeaderMap) -> Vec<(String, String)> {
    let text = |(name, value): (&http::HeaderName, &http::HeaderValue)| {
        Some((name.as_str().to_owned(), value.to_str().ok()?.to_owned()))
    };
    headers.iter().filter_map(text).collect()
}

type Sender = h3::client::SendRequest<h3_quinn::OpenStreams, Bytes>;

/// Why HTTP/3 gave no answer.
pub enum Failed {
    /// Nothing was sent: no connection came about. HTTP/2 may take the request.
    Unreachable(String),
    /// The request may have reached the hub: not sent again on another protocol.
    Broken(String),
}

/// One line's HTTP/3: its runtime, endpoint and connection, made on first use.
pub struct Quic {
    host: String,
    port: u16,
    tls: Arc<rustls::ClientConfig>,
    state: OnceLock<Result<Runtime, String>>,
    /// Held through a handshake: a request meanwhile (a Yo while the line warms) waits for it instead of making another.
    connection: AsyncMutex<Option<(quinn::Connection, Sender)>>,
}

struct Runtime {
    runtime: tokio::runtime::Runtime,
    endpoint: Mutex<Option<quinn::Endpoint>>,
}

impl Quic {
    /// For an `https://` hub; `None` for any other (a test hub over plain HTTP) or when HTTP/3 is off.
    pub fn new(base: &str, tls: rustls::ClientConfig) -> Option<Quic> {
        if std::env::var("YO_HTTP3").is_ok_and(|v| v == "0") {
            OFF.store(true, Ordering::Relaxed);
        }
        let uri: http::Uri = base.parse().ok()?;
        if uri.scheme_str() != Some("https") {
            return None;
        }
        let mut tls = tls;
        tls.alpn_protocols = vec![b"h3".to_vec()];
        tls.enable_early_data = false;
        Some(Quic {
            host: uri.host()?.to_owned(),
            port: uri.port_u16().unwrap_or(443),
            tls: Arc::new(tls),
            state: OnceLock::new(),
            connection: AsyncMutex::new(None),
        })
    }

    /// A request, its answer's body into `sink` as it comes (a blob's: never held whole); with `ok_only` only a
    /// `200`'s. At most `limit` bytes. Its status and headers, or why not. A connection that cannot come about turns
    /// HTTP/3 off for the process.
    #[allow(clippy::too_many_arguments)]
    pub fn request_into(
        &self,
        method: &str,
        path: &str,
        headers: &[(String, String)],
        body: &[u8],
        timeout: Duration,
        limit: u64,
        sink: &mut dyn std::io::Write,
        ok_only: bool,
    ) -> Result<(u16, Vec<(String, String)>), Failed> {
        if OFF.load(Ordering::Relaxed) {
            return Err(Failed::Unreachable("off".into()));
        }
        let state = self.runtime().map_err(Failed::Unreachable)?;
        let request = http::Request::builder()
            .method(method)
            .uri(format!("https://{}:{}{path}", self.host, self.port))
            .body(())
            .map_err(|e| Failed::Unreachable(format!("quic: {e}")))?;
        let (mut parts, ()) = request.into_parts();
        for (name, value) in headers {
            let (Ok(name), Ok(value)) =
                (http::HeaderName::try_from(name.as_str()), http::HeaderValue::try_from(value.as_str()))
            else {
                return Err(Failed::Unreachable("quic: header".into()));
            };
            parts.headers.append(name, value);
        }
        // HTTP/3 names no length by itself, and the hub takes a blob only with its exact one (spec 4.1, tickets).
        if !body.is_empty() {
            parts.headers.insert(http::header::CONTENT_LENGTH, body.len().into());
        }
        let request = http::Request::from_parts(parts, ());
        let result = state.runtime.block_on(async {
            let (connection, mut sender) = match self.sender(state).await {
                Ok(held) => held,
                Err(error) => {
                    OFF.store(true, Ordering::Relaxed);
                    return Err(Failed::Unreachable(error));
                }
            };
            let exchange = async {
                let mut stream = sender.send_request(request).await.map_err(|e| e.to_string())?;
                if !body.is_empty() {
                    stream.send_data(Bytes::copy_from_slice(body)).await.map_err(|e| e.to_string())?;
                }
                stream.finish().await.map_err(|e| e.to_string())?;
                let response = stream.recv_response().await.map_err(|e| e.to_string())?;
                if yo_core::timing::on() {
                    // The front's site only (the ray id's suffix), and the path's round trip as QUIC measures it.
                    let colo = response.headers().get("cf-ray").and_then(|v| v.to_str().ok()?.rsplit('-').next());
                    yo_core::timing::note(&format!("quic: colo {} rtt {:?}", colo.unwrap_or("-"), connection.rtt()));
                }
                let status = response.status().as_u16();
                let headers = readable(response.headers());
                if ok_only && status != 200 {
                    return Ok((status, headers));
                }
                let mut taken = 0u64;
                while let Some(mut chunk) = stream.recv_data().await.map_err(|e| e.to_string())? {
                    taken += chunk.remaining() as u64;
                    if taken > limit {
                        return Err("answer too large".to_owned());
                    }
                    while chunk.has_remaining() {
                        let part = chunk.chunk();
                        sink.write_all(part).map_err(|e| e.to_string())?;
                        let n = part.len();
                        chunk.advance(n);
                    }
                }
                Ok((status, headers))
            };
            match tokio::time::timeout(timeout, exchange).await {
                Ok(Ok(answer)) => Ok(answer),
                Ok(Err(error)) => Err(Failed::Broken(error)),
                Err(_) => Err(Failed::Broken("no answer in time".into())),
            }
        });
        if let Err(Failed::Broken(_)) = &result {
            // The next request on a new connection, not on one that may be gone.
            if let Some((connection, _)) = self.connection.blocking_lock().take() {
                connection.close(0u32.into(), b"");
            }
        }
        result
    }

    fn runtime(&self) -> Result<&Runtime, String> {
        self.state
            .get_or_init(|| {
                tokio::runtime::Builder::new_multi_thread()
                    .worker_threads(1)
                    .thread_name("yo-quic")
                    .enable_all()
                    .build()
                    .map(|runtime| Runtime { runtime, endpoint: Mutex::new(None) })
                    .map_err(|e| format!("quic: {e}"))
            })
            .as_ref()
            .map_err(Clone::clone)
    }

    /// The line's connection, made anew when there is none or it closed.
    async fn sender(&self, state: &Runtime) -> Result<(quinn::Connection, Sender), String> {
        let mut held = self.connection.lock().await;
        if let Some((connection, sender)) = held.as_ref() {
            if connection.close_reason().is_none() {
                return Ok((connection.clone(), sender.clone()));
            }
        }
        let address = tokio::net::lookup_host((self.host.as_str(), self.port))
            .await
            .map_err(|e| format!("quic: {e}"))?
            .next()
            .ok_or("quic: no address")?;
        let endpoint = self.endpoint(state, address)?;
        let crypto = quinn::crypto::rustls::QuicClientConfig::try_from(self.tls.clone()).map_err(|e| e.to_string())?;
        let mut config = quinn::ClientConfig::new(Arc::new(crypto));
        let mut transport = quinn::TransportConfig::default();
        transport.keep_alive_interval(Some(KEEPALIVE));
        transport.max_idle_timeout(Some(IDLE.try_into().map_err(|_| "quic: idle")?));
        config.transport_config(Arc::new(transport));
        let started = std::time::Instant::now();
        let connecting = endpoint.connect_with(config, address, &self.host).map_err(|e| format!("quic: {e}"))?;
        let connection = tokio::time::timeout(HANDSHAKE, connecting)
            .await
            .map_err(|_| "quic: no handshake in time".to_owned())?
            .map_err(|e| format!("quic: {e}"))?;
        let (mut driver, sender) =
            h3::client::new(h3_quinn::Connection::new(connection.clone())).await.map_err(|e| format!("h3: {e}"))?;
        tokio::spawn(async move {
            let _ = driver.wait_idle().await;
        });
        yo_core::timing::note(&format!("quic: connected {:?}", started.elapsed()));
        *held = Some((connection.clone(), sender.clone()));
        Ok((connection, sender))
    }

    /// One UDP socket per line, bound once for its family.
    fn endpoint(&self, state: &Runtime, to: SocketAddr) -> Result<quinn::Endpoint, String> {
        let mut held = state.endpoint.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(endpoint) = held.as_ref().filter(|e| e.local_addr().is_ok_and(|a| a.is_ipv6() == to.is_ipv6())) {
            return Ok(endpoint.clone());
        }
        let local: SocketAddr = if to.is_ipv6() { "[::]:0" } else { "0.0.0.0:0" }.parse().map_err(|_| "quic: bind")?;
        let endpoint = quinn::Endpoint::client(local).map_err(|e| format!("quic: {e}"))?;
        *held = Some(endpoint.clone());
        Ok(endpoint)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// `OFF` is the process's: the tests that make requests go one after the other.
    static ONE: Mutex<()> = Mutex::new(());

    fn tls() -> rustls::ClientConfig {
        rustls::ClientConfig::builder_with_provider(Arc::new(rustls::crypto::aws_lc_rs::default_provider()))
            .with_safe_default_protocol_versions()
            .unwrap()
            .with_root_certificates(rustls::RootCertStore::empty())
            .with_no_client_auth()
    }

    #[test]
    fn only_an_https_hub_gets_http3_without_0rtt() {
        assert!(Quic::new("http://127.0.0.1:8080", tls()).is_none());
        let quic = Quic::new("https://hub.example:8443", tls()).unwrap();
        assert_eq!((quic.host.as_str(), quic.port), ("hub.example", 8443));
        assert_eq!(quic.tls.alpn_protocols, [b"h3".to_vec()]);
        assert!(!quic.tls.enable_early_data);
    }

    #[test]
    fn no_quic_answer_turns_http3_off_with_nothing_sent() {
        let _one = ONE.lock().unwrap_or_else(|e| e.into_inner());
        OFF.store(false, Ordering::Relaxed);
        // Nobody listens on this UDP port: the handshake gets no answer.
        let port = std::net::UdpSocket::bind("127.0.0.1:0").unwrap().local_addr().unwrap().port();
        let quic = Quic::new(&format!("https://127.0.0.1:{port}"), tls()).unwrap();
        let started = std::time::Instant::now();
        let get = || quic.request_into("GET", "/", &[], &[], Duration::from_secs(5), 1024, &mut Vec::new(), false);
        let result = get();
        assert!(matches!(result, Err(Failed::Unreachable(_))));
        assert!(started.elapsed() < HANDSHAKE + Duration::from_secs(1));
        assert!(OFF.load(Ordering::Relaxed));
        assert!(matches!(get(), Err(Failed::Unreachable(_))));
    }

    /// A hub over HTTP/3 on this machine: answers `200`, and says of each request its `content-length` headers and how
    /// many bytes came.
    fn hub() -> (u16, rustls::ClientConfig, std::sync::mpsc::Receiver<(Vec<String>, usize)>) {
        let made = rcgen::generate_simple_self_signed(vec!["localhost".to_owned()]).unwrap();
        let cert = made.cert.der().clone();
        let key = rustls::pki_types::PrivatePkcs8KeyDer::from(made.signing_key.serialize_der());
        let provider = Arc::new(rustls::crypto::aws_lc_rs::default_provider());
        let mut server = rustls::ServerConfig::builder_with_provider(provider)
            .with_safe_default_protocol_versions()
            .unwrap()
            .with_no_client_auth()
            .with_single_cert(vec![cert.clone()], key.into())
            .unwrap();
        server.alpn_protocols = vec![b"h3".to_vec()];
        let crypto = quinn::crypto::rustls::QuicServerConfig::try_from(server).unwrap();
        let (told, seen) = std::sync::mpsc::channel();
        let (up, port) = std::sync::mpsc::channel();
        std::thread::spawn(move || {
            let runtime = tokio::runtime::Builder::new_multi_thread().worker_threads(1).enable_all().build().unwrap();
            runtime.block_on(async move {
                let config = quinn::ServerConfig::with_crypto(Arc::new(crypto));
                // Where `localhost` resolves first.
                let at = tokio::net::lookup_host(("localhost", 0)).await.unwrap().next().unwrap();
                let endpoint = quinn::Endpoint::server(config, at).unwrap();
                up.send(endpoint.local_addr().unwrap().port()).unwrap();
                while let Some(connecting) = endpoint.accept().await {
                    let connection = h3_quinn::Connection::new(connecting.await.unwrap());
                    let mut connection = h3::server::Connection::<_, Bytes>::new(connection).await.unwrap();
                    while let Ok(Some(resolver)) = connection.accept().await {
                        let (request, mut stream) = resolver.resolve_request().await.unwrap();
                        let lengths = request.headers().get_all(http::header::CONTENT_LENGTH).iter();
                        let lengths = lengths.map(|v| v.to_str().unwrap().to_owned()).collect();
                        let mut came = 0;
                        while let Some(chunk) = stream.recv_data().await.unwrap() {
                            came += chunk.remaining();
                        }
                        told.send((lengths, came)).unwrap();
                        stream.send_response(http::Response::new(())).await.unwrap();
                        stream.finish().await.unwrap();
                    }
                }
            });
        });
        let mut roots = rustls::RootCertStore::empty();
        roots.add(cert).unwrap();
        let client =
            rustls::ClientConfig::builder_with_provider(Arc::new(rustls::crypto::aws_lc_rs::default_provider()))
                .with_safe_default_protocol_versions()
                .unwrap()
                .with_root_certificates(roots)
                .with_no_client_auth();
        (port.recv().unwrap(), client, seen)
    }

    /// The hub takes a blob's upload only with its exact length named (spec 4.1, tickets), which HTTP/3 does not add by
    /// itself: a small photo's, a large one's; none for a request without a body, one only if the caller names it too.
    #[test]
    fn a_body_goes_with_its_length() {
        let _one = ONE.lock().unwrap_or_else(|e| e.into_inner());
        OFF.store(false, Ordering::Relaxed);
        let (port, tls, seen) = hub();
        let quic = Quic::new(&format!("https://localhost:{port}"), tls).unwrap();
        let named = [("content-length".to_owned(), "3".to_owned())];
        for (method, size, headers) in [
            ("PUT", 20_000, &[][..]),
            ("PUT", 512_000, &[]),
            ("PUT", 9_000_000, &[]),
            ("GET", 0, &[]),
            ("PUT", 3, &named),
        ] {
            let body = vec![7u8; size];
            let sent =
                quic.request_into(method, "/x", headers, &body, Duration::from_secs(30), 1024, &mut Vec::new(), false);
            let status = sent.map(|(status, _)| status).map_err(|f| match f {
                Failed::Unreachable(e) | Failed::Broken(e) => e,
            });
            assert_eq!(status, Ok(200));
            let expected = if size == 0 { vec![] } else { vec![size.to_string()] };
            assert_eq!(seen.recv_timeout(Duration::from_secs(5)).unwrap(), (expected, size));
        }
    }
}
