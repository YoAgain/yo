//! The account's state directory (the same as YoGPT's before: `account`, `key`, `state.sqlite`, all 0600, in a 0700
//! directory), the hub connection, and opening or registering the account in it.

use crate::Failure;
use rustls_platform_verifier::Verifier;
use std::io::{Read, Write};
use std::os::unix::fs::{DirBuilderExt, FileTypeExt, MetadataExt, OpenOptionsExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{Duration, Instant};
use yo_core::relay::{Relay, Relayed, HEADER_HOST};
use yo_core::statedb::{DbStore, Loaded, StateDb};
use yo_core::{Client, Error, Push, Response, Transport};

/// An answer from the hub, at most: a full inbox fetch (100 envelopes of at most 65 KiB) fits.
const MAX_RESPONSE: u64 = 16 << 20;

/// A PING frame keeps each pool warm for the first Yo after a pause, without a hub request or sharing connections (spec 1.1).
const KEEPALIVE: Duration = Duration::from_secs(20);

/// The build's UTC minute (YYYYMMDDHHMM, `YO_BUILD`).
const BUILD: &str = match option_env!("YO_BUILD") {
    Some(build) => build,
    None => "0",
};

/// Its `Yo-App` (OyIP 4.1, YoIP 4.1), as the apps name theirs: "yo/cli/BUILD VERSION", in this one place. It names
/// the app only: an account is a bot by its bot marker (`yo bot on`, `yo signup` without --human), never by the CLI.
fn app_header() -> String {
    format!("yo/cli/{BUILD} {}", crate::VERSION)
}

/// Where the account lives and how its hub is reached: flags, else the environment (`YO_STATE`, `YO_HUB`, `YO_NETWORK`,
/// `YO_TRUST_ROOTS`, `YO_ZK_PARAMS`; lists comma separated). `YO_RECOVERY_LOOKUPS` only from the environment.
#[derive(Clone)]
pub struct Config {
    pub state: PathBuf,
    pub hub: Option<String>,
    /// The network's name where the hub's host is not it (`--network`, `YO_NETWORK`; else known by its trust roots).
    pub network: Option<String>,
    /// The hub's sender-certificate trust roots (spec 4.1): without one no sealed Yo opens.
    pub trust_roots: Vec<[u8; 32]>,
    /// The hub's zkgroup public params (spec 3.4): without them no group.
    pub zk_params: Option<Vec<u8>>,
    /// Roster lookups a day for messages from a replaced phone (`YO_RECOVERY_LOOKUPS`; else the core's 10): a bot the
    /// hub does not limit raises it, or messages from users with new phones wait for days.
    pub recovery_lookups: Option<u32>,
    /// The hub's OHTTP key configs (`--ohttp-key`, `YO_OHTTP_KEYS`): else those the core pins for the hub.
    pub ohttp_keys: Vec<Vec<u8>>,
    /// `YO_SMALL_ENVELOPES=1`: seal to the small first bucket (spec 4.1), once receivers take it.
    pub small_envelopes: bool,
}

/// The flag that pinned the hub's signing key, until the hub signed its answers no more: scripts may still give it.
pub const HUB_KEY: &str = "--hub-key";

/// The flags of the account and its hub, each with a value.
pub const FLAGS: &[&str] =
    &["--state", "--profile", "--hub", "--network", HUB_KEY, "--trust-root", "--zk-params", "--ohttp-key"];

/// `$XDG_DATA_HOME/yo`, else `~/.local/share/yo`.
pub fn default_state() -> Option<String> {
    let env = |name: &str| std::env::var(name).ok().filter(|v| !v.trim().is_empty());
    env("XDG_DATA_HOME").map(|d| format!("{d}/yo")).or_else(|| env("HOME").map(|h| format!("{h}/.local/share/yo")))
}

fn key32(what: &str, text: &str) -> Result<[u8; 32], Failure> {
    oyip::unb64(text.trim())
        .ok()
        .and_then(|k| k.try_into().ok())
        .ok_or_else(|| Failure::usage(format!("{what}: 32 bytes, base64url")))
}

/// `--profile NAME` (YO_PROFILE): an account of its own under the default directory, `profiles/NAME`.
pub fn profile_state(name: &str) -> Result<String, Failure> {
    let ok = !name.is_empty()
        && !name.starts_with('.')
        && name.chars().all(|c| c.is_ascii_alphanumeric() || matches!(c, '_' | '-' | '.'));
    if !ok {
        return Err(Failure::usage("--profile NAME: letters, digits, _ - ."));
    }
    let base = default_state().ok_or_else(|| Failure::usage("no home folder for --profile: use --state DIR"))?;
    Ok(format!("{base}/profiles/{name}"))
}

/// The profile a state directory is, if it is one (`…/profiles/NAME`).
pub fn profile_of(state: &Path) -> Option<String> {
    let parent = state.parent()?;
    let name = state.file_name()?.to_string_lossy().into_owned();
    (parent.file_name()? == "profiles").then_some(name)
}

/// `YO_RECOVERY_LOOKUPS`: a number of lookups a day.
fn lookups(text: &str) -> Result<u32, Failure> {
    text.trim().parse().map_err(|_| Failure::usage("YO_RECOVERY_LOOKUPS: a number"))
}

impl Config {
    /// The global flags before the command (`--state`, `--hub`, `--trust-root`, `--zk-params`), the environment for
    /// those not given; the rest of the arguments.
    pub fn parse(args: &[String]) -> Result<(Config, &[String]), Failure> {
        Config::parse_with(args, &|name| std::env::var(name).ok())
    }

    /// `parse` with the environment `var` says (`yo serve`: each account's own, as its service gives it).
    pub fn parse_with<'a>(
        args: &'a [String],
        var: &dyn Fn(&str) -> Option<String>,
    ) -> Result<(Config, &'a [String]), Failure> {
        let env = |name: &str| var(name).filter(|v| !v.trim().is_empty());
        let list = |name: &str| -> Vec<String> {
            env(name)
                .map(|v| v.split([',', ' ']).filter(|s| !s.is_empty()).map(str::to_owned).collect())
                .unwrap_or_default()
        };
        let (mut state, mut hub) = (env("YO_STATE"), env("YO_HUB"));
        let mut network = env("YO_NETWORK");
        let mut profile = env("YO_PROFILE");
        let (mut trust_roots, mut zk, mut roots_given) = (Vec::new(), env("YO_ZK_PARAMS"), false);
        let mut i = 0;
        let mut ohttp_keys = Vec::new();
        let config = |text: &str| oyip::unb64(text.trim()).map_err(|_| Failure::usage("--ohttp-key: base64url"));
        while let Some(flag) = args.get(i).filter(|a| a.starts_with("--")) {
            let value = args.get(i + 1).ok_or_else(|| Failure::usage(format!("{flag}: missing value")))?.clone();
            match flag.as_str() {
                "--state" => state = Some(value),
                "--profile" => profile = Some(value),
                "--hub" => hub = Some(value),
                "--network" => network = Some(value),
                HUB_KEY => {} // from before, ignored (`main` says so)
                "--trust-root" => (roots_given, _) = (true, trust_roots.push(key32("--trust-root", &value)?)),
                "--zk-params" => zk = Some(value),
                "--ohttp-key" => ohttp_keys.push(config(&value)?),
                _ => return Err(Failure::usage(format!("unknown flag {flag}"))),
            }
            i += 2;
        }
        let hub = hub.unwrap_or_else(|| crate::pins::DEFAULT_HUB.to_owned());
        let pins = crate::pins::for_hub(&hub);
        if !roots_given {
            trust_roots =
                list("YO_TRUST_ROOTS").iter().map(|k| key32("YO_TRUST_ROOTS", k)).collect::<Result<_, _>>()?;
        }
        let network = match (network.map(|name| name.trim().to_ascii_lowercase()), pins) {
            // A known hub is its own network, whatever a script's environment says of another.
            (Some(name), Some(pins)) if name != pins.host => {
                return Err(Failure::usage(format!("--network: {} is a network of its own", pins.host)));
            }
            (Some(name), _) => {
                yo_core::vault::VaultScope::new(&name, "yo")
                    .map_err(|_| Failure::usage("--network NAME: the hub's public host, such as hub.justyo.app"))?;
                Some(name)
            }
            (None, Some(_)) => None,
            (None, None) => crate::pins::network_of(&trust_roots).map(str::to_owned),
        };
        // A known hub (live or dev) without pins given: those the apps pin.
        if let Some(pins) = pins {
            if trust_roots.is_empty() {
                trust_roots = pins.trust_roots.iter().map(|k| key32("pin", k)).collect::<Result<_, _>>()?;
            }
            if zk.is_none() {
                zk = Some(pins.zk_params.to_owned());
            }
        }
        let zk_params = match zk {
            Some(p) => Some(oyip::unb64(p.trim()).map_err(|_| Failure::usage("--zk-params: base64url"))?),
            None => None,
        };
        if ohttp_keys.is_empty() {
            ohttp_keys = list("YO_OHTTP_KEYS").iter().map(|k| config(k)).collect::<Result<_, _>>()?;
        }
        let small_envelopes = env("YO_SMALL_ENVELOPES").is_some_and(|v| v.trim() == "1");
        let recovery_lookups = env("YO_RECOVERY_LOOKUPS").as_deref().map(lookups).transpose()?;
        // --state (YO_STATE) wins over --profile (YO_PROFILE).
        let state = match (state, profile) {
            (Some(state), _) => Some(state),
            (None, Some(name)) => Some(profile_state(&name)?),
            (None, None) => None,
        };
        let state = state
            .or_else(default_state)
            .ok_or_else(|| Failure::usage("no account folder: use --state DIR or YO_STATE"))?;
        let hub = Some(hub.trim_end_matches('/').to_owned());
        let state = state.into();
        let config =
            Config { state, hub, network, trust_roots, zk_params, recovery_lookups, ohttp_keys, small_envelopes };
        Ok((config, &args[i..]))
    }

    pub fn control(&self) -> PathBuf {
        control_path(&self.state, std::env::var_os("XDG_RUNTIME_DIR").as_deref().map(Path::new))
    }
}

/// Long state paths share a short socket name across processes.
fn control_path(state: &Path, runtime: Option<&Path>) -> PathBuf {
    let default = state.join("control.sock");
    let Ok(state) = state.canonicalize() else { return default };
    let canonical = state.join("control.sock");
    if canonical.as_os_str().len() <= 100 {
        return canonical;
    }
    unsafe extern "C" {
        fn geteuid() -> u32;
    }
    // SAFETY: POSIX geteuid has no arguments or preconditions.
    let uid = unsafe { geteuid() };
    let dir = match runtime.filter(|p| !p.as_os_str().is_empty()) {
        Some(runtime) => runtime.join("yo"),
        None => {
            let Ok(meta) = state.metadata() else { return default };
            std::env::temp_dir().join(format!("yo-{}", meta.uid()))
        }
    };
    if let Err(e) = std::fs::DirBuilder::new().mode(0o700).create(&dir) {
        if e.kind() != std::io::ErrorKind::AlreadyExists {
            return default;
        }
    }
    let private = dir.symlink_metadata().is_ok_and(|m| m.is_dir() && m.uid() == uid && m.mode() & 0o077 == 0);
    if private {
        let hash = state
            .as_os_str()
            .as_encoded_bytes()
            .iter()
            .fold(0xcbf29ce484222325u64, |hash, b| (hash ^ u64::from(*b)).wrapping_mul(0x100000001b3));
        dir.join(format!("{hash:016x}.sock"))
    } else {
        default
    }
}

/// A line of its own for signed and for anonymous requests, each with its pool and TLS session cache (spec 1.1).
/// One client per line, built on its first request: HTTP/3 first, HTTP/2 when UDP does not get through.
struct Line {
    base: String,
    client: OnceLock<Result<reqwest::blocking::Client, String>>,
    quic: OnceLock<Option<crate::quic::Quic>>,
    /// The nearest node's host (Oy spec 4.1 Relay), if this line may use one, and HTTP/3 to the one used last.
    relay: Option<Arc<Relay>>,
    relayed: Mutex<Option<(String, Arc<Option<crate::quic::Quic>>)>>,
}

/// A line whose wrapped requests go to the nearest node once the hub named it, as the apps' (`relay::Relayed`): the
/// shared host hands each request to any node of the mesh, an ocean away from the last one's. A blob's download
/// stays with the shared host, streamed.
struct Near {
    line: Arc<Line>,
    relayed: Relayed,
}

impl Near {
    fn new(line: Line, relay: Arc<Relay>) -> Near {
        let line = Arc::new(Line { relay: Some(relay.clone()), ..line });
        Near { relayed: Relayed::new(line.clone(), relay), line }
    }
}

impl Transport for Near {
    fn request(&self, method: &str, path: &str, headers: &[(String, String)], body: &[u8]) -> Result<Response, String> {
        self.relayed.request(method, path, headers, body)
    }

    fn request_headers(
        &self,
        method: &str,
        path: &str,
        headers: &[(String, String)],
        body: &[u8],
    ) -> Result<(Response, Vec<(String, String)>), String> {
        self.relayed.request_headers(method, path, headers, body)
    }

    fn warm(&self) {
        self.line.warm();
    }

    fn get_into(&self, path: &str, sink: &mut dyn Write) -> Result<u16, String> {
        self.line.get_into(path, sink)
    }
}

/// Load the system roots once. Each line builds its own config for a separate TLS session cache (spec 1.1).
fn line_tls() -> Result<rustls::ClientConfig, String> {
    static VERIFIER: OnceLock<Result<Arc<Verifier>, String>> = OnceLock::new();
    let provider = Arc::new(rustls::crypto::aws_lc_rs::default_provider());
    let verifier = VERIFIER
        .get_or_init(|| Verifier::new(provider.clone()).map(Arc::new).map_err(|e| format!("http: {e}")))
        .clone()?;
    let mut tls = rustls::ClientConfig::builder_with_provider(provider)
        .with_safe_default_protocol_versions()
        .map_err(|e| format!("http: {e}"))?
        .dangerous()
        .with_custom_certificate_verifier(verifier)
        .with_no_client_auth();
    tls.alpn_protocols = vec!["h2".into(), "http/1.1".into()];
    Ok(tls)
}

impl Transport for Line {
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
        let mut answer = Vec::new();
        let (status, headers) = self.send_into(method, path, headers, body, &mut answer, false)?;
        Ok((Response { status, body: answer }, headers))
    }

    /// The connection, and one request naming nobody (the hub's features, as the apps' checks): the front answers the
    /// first request on a connection slower, so the first Yo pays neither that nor the handshake. The nearest node's
    /// connection, which the first Yo takes; its name is asked for first when it is not known yet.
    fn warm(&self) {
        let path = oyip::net::api::FEATURES_PATH;
        let near = || self.relay.as_ref().and_then(|relay| relay.current(Instant::now()));
        if near().is_none() {
            let Ok((_, headers)) = self.request_headers("GET", path, &[], &[]) else { return };
            if let Some(relay) = &self.relay {
                relay.learn(&headers);
            }
        }
        if let Some(host) = near() {
            let _ = self.request_headers("GET", path, &[(HEADER_HOST.to_owned(), host)], &[]);
        }
    }

    fn get_into(&self, path: &str, sink: &mut dyn Write) -> Result<u16, String> {
        self.send_into("GET", path, &[], &[], sink, true).map(|(status, _)| status)
    }
}

impl Line {
    fn new(base: String) -> Self {
        Self { base, client: OnceLock::new(), quic: OnceLock::new(), relay: None, relayed: Mutex::default() }
    }

    /// HTTP/3 to the nearest node `host`, whose URL is `base`: kept while the hub names that one.
    fn quic_to(&self, host: &str, base: &str) -> Arc<Option<crate::quic::Quic>> {
        let mut relayed = self.relayed.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        match relayed.as_ref() {
            Some((of, quic)) if of == host => quic.clone(),
            _ => {
                let quic = Arc::new(line_tls().ok().and_then(|tls| crate::quic::Quic::new(base, tls)));
                *relayed = Some((host.to_owned(), quic.clone()));
                quic
            }
        }
    }

    /// A request, its answer's body into `sink` as it comes (a blob's: never held whole); with `ok_only` only a
    /// `200`'s. At most `MAX_RESPONSE`. To the host `HEADER_HOST` names, which is never sent.
    #[allow(clippy::too_many_arguments)]
    fn send_into(
        &self,
        method: &str,
        path: &str,
        headers: &[(String, String)],
        body: &[u8],
        sink: &mut dyn Write,
        ok_only: bool,
    ) -> Result<(u16, Vec<(String, String)>), String> {
        let (named, headers): (Vec<_>, Vec<_>) = headers.iter().cloned().partition(|(name, _)| name == HEADER_HOST);
        let headers = headers.as_slice();
        let near = named.first().map(|(_, host)| (host, at_host(&self.base, host)));
        let base = near.as_ref().map_or(&self.base, |(_, base)| base);
        let to_near = near.as_ref().map(|(host, base)| self.quic_to(host, base));
        let shared = || line_tls().ok().and_then(|tls| crate::quic::Quic::new(&self.base, tls));
        let quic = to_near.as_deref().unwrap_or_else(|| self.quic.get_or_init(shared));
        if let Some(quic) = quic {
            let started = std::time::Instant::now();
            let mut written = Counted { sink: &mut *sink, written: 0 };
            let answer = quic.request_into(
                method,
                path,
                headers,
                body,
                time_for(body.len()),
                MAX_RESPONSE,
                &mut written,
                ok_only,
            );
            match answer {
                Ok(answer) => {
                    yo_core::timing::note(&format!(
                        "http {method} {} HTTP/3.0 {:?}",
                        yo_core::timing::route(path),
                        started.elapsed()
                    ));
                    return Ok(answer);
                }
                // Part of the answer went into the sink already: not again over HTTP/2.
                Err(crate::quic::Failed::Unreachable(error)) if written.written > 0 => return Err(error),
                Err(crate::quic::Failed::Broken(error)) => return Err(error),
                Err(crate::quic::Failed::Unreachable(error)) => {
                    yo_core::timing::note(&format!("http3 off, HTTP/2: {error}"));
                }
            }
        }
        let client = self
            .client
            .get_or_init(|| {
                reqwest::blocking::Client::builder()
                    .tls_backend_preconfigured(line_tls()?)
                    .pool_idle_timeout(None)
                    .http2_keep_alive_interval(Some(KEEPALIVE))
                    .http2_keep_alive_while_idle(true)
                    .http2_keep_alive_timeout(Duration::from_secs(10))
                    .tcp_keepalive(KEEPALIVE)
                    .build()
                    .map_err(|e| format!("http: {e}"))
            })
            .as_ref()
            .map_err(Clone::clone)?;
        let url = format!("{base}{path}");
        let mut request = client.request(method.parse().map_err(|_| "method")?, url).body(body.to_vec());
        request = request.timeout(time_for(body.len()));
        for (name, value) in headers {
            request = request.header(name, value);
        }
        // Without the URL: a blob's path is its capability (spec 4.3), never for an error or a log.
        let started = std::time::Instant::now();
        let response = request.send().map_err(|e| {
            if e.is_timeout() {
                "no answer in time".to_owned()
            } else if e.is_connect() {
                "no connection".to_owned()
            } else {
                e.without_url().to_string()
            }
        })?;
        let status = response.status().as_u16();
        let told = crate::quic::readable(response.headers());
        yo_core::timing::note(&format!(
            "http {method} {} {:?} {:?}",
            yo_core::timing::route(path),
            response.version(),
            started.elapsed()
        ));
        if ok_only && status != 200 {
            return Ok((status, told));
        }
        let taken = std::io::copy(&mut response.take(MAX_RESPONSE + 1), sink).map_err(|_| "the answer broke off")?;
        if taken > MAX_RESPONSE {
            return Err("answer too large".into());
        }
        Ok((status, told))
    }
}

/// How long a request may take: a minute, and for its body as long as a line of 0.25 Mbit/s needs (a video passed on);
/// at most the 300 s the hub gives an upload.
fn time_for(body: usize) -> Duration {
    Duration::from_secs((60 + body as u64 / 31_250).min(300))
}

/// The hub's URL `base` with its host swapped for `host`; the scheme and the port stay.
fn at_host(base: &str, host: &str) -> String {
    let (scheme, rest) = base.split_once("://").unwrap_or(("https", base));
    let port = rest.split('/').next().and_then(|at| at.rsplit_once(':')).map(|(_, port)| format!(":{port}"));
    format!("{scheme}://{host}{}", port.unwrap_or_default())
}

/// A sink that counts what went into it.
struct Counted<'a> {
    sink: &'a mut dyn Write,
    written: u64,
}

impl Write for Counted<'_> {
    fn write(&mut self, bytes: &[u8]) -> std::io::Result<usize> {
        let n = self.sink.write(bytes)?;
        self.written += n as u64;
        Ok(n)
    }

    fn flush(&mut self) -> std::io::Result<()> {
        self.sink.flush()
    }
}

/// How often a long-running process or repeated CLI command re-asks `/.well-known/yo-hub` for `group_send`.
pub(crate) const FEATURES_REFRESH: Duration = Duration::from_secs(24 * 3600);

/// The hub's vault mode for this build (`/.well-known/yo-hub`, direct: OHTTP carries only `/v1/`): None not shown.
pub(crate) fn vault_mode(config: &Config) -> Option<bool> {
    let base = config.hub.clone()?;
    yo_core::Client::vault_mode(&Line::new(base)).ok().flatten()
}

/// The most members of a group as the hub names it (`/.well-known/yo-hub`): None not answered.
pub(crate) fn group_size(config: &Config) -> Option<usize> {
    let base = config.hub.clone()?;
    yo_core::Client::hub_group_size(&Line::new(base)).ok()
}

/// Whether the hub takes one message for several accounts of a group (`/.well-known/yo-hub`): None not answered.
pub(crate) fn group_send(config: &Config) -> Option<bool> {
    let base = config.hub.clone()?;
    yo_core::Client::hub_group_send(&Line::new(base)).ok()
}

/// Refreshes `group_send` for a one-shot CLI group send when not asked in the last 24 hours or after a hub change.
/// Asks the hub without holding `client`.
pub(crate) fn refresh_group_send_if_due(config: &Config, client: &Mutex<Client>) {
    let Some(hub) = config.hub.as_deref() else { return };
    let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map_or(0, |d| d.as_secs());
    let path = config.state.join("group-send");
    let fresh = std::fs::read_to_string(&path).ok().is_some_and(|text| {
        let mut parts = text.trim().splitn(2, ' ');
        let at = parts.next().and_then(|s| s.parse::<u64>().ok());
        let saved_hub = parts.next();
        at.is_some_and(|at| now.saturating_sub(at) < FEATURES_REFRESH.as_secs()) && saved_hub == Some(hub)
    });
    if fresh {
        return;
    }
    let Some(on) = group_send(config) else { return };
    let _ = client.lock().unwrap_or_else(std::sync::PoisonError::into_inner).set_group_send(on);
    let _ = write_private(&path, format!("{now} {hub}\n").as_bytes());
}

pub(crate) fn transport(config: &Config) -> Result<Arc<dyn Transport>, Failure> {
    let base = config.hub.clone().ok_or_else(|| Failure::usage("no hub: use --hub URL or YO_HUB"))?;
    yo_core::timing::note("transport: building");
    // The nearest node is kept beside the account, for the next `yo` to go there at once.
    let store = (!config.state.as_os_str().is_empty()).then(|| config.state.join("relay"));
    let relay = Arc::new(Relay::new(&base, store));
    let near = |base| Near::new(Line::new(base), relay.clone());
    let (signed, anonymous) = (near(base.clone()), near(base));
    // Oblivious HTTP (spec 4.1), never direct requests: the hub refuses them.
    let keys = match config.ohttp_keys.is_empty() {
        true => yo_core::ohttp::pinned(&signed.line.base),
        false => config.ohttp_keys.clone(),
    };
    // None pinned for this hub: every request fails (never direct), until `--ohttp-key` is given.
    yo_core::timing::note("transport: built");
    let ohttp = yo_core::ohttp::Ohttp::new(Arc::new(signed), Arc::new(anonymous), keys).with_app(&app_header());
    Ok(Arc::new(Named(ohttp)))
}

/// Its build on a signed request (spec 4.1), inside the wrapping only: the TLS proxy sees no app and no version.
struct Named(yo_core::ohttp::Ohttp);

impl Transport for Named {
    fn authenticated(&self) -> bool {
        self.0.authenticated()
    }

    fn warm(&self) {
        self.0.warm();
    }

    fn get_into(&self, path: &str, sink: &mut dyn Write) -> Result<u16, String> {
        self.0.get_into(path, sink)
    }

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
        let mut headers = headers.to_vec();
        if headers.iter().any(|(name, _)| name.eq_ignore_ascii_case("yo-device")) {
            headers.push((oyip::net::api::HEADER_APP.to_owned(), app_header()));
        }
        self.0.request_headers(method, path, &headers, body)
    }
}

/// Writes beside the file, then renames, then syncs the directory: a crash leaves the old one or the new one.
fn write_private(path: &Path, bytes: &[u8]) -> std::io::Result<()> {
    let tmp = path.with_extension("tmp");
    let mut file = std::fs::OpenOptions::new().write(true).create(true).truncate(true).mode(0o600).open(&tmp)?;
    file.write_all(bytes)?;
    file.sync_all()?;
    std::fs::rename(tmp, path)?;
    std::fs::File::open(path.parent().unwrap_or(Path::new(".")))?.sync_all()
}

/// 32 bytes kept in `path`, made at random the first time when `make`.
fn secret(path: &Path, make: bool) -> Result<Option<[u8; 32]>, Failure> {
    let io = |e: std::io::Error| Failure::new(format!("{}: {e}", path.display()));
    match std::fs::read(path) {
        Ok(bytes) => bytes.try_into().map(Some).map_err(|_| Failure::new(format!("{}: not 32 bytes", path.display()))),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound && make => {
            let mut bytes = [0u8; 32];
            getrandom::fill(&mut bytes).map_err(|e| Failure::new(e.to_string()))?;
            write_private(path, &bytes).map_err(io)?;
            Ok(Some(bytes))
        }
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(None),
        Err(error) => Err(io(error)),
    }
}

/// The account, open, and the directory's lock: one process per directory, held as long as the client lives.
pub struct Opened {
    pub client: Client,
    pub _lock: std::fs::File,
}

/// What opening found.
pub enum Open {
    Opened(Box<Opened>),
    /// Another process (a `yo listen`, or another command) has the directory.
    Busy,
}

/// The directory's lock, its account secret if it has one, and its state key.
type Locked = (std::fs::File, Option<[u8; 32]>, [u8; 32]);

/// The directory, locked, and its two secrets (made only when `make`); `None` when another process has it.
fn lock(config: &Config, make: bool) -> Result<Option<Locked>, Failure> {
    let dir = &config.state;
    let io = |e: std::io::Error| Failure::new(format!("{}: {e}", dir.display()));
    private_dir(dir).map_err(io)?;
    let Some(lock) = directory_lock(dir)? else { return Ok(None) };
    let account = secret(&dir.join("account"), make)?;
    let Some(key) = secret(&dir.join("key"), make || account.is_some())? else { return Err(Failure::not_registered()) };
    Ok(Some((lock, account, key)))
}

fn directory_lock(dir: &Path) -> Result<Option<std::fs::File>, Failure> {
    let path = dir.join("lock");
    let io = |e| Failure::new(format!("{}: {e}", path.display()));
    let lock =
        std::fs::OpenOptions::new().write(true).create(true).truncate(false).mode(0o600).open(&path).map_err(io)?;
    match lock.try_lock() {
        // Signout can unlink the lock between open and try_lock.
        Ok(()) if lock.metadata().map_err(io)?.nlink() > 0 => Ok(Some(lock)),
        Ok(()) | Err(std::fs::TryLockError::WouldBlock) => Ok(None),
        Err(std::fs::TryLockError::Error(e)) => Err(io(e)),
    }
}

pub const SIGNOUT_PROMPT: &str =
    "Sign out on this device? Its account files are deleted.\nTo sign in again you need your Recovery Key or another \
     device.\nYour account stays: you can delete it in the app.";

/// Signs out: this device leaves the account at the hub, then its files go. The hub out of reach: nothing is deleted
/// (the device would stay in the account, each Yo copied for it) and the failure says so; `local`: the files alone.
/// An account that does not open here (damaged, gone at the hub) is signed out all the same.
pub fn signout_everywhere(config: &Config, local: bool) -> Result<(), Failure> {
    if !local && has_account(config) {
        let left = match open(config) {
            Ok(Open::Busy) => return Err(Failure::new("stop yo listen first")),
            Ok(Open::Opened(mut opened)) => opened.client.leave(),
            Err(failure) if failure.retryable => return Err(Failure { error: SIGNOUT_OFFLINE.into(), ..failure }),
            Err(_) => Ok(false),
        };
        match left {
            Err(error) if yo_core::retryable(&error) => {
                return Err(Failure { error: SIGNOUT_OFFLINE.into(), ..Failure::from(error) });
            }
            // Gone there, or it stays (the account's only device, an older hub): signed out here.
            _ => {}
        }
    }
    signout(config)
}

/// Why a sign-out did not happen.
pub const SIGNOUT_OFFLINE: &str =
    "not signed out: the hub can't be reached to remove this device (yo signout --yes --local deletes the files only)";

/// Deletes the account's files here.
pub fn signout(config: &Config) -> Result<(), Failure> {
    if !config.state.try_exists().map_err(|e| Failure::new(e.to_string()))? {
        return Ok(());
    }
    let _lock = directory_lock(&config.state)?.ok_or_else(|| Failure::new("stop yo listen first"))?;
    let remove = |path: &Path| match std::fs::remove_file(path) {
        Ok(()) => Ok(()),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(()),
        Err(e) => Err(Failure::new(format!("{}: {e}", path.display()))),
    };
    let socket = config.control();
    if socket.symlink_metadata().is_ok_and(|m| m.file_type().is_socket()) {
        if std::os::unix::net::UnixStream::connect(&socket).is_ok() {
            return Err(Failure::new("stop yo listen first"));
        }
        remove(&socket)?;
    }
    for name in [
        "state.sqlite-wal",
        "state.sqlite-shm",
        "state.sqlite-journal",
        "state.sqlite",
        "state",
        "state.v2",
        "state.old",
        "removed.tmp",
        "removed",
        "group-send.tmp",
        "group-send",
        "fetched.tmp",
        crate::fetch::FETCHED,
        "requests.tmp",
        crate::fetch::REQUESTS,
        "replaced.tmp",
        crate::commands::REPLACED,
        "recovery.tmp",
        "recovery",
        "key.tmp",
        "key",
        "account.tmp",
        "account",
        "lock",
    ] {
        remove(&config.state.join(name))?;
    }
    Ok(())
}

/// The database, with the state file of the build before it taken in.
fn database(config: &Config, key: [u8; 32]) -> Result<Arc<StateDb>, Failure> {
    let path = config.state.join("state.sqlite");
    let db = StateDb::open_fresh(&path, key, Arc::new(|_| {})).map_err(|e| Failure::new(format!("state: {e}")))?;
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o600))
        .map_err(|e| Failure::new(format!("{}: {e}", path.display())))?;
    let db = Arc::new(db);
    take_old_state(&db, &config.state.join("state"), key).map_err(|e| Failure::new(format!("the state file: {e}")))?;
    Ok(db)
}

/// The state file of the build before the database, taken in offline as it is (same device, sessions, outbox) and
/// kept beside as `state.v2`, never read again (rollback: README).
fn take_old_state(db: &Arc<StateDb>, old: &Path, key: [u8; 32]) -> Result<(), String> {
    if !old.exists() {
        return Ok(());
    }
    if db.word().map_err(|e| e.to_string())?.is_none() {
        let blob = std::fs::read(old).map_err(|e| e.to_string())?;
        let (state, records) =
            yo_core::migrations::keychain_v1::read_state::<yo_core::Content>(&blob, &key).map_err(|e| e.to_string())?;
        yo_core::Store::save_state(&DbStore::new(db.clone(), None, None), &state, records)?;
    }
    std::fs::rename(old, old.with_extension("v2")).map_err(|e| e.to_string())
}

/// The pins and Yo's receipts, and for `listen --drain-media` no media keys kept.
fn configure(client: &mut Client, config: &Config) -> Result<(), Failure> {
    yo_core::set_receipts(client);
    client.set_trust_roots(config.trust_roots.clone());
    if let Some(lookups) = config.recovery_lookups {
        client.set_recovery_lookups_per_day(lookups);
    }
    client.set_small_envelopes(config.small_envelopes);
    if let Some(params) = &config.zk_params {
        client.set_zk_params(params).map_err(|e| Failure::new(format!("--zk-params: {e}")))?;
    }
    if let Some(scope) = vault_scope(config) {
        client.set_vault_scope(scope);
    }
    client.allow_vault_remake(network(config).as_deref() == Some(crate::pins::TEST_NETWORK));
    Ok(())
}

/// The network's name: the one given, else the hub's host. A service reaches the hub of its own node at `127.0.0.1`,
/// which is no network's name.
fn network(config: &Config) -> Option<String> {
    config.network.clone().or_else(|| config.hub.as_deref().and_then(crate::pins::host))
}

/// The network (as the apps pin it) and the app an account identity is bound to (Oy spec 2.6): an identity bound for
/// another is none here. None (no name of `a-z 0-9 . -`, e.g. an IPv6 address): no vault.
pub(crate) fn vault_scope(config: &Config) -> Option<yo_core::vault::VaultScope> {
    yo_core::vault::VaultScope::new(&network(config)?, "yo").ok()
}

/// Opens the registered account; a registration under way when it stopped is finished first.
pub fn open(config: &Config) -> Result<Open, Failure> {
    let note = yo_core::timing::note;
    note("open: begins");
    let Some((lock, _, key)) = lock(config, false)? else { return Ok(Open::Busy) };
    note("open: locked");
    let db = database(config, key)?;
    note("open: database");
    let transport = transport(config)?;
    // The sessions and identities stay in the database, read one at a time when used (this process alone has the
    // directory): a bot's account of thousands of contacts opens in a few MB.
    let (loaded, backing) = db.load_backed(&key).map_err(Failure::from)?;
    match loaded {
        Loaded::Newer { word, state, records } => {
            note("open: loaded");
            let (mut client, _) = Client::from_backed_snapshot(transport.clone(), *state, records, backing)?;
            note("open: client");
            let store = DbStore::new(db.clone(), Some(word), None);
            #[cfg(debug_assertions)]
            let store = crate::once::Dying(store);
            client.persist_to(Arc::new(store), key)?;
            note("open: persist_to");
            configure(&mut client, config)?;
            let was_registering = client.is_registering();
            yo_core::registration::finish_at_opening(&mut client, transport.as_ref(), &db)
                .map_err(|error| not_come_through(config, &db, error))?;
            if was_registering {
                record_registration(config, &mut client);
            } else {
                retry_own_device_cleanup(config, &mut client);
            }
            // A recovery key saved here before the vault (for its migration) goes at every opening once the vault holds
            // (issue #20), also for `yo listen`: the vault needs only its door's public half.
            if client.has_vault() {
                forget_recovery(config)?;
            }
            note("open: done");
            Ok(Open::Opened(Box::new(Opened { client, _lock: lock })))
        }
        _ => Err(Failure::not_registered()),
    }
}

/// The account as a guest of itself (`fetch`), how many events wait in it, and the directory's lock.
pub struct Guest {
    pub client: Client,
    pub held: usize,
    pub _lock: std::fs::File,
}

/// Opens the registered account as a guest: what it receives stays in the state, and it sends nothing. None: another
/// process has it, or its registration is not through. `over`: around its transport.
pub fn open_guest(
    config: &Config,
    over: impl FnOnce(Arc<dyn Transport>) -> Arc<dyn Transport>,
) -> Result<Option<Guest>, Failure> {
    let Some((lock, _, key)) = lock(config, false)? else { return Ok(None) };
    let db = database(config, key)?;
    let (loaded, backing) = db.load_backed(&key).map_err(Failure::from)?;
    let Loaded::Newer { word, state, records } = loaded else { return Ok(None) };
    let held = state.events.len() + state.handed.len();
    let transport = over(transport(config)?);
    let (mut client, _) = Client::from_backed_snapshot_as(transport, *state, records, backing, true)?;
    if client.is_registering() {
        return Ok(None);
    }
    client.persist_to(Arc::new(DbStore::new(db, Some(word), None)), key)?;
    configure(&mut client, config)?;
    Ok(Some(Guest { client, held, _lock: lock }))
}

/// Registers `username` in the directory: with its account secret if it has one (the same account, a new device).
/// Saved before it is sent (spec 4.2): a lost answer loses neither key nor prekeys, and `register` again finishes it.
/// A directory with a state it cannot open (no `key`, a wrong one, damaged) is refused without `force`: registering
/// there replaces the account's device and loses its sessions.
pub fn register(config: &Config, username: &str, force: bool) -> Result<Open, Failure> {
    register_with(config, username, force, None)
}

/// Whether the directory holds an account secret already (registered, or under way).
pub fn has_account(config: &Config) -> bool {
    config.state.join("account").exists()
}

/// Puts an existing account's secret (from a backup or a linked device) into a directory that has none yet, before
/// `register_with`: the same account, a new device.
pub fn put_account_secret(config: &Config, secret: &[u8; 32]) -> Result<(), Failure> {
    let dir = &config.state;
    let io = |e: std::io::Error| Failure::new(format!("{}: {e}", dir.display()));
    if has_account(config) {
        return Err(Failure::new("there is an account here already: use --profile NAME or --state DIR"));
    }
    private_dir(dir).map_err(io)?;
    write_private(&dir.join(SIGNING_IN), b"").map_err(io)?;
    write_private(&dir.join("account"), secret).map_err(io)
}

/// The hub's answer to a registration just made.
fn refused_here(config: &Config, db: &StateDb, error: Error) -> Failure {
    not_come_through(config, db, yo_core::registration::answered(db, error))
}

/// Beside an account secret `signin` brought here, until the hub took this device.
const SIGNING_IN: &str = "signing-in";

/// A registration here failed with `error`. Its state gone with it (`registration`): no later command finishes it, and
/// the secret a `signin` brought goes too, so the next one starts afresh. One that was here before stays, since it may be
/// the only copy.
fn not_come_through(config: &Config, db: &StateDb, error: Error) -> Failure {
    if !matches!(db.word(), Ok(None)) {
        return error.into();
    }
    if config.state.join(SIGNING_IN).exists() {
        for name in ["account", "recovery", SIGNING_IN] {
            let _ = std::fs::remove_file(config.state.join(name));
        }
    }
    let again = if has_account(config) { "yo signup with its name" } else { "yo signin" };
    let why = match &error {
        Error::DeviceLimit(devices) if devices.len() < 16 => {
            "the place of a device you removed is free after 10 minutes".to_owned()
        }
        Error::DeviceLimit(_) => {
            "your account has 16 devices: remove one on another device; without one at hand, sign in on a phone with \
            your passkey or recovery key (it takes the freed place, so remove one more there)"
                .to_owned()
        }
        Error::State => {
            return Failure {
                error: format!("the sign-in here did not go through: {again}"),
                ..Failure::not_registered()
            };
        }
        _ => return error.into(),
    };
    Failure::new(format!("{why}, then {again} again"))
}

/// A file of the directory, private (the recovery key).
pub fn write_file(config: &Config, name: &str, bytes: &[u8]) -> Result<(), Failure> {
    write_private(&config.state.join(name), bytes).map_err(|e| Failure::new(format!("{name}: {e}")))
}

pub fn read_file(config: &Config, name: &str) -> Option<Vec<u8>> {
    std::fs::read(config.state.join(name)).ok()
}

/// The recovery key saved here before the vault (for its migration, `yo recovery show`): gone once the account has a
/// vault, which keeps its door's public half only (issue #20): the key is the person's alone, shown once when made.
pub fn forget_recovery(config: &Config) -> Result<(), Failure> {
    for name in ["recovery.tmp", "recovery"] {
        match std::fs::remove_file(config.state.join(name)) {
            Err(e) if e.kind() != std::io::ErrorKind::NotFound => return Err(Failure::new(format!("{name}: {e}"))),
            _ => {}
        }
    }
    Ok(())
}

/// `register`, with the storage key of an account migrated from the old keys (a linked device's bundle names it).
pub fn register_with(config: &Config, username: &str, force: bool, legacy: Option<[u8; 32]>) -> Result<Open, Failure> {
    let dir = &config.state;
    let has_state = ["state.sqlite", "state", "state.v2"].iter().any(|file| dir.join(file).exists());
    if has_state && !dir.join("key").exists() && !force {
        return Err(Failure::new(
            "account data here but no key: put the key back, or --force to start over (replaces this device)",
        ));
    }
    let Some((lock, account, key)) = lock(config, true)? else { return Ok(Open::Busy) };
    let path = config.state.join("state.sqlite");
    let refused =
        || Failure::new("can't open the account data (wrong key?): --force sets it aside and replaces this device");
    // With `--force`, a state it cannot open is set aside as `state.old`: the account secret registers anew.
    let set_aside = || -> Result<Arc<StateDb>, Failure> {
        std::fs::rename(&path, config.state.join("state.old")).map_err(|e| Failure::new(e.to_string()))?;
        eprintln!("yo: can't open the account data; set aside as state.old, signing up again");
        database(config, key)
    };
    let transport = transport(config)?;
    let db = match database(config, key) {
        Err(_) if path.exists() && !force => return Err(refused()),
        Err(_) if path.exists() => {
            return register_new(config, lock, account, key, username, set_aside()?, transport, legacy);
        }
        db => db?,
    };
    let loaded = match db.load(None, &key) {
        Err(Error::State) if path.exists() && !force => return Err(refused()),
        Err(Error::State) if path.exists() => {
            drop(db);
            return register_new(config, lock, account, key, username, set_aside()?, transport, legacy);
        }
        loaded => loaded?,
    };
    match loaded {
        Loaded::Newer { word, state, records } => {
            let (mut client, _) = Client::from_snapshot(transport, *state, records, false)?;
            client.persist_to(Arc::new(DbStore::new(db.clone(), Some(word), None)), key)?;
            configure(&mut client, config)?;
            if !client.is_registering() {
                let name = client.username().unwrap_or("?").to_owned();
                return Err(Failure::new(format!("already signed up as {name}")));
            }
            client.finish_registration().map_err(|error| refused_here(config, &db, error))?;
            record_registration(config, &mut client);
            Ok(Open::Opened(Box::new(Opened { client, _lock: lock })))
        }
        _ => register_new(config, lock, account, key, username, db, transport, legacy),
    }
}

/// Registers this directory as a device of the account with `secret`, the client made by `make` (through a vault
/// door, or a v2 link into a vault, Oy spec 2.5, 2.6).
pub fn register_into(
    config: &Config,
    secret: &[u8; 32],
    make: impl FnOnce(Arc<dyn Transport>, Arc<DbStore>, [u8; 32]) -> Result<Client, Error>,
) -> Result<Open, Failure> {
    put_account_secret(config, secret)?;
    let Some((lock, _, key)) = lock(config, true)? else { return Ok(Open::Busy) };
    let db = database(config, key)?;
    // Read on demand from the start (Oy 0.7.0): a device linked to an account of thousands of friends keeps them in its
    // database, not in memory, as `open` does after a restart.
    let store = Arc::new(DbStore::new(db.clone(), None, None).read_on_demand());
    let mut client = make(transport(config)?, store, key).map_err(|error| refused_here(config, &db, error))?;
    configure(&mut client, config)?;
    record_registration(config, &mut client);
    Ok(Open::Opened(Box::new(Opened { client, _lock: lock })))
}

#[allow(clippy::too_many_arguments)]
fn register_new(
    config: &Config,
    lock: std::fs::File,
    account: Option<[u8; 32]>,
    key: [u8; 32],
    username: &str,
    db: Arc<StateDb>,
    transport: Arc<dyn Transport>,
    legacy: Option<[u8; 32]>,
) -> Result<Open, Failure> {
    // Read on demand from the start, as `register_into` and `open`.
    let store = Arc::new(DbStore::new(db.clone(), None, None).read_on_demand());
    let mut client =
        Client::register_username_saved(transport, store, key, username, account, legacy, None, Push::none(), None)
            .map_err(|error| refused_here(config, &db, error))?;
    configure(&mut client, config)?;
    record_registration(config, &mut client);
    Ok(Open::Opened(Box::new(Opened { client, _lock: lock })))
}

fn own_device_path(config: &Config) -> std::path::PathBuf {
    config.state.join("own-device")
}

/// Records this install's registration and best-effort removes its own previous never-fetched device of the same
/// account. Failures stay queued for the next start and are never shown.
fn record_registration(config: &Config, client: &mut Client) {
    let _ = std::fs::remove_file(config.state.join(SIGNING_IN));
    let path = own_device_path(config);
    let prev = yo_core::own_device::OwnDeviceRecord::load(&path);
    let id = yo_core::own_device::device_key_hex(&client.device_key());
    let mut record = yo_core::own_device::OwnDeviceRecord::on_registered(prev, client.user_id(), &id);
    let _ = record.save(&path);
    if !record.pending_remove.is_empty() {
        let _ = record.cleanup(client);
        let _ = record.save(&path);
    }
    // Nothing waits for a device just made.
    crate::fetch::note(config);
}

/// Marks this install's recorded device as having fetched the inbox at least once.
pub fn mark_own_device_fetched(config: &Config, client: &Client) {
    let path = own_device_path(config);
    let Some(mut record) = yo_core::own_device::OwnDeviceRecord::load(&path) else { return };
    let id = yo_core::own_device::device_key_hex(&client.device_key());
    if record.mark_fetched(client.user_id(), &id) {
        let _ = record.save(&path);
    }
}

fn retry_own_device_cleanup(config: &Config, client: &mut Client) {
    let path = own_device_path(config);
    let Some(mut record) = yo_core::own_device::OwnDeviceRecord::load(&path) else { return };
    if record.pending_remove.is_empty() || record.user_id != client.user_id() {
        return;
    }
    let _ = record.cleanup(client);
    let _ = record.save(&path);
}

/// The state directory: made private (0700) when this makes it; one that exists keeps its mode (a directory made
/// read-only stays so, and writing into it fails).
fn private_dir(dir: &std::path::Path) -> std::io::Result<()> {
    if dir.is_dir() {
        return Ok(());
    }
    std::fs::create_dir_all(dir)?;
    std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn signout_requires_the_lock_and_preserves_unknown_files() {
        let mut config = Config::parse(&[]).unwrap().0;
        config.state = std::env::temp_dir().join(format!("yo-signout-{}", yo_tests::random_u64()));
        std::fs::create_dir(&config.state).unwrap();
        let names =
            ["account", "key", "state.sqlite", "state.sqlite-wal", "recovery.tmp", "removed", "replaced", "notes"];
        for name in names {
            std::fs::write(config.state.join(name), b"example").unwrap();
        }
        let lock = directory_lock(&config.state).unwrap().unwrap();
        assert_eq!(signout(&config).unwrap_err().error, "stop yo listen first");
        assert!(names.iter().all(|n| config.state.join(n).exists()));
        drop(lock);
        signout(&config).unwrap();
        signout(&config).unwrap();
        assert_eq!(std::fs::read_dir(&config.state).unwrap().count(), 1);
        assert_eq!(std::fs::read(config.state.join("notes")).unwrap(), b"example");
        std::fs::remove_dir_all(config.state).unwrap();
    }

    #[test]
    fn long_state_uses_a_private_socket_directory() {
        let root = std::env::temp_dir().join(format!("yo-path-{}", yo_tests::random_u64()));
        let state = root.join("long".repeat(30));
        std::fs::create_dir_all(&state).unwrap();
        let dir = root.join("yo");
        let socket = control_path(&state, Some(&root));
        assert_eq!(socket.parent(), Some(dir.as_path()));
        assert_eq!(socket.file_name().unwrap().len(), 21);
        let alias = root.join("alias");
        std::os::unix::fs::symlink(&state, &alias).unwrap();
        assert_eq!(socket, control_path(&alias, Some(&root)));
        assert_eq!(dir.metadata().unwrap().mode() & 0o777, 0o700);
        assert_eq!(socket, control_path(&state.join("../").join(state.file_name().unwrap()), Some(&root)));
        std::fs::set_permissions(&dir, std::fs::Permissions::from_mode(0o750)).unwrap();
        assert_eq!(control_path(&state, Some(&root)), state.join("control.sock"));
        std::fs::remove_dir_all(root).unwrap();
    }

    /// The hub reads the CLI's `Yo-App` as the app `yo`, platform "cli", its build and its version.
    #[test]
    fn the_app_header_is_one_the_hub_reads() {
        let header = app_header();
        let (name, build, version) = oy_hub::config::app_header(&header).expect("a Yo-App the hub reads");
        assert_eq!((name, build.split('/').next(), version), (Some("yo"), Some("cli"), Some(crate::VERSION)));
    }

    /// The network of an account's identity: the hub's host; at another address (a service's `127.0.0.1`) that of the
    /// known hub whose trust roots are given. One of roots of its own is named by its host as ever.
    #[test]
    fn the_network_is_known_by_its_trust_roots() {
        let scope = |hub: &str, roots: &[&str]| {
            let (hub, roots) = (hub.to_owned(), roots.join(","));
            let var = |name: &str| match name {
                "YO_HUB" => Some(hub.clone()),
                "YO_TRUST_ROOTS" => Some(roots.clone()),
                "YO_STATE" => Some("/nowhere".into()),
                _ => None,
            };
            let (config, _) = Config::parse_with(&[], &var).unwrap();
            vault_scope(&config).unwrap().network
        };
        let own = oyip::b64(&yo_tests::trust_root());
        for pins in crate::pins::PINS {
            assert_eq!(scope("http://127.0.0.1:8080", pins.trust_roots), pins.host);
            assert_eq!(scope("http://127.0.0.1:8080", &pins.trust_roots[..1]), pins.host, "from before a new one");
            assert_eq!(scope("http://127.0.0.1:8080", &[pins.trust_roots[0], &own]), "127.0.0.1", "not its alone");
            assert_eq!(scope(&format!("https://{}", pins.host), &[&own]), pins.host);
        }
        assert_eq!(scope("http://127.0.0.1:8080", &[&own]), "127.0.0.1");
        assert_eq!(scope("http://127.0.0.1:8080", &[]), "127.0.0.1");
    }

    fn at(hub: String) -> Config {
        Config {
            state: PathBuf::new(),
            hub: Some(hub),
            network: None,
            trust_roots: Vec::new(),
            zk_params: None,
            recovery_lookups: None,
            ohttp_keys: vec![yo_tests::ohttp_config()],
            small_envelopes: false,
        }
    }

    /// Passes every connection on to `hub` and keeps what the client sent on it, as the TLS proxy sees it.
    fn watched(hub: &str) -> (String, Arc<std::sync::Mutex<Vec<u8>>>) {
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let base = format!("http://{}", listener.local_addr().unwrap());
        let seen = Arc::<std::sync::Mutex<Vec<u8>>>::default();
        let (hub, kept) = (hub.trim_start_matches("http://").to_owned(), seen.clone());
        std::thread::spawn(move || {
            for client in listener.incoming() {
                let (mut client, mut hub) = (client.unwrap(), std::net::TcpStream::connect(&hub).unwrap());
                let (mut answers, mut back) = (hub.try_clone().unwrap(), client.try_clone().unwrap());
                std::thread::spawn(move || std::io::copy(&mut answers, &mut back));
                let kept = kept.clone();
                std::thread::spawn(move || {
                    let mut bytes = [0; 4096];
                    while let Ok(n @ 1..) = client.read(&mut bytes) {
                        kept.lock().unwrap().extend_from_slice(&bytes[..n]);
                        if hub.write_all(&bytes[..n]).is_err() {
                            break;
                        }
                    }
                });
            }
        });
        (base, seen)
    }

    /// `Yo-App` only inside OHTTP: of all an account sends (signed, anonymous, a blob's transfers by ticket) no outer
    /// request names the app, so the TLS proxy sees no app or version.
    #[test]
    fn the_outer_request_names_no_app() {
        let hub = yo_tests::TestHub::start();
        let (base, seen) = watched(&hub.url());
        let line = transport(&at(base)).unwrap();
        let name = yo_tests::username(yo_tests::name_number());
        let mut client = Client::register_username(line.clone(), &name, None, None, Push::none()).unwrap();
        client.sync(0).unwrap();
        let (media, sealed) = yo_core::media::seal(b"a photo", 1, 1).unwrap();
        client.upload(&media, 1).unwrap().send(&sealed).unwrap();
        assert!(yo_core::media::fetch(line.as_ref(), &media).unwrap().is_some());
        let seen = String::from_utf8_lossy(&seen.lock().unwrap()).to_ascii_lowercase();
        for outer in ["post /v1/ohttp ", "put /v1/blobs/t/", "get /v1/blobs/t/"] {
            assert!(seen.contains(outer), "{outer}");
        }
        assert!(!seen.contains("yo-app"), "named outside");
    }

    /// A hub of one node that names a nearest one: `transport` sends the wrapped requests there from the second on,
    /// again after a restart, and the host is never sent as a header. `localhost` names itself nowhere, so the hosts are
    /// told apart by the `Host` of what a proxy in between sees.
    #[test]
    fn the_nearest_node_gets_the_wrapped_requests() {
        assert_eq!(at_host("https://hub.example.org", "hub-2.example.org"), "https://hub-2.example.org");
        assert_eq!(at_host("https://hub.example.org:8443/", "hub-2.example.org"), "https://hub-2.example.org:8443");
        assert_eq!(at_host("http://hub.example.org:80", "hub-2.example.org"), "http://hub-2.example.org:80");
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        let seen = Arc::<Mutex<Vec<String>>>::default();
        let kept = seen.clone();
        std::thread::spawn(move || {
            for stream in listener.incoming() {
                let (mut stream, kept) = (stream.unwrap(), kept.clone());
                std::thread::spawn(move || {
                    let mut reader = std::io::BufReader::new(stream.try_clone().unwrap());
                    loop {
                        let mut head = String::new();
                        while !head.ends_with("\r\n\r\n") {
                            if std::io::BufRead::read_line(&mut reader, &mut head).unwrap_or(0) == 0 {
                                return;
                            }
                        }
                        let head = head.to_ascii_lowercase();
                        let length = head.lines().find_map(|l| l.strip_prefix("content-length: ")?.parse().ok());
                        std::io::Read::read_exact(&mut reader, &mut vec![0; length.unwrap_or(0)]).unwrap();
                        kept.lock().unwrap().push(head);
                        let answer =
                            "HTTP/1.1 200 OK\r\noy-relay: hub-2.localhost.localhost\r\ncontent-length: 0\r\n\r\n";
                        stream.write_all(answer.as_bytes()).unwrap();
                    }
                });
            }
        });
        let state = std::env::temp_dir().join(format!("yo-near-{}", std::process::id()));
        std::fs::create_dir_all(&state).unwrap();
        let hosts = || -> Vec<String> {
            let seen = std::mem::take(&mut *seen.lock().unwrap());
            assert!(seen.iter().all(|head| !head.contains(HEADER_HOST)), "{seen:?}");
            seen.iter().map(|h| h.lines().find_map(|l| l.strip_prefix("host: ")).unwrap().to_owned()).collect()
        };
        let config = Config { state: state.clone(), ..at(format!("http://hub.localhost.localhost:{port}")) };
        let (shared, near) = (format!("hub.localhost.localhost:{port}"), format!("hub-2.localhost.localhost:{port}"));
        // The answers do not open (no hub): each request is sent all the same.
        let ask = |line: &dyn Transport| drop(line.request("GET", "/v1/username/x", &[], &[]));
        let line = transport(&config).unwrap();
        ask(line.as_ref());
        ask(line.as_ref());
        assert_eq!(hosts(), [shared, near.clone()]);
        ask(transport(&config).unwrap().as_ref());
        assert_eq!(hosts(), [near], "forgotten with the process");
        let _ = std::fs::remove_dir_all(&state);
    }

    #[test]
    fn a_large_upload_gets_the_time_a_slow_line_needs() {
        assert_eq!(time_for(0), Duration::from_secs(60));
        assert_eq!(time_for(512 << 10), Duration::from_secs(76));
        // 9 MB at 0.5 Mbit/s take 155 s.
        assert_eq!(time_for(9_000_000), Duration::from_secs(300));
    }

    #[test]
    fn recovery_lookups_are_a_number() {
        assert_eq!(lookups(" 2000 ").unwrap(), 2000);
        assert_eq!(lookups("many").unwrap_err().code, 2);
    }

    /// A transport error names neither the hub nor the path: a blob's ticket lets anyone fetch it. Neither where nobody
    /// answers nor where the connection breaks off, whose error has the URL in it.
    #[test]
    fn a_transport_error_carries_no_url() {
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let breaks = format!("http://{}", listener.local_addr().unwrap());
        std::thread::spawn(move || listener.incoming().for_each(drop));
        for hub in ["http://127.0.0.1:1".to_owned(), breaks] {
            let line = Line::new(hub.clone());
            let ticket = "/v1/blobs/t/SECRETID";
            for answer in [
                transport(&at(hub)).unwrap().request("GET", "/v1/blobs/SECRETID", &[], &[]).map(|r| r.status),
                line.request("GET", ticket, &[], &[]).map(|r| r.status),
                line.request("PUT", ticket, &[], b"sealed").map(|r| r.status),
                line.get_into(ticket, &mut Vec::new()),
            ] {
                let error = answer.expect_err("nobody answers");
                assert!(!error.contains("SECRETID") && !error.contains("127.0.0.1"), "{error}");
            }
        }
    }
}
