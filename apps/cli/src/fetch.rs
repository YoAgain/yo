//! A machine that only ever runs `yo send` fetches nothing by itself, and a friend's request to send a Yo again (their
//! app had dropped this device as unused) would wait at the hub for good. So a `yo send` that no listener takes reads
//! the inbox first, once an hour.
//!
//! It reads as a guest of the account (as the apps' notification services do): the core answers what the hub brings,
//! what goes again leaves with the send, and every event stays in the state, for the next `yo sync` or `yo listen`.
//! That Yos are missing is not asked. Nothing of a photo or video is downloaded. Whatever goes wrong here, the send opens
//! the account anew and goes on as if this had not been.

use crate::account::{self, Config};
use crate::commands;
use serde_json::Value;
use std::sync::mpsc::channel;
use std::sync::Arc;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};
use yo_core::{Client, Connections, Response, Transport};

/// How long after a fetch, by any command or listener, a send does none.
const EVERY: Duration = Duration::from_secs(3600);
/// After one that failed: a send every minute does not wait for a hub in trouble each time.
const AGAIN: Duration = Duration::from_secs(300);
/// How long it may take in all.
const WITHIN: Duration = Duration::from_secs(3);
/// Events held here for a `yo sync` that may never come, past which a send fetches no more. The core drops a guest's oldest
/// Yos past 2048 (`GUEST_EVENTS`), and one answer of the hub, of two nodes, brings 200: none is ever dropped.
const HELD: usize = 1500;

/// When the inbox was read last (seconds since 1970).
pub const FETCHED: &str = "fetched";
/// Probes and connects a command received, which the core keeps for no later process: a JSON line each.
pub const REQUESTS: &str = "requests";

fn now() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |d| d.as_secs())
}

/// How long ago the inbox was read; none: not known, or a clock set back since.
fn fetched_ago(config: &Config) -> Option<Duration> {
    let at = String::from_utf8(account::read_file(config, FETCHED)?).ok()?.trim().parse().ok()?;
    now().checked_sub(at).map(Duration::from_secs)
}

/// The inbox was read just now. A listener says so with each round: written once in a while.
pub fn note(config: &Config) {
    if fetched_ago(config).is_none_or(|ago| ago >= AGAIN) {
        note_at(config, now());
    }
}

fn note_at(config: &Config, at: u64) {
    if !config.state.as_os_str().is_empty() {
        let _ = account::write_file(config, FETCHED, format!("{at}\n").as_bytes());
    }
}

/// Before a one-shot command: the inbox, if it sends something and nothing read it for an hour. Another process with the
/// account (a listener, which takes the command and reads by itself): nothing.
pub fn before(config: &Config, command: &[String]) {
    if command.first().is_none_or(|verb| verb != "send") || command.len() < 2 {
        return;
    }
    if fetched_ago(config).is_some_and(|ago| ago < EVERY) {
        return;
    }
    let until = Instant::now() + WITHIN;
    let Ok(Some(guest)) = account::open_guest(config, |transport| Arc::new(Until { transport, until })) else { return };
    let account::Guest { mut client, held, _lock } = guest;
    // With it a friend's request to send again waits too: only who runs this can end that.
    if held >= most() && !crate::mode().quiet {
        eprintln!("yo: {held} messages wait here unread, so yo send fetches no more: run yo sync");
    }
    client.read_inbox_for(WITHIN);
    let read = read(config, &mut client, held, until);
    // Tells the hub what is saved here; not told, it comes again and is known.
    let _ = client.after_sync();
    note_at(config, read);
}

/// Reads the inbox to its end, as far as time and the bound let it; what to note as the time it was read.
fn read(config: &Config, client: &mut Client, mut held: usize, until: Instant) -> u64 {
    while held < most() {
        let got = client.sync(0);
        // Before the hub hears that they came.
        keep_requests(config, client);
        match got {
            Ok(events) => held += events.len(),
            // `InboxBusy` too: what is left is of new senders the hub does not name yet, and waits there.
            Err(error) => {
                // The send asks the hub about it before it sends (`commands::known`).
                if crate::gone(&error) {
                    commands::note_replaced(config);
                }
                return now().saturating_sub((EVERY - AGAIN).as_secs());
            }
        }
        account::mark_own_device_fetched(config, client);
        if !client.inbox_more() {
            break;
        }
        // The rest with the next send.
        if Instant::now() >= until {
            return 0;
        }
    }
    // Also with too many held: looked at again in an hour.
    now()
}

fn most() -> usize {
    #[cfg(debug_assertions)]
    if let Some(most) = std::env::var("YO_HELD").ok().and_then(|most| most.parse().ok()) {
        return most;
    }
    HELD
}

/// Probes and connects that came with a command that shows no events: kept for the next `yo sync` or `yo listen`.
pub fn keep_requests(config: &Config, client: &mut Client) {
    let (probes, connects) = (client.take_probes(), client.take_connect_requests());
    if probes.is_empty() && connects.is_empty() {
        return;
    }
    let secret = client.account_secret();
    let mut lines = account::read_file(config, REQUESTS).unwrap_or_default();
    let values = (probes.iter().map(|request| commands::probe(request, Some(&secret))))
        .chain(connects.iter().map(commands::connect));
    for value in values {
        lines.extend(format!("{value}\n").into_bytes());
    }
    let _ = account::write_file(config, REQUESTS, &lines);
}

/// Those kept, once. `claims`: with a probe's claim and where it came in, as a listener for a mesh gives them.
pub fn take_requests(config: &Config, claims: bool) -> Vec<Value> {
    let Some(lines) = account::read_file(config, REQUESTS) else { return Vec::new() };
    let _ = std::fs::remove_file(config.state.join(REQUESTS));
    let mut values: Vec<Value> = lines.split(|b| *b == b'\n').filter_map(|l| serde_json::from_slice(l).ok()).collect();
    for value in values.iter_mut().filter(|_| !claims).filter_map(Value::as_object_mut) {
        value.remove("claim");
        value.remove("inbox");
    }
    values
}

/// A transport that gives no answer after `until`, however long the hub lets it wait.
struct Until {
    transport: Arc<dyn Transport>,
    until: Instant,
}

impl Transport for Until {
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
        let late = || "no answer in time".to_owned();
        let left = self.until.checked_duration_since(Instant::now()).ok_or_else(late)?;
        let (transport, method, path) = (self.transport.clone(), method.to_owned(), path.to_owned());
        let (headers, body) = (headers.to_vec(), body.to_vec());
        let (answered, answer) = channel();
        // Left behind when it is late: it ends with its own time, or with the process.
        let started = std::thread::Builder::new()
            .spawn(move || _ = answered.send(transport.request_headers(&method, &path, &headers, &body)));
        started.map_err(|e| e.to_string())?;
        answer.recv_timeout(left).map_err(|_| late())?
    }

    fn authenticated(&self) -> bool {
        self.transport.authenticated()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The hub answers, but gives nothing of the inbox now: the send goes at once, and the next that reads is in minutes.
    #[test]
    fn a_busy_inbox_is_left_at_once() {
        let hub = yo_tests::TestHub::start();
        let http = yo_tests::Http::new(hub.url());
        let mut client = yo_tests::register(http.clone(), &yo_tests::username(yo_tests::name_number()), None);
        client.sync(0).unwrap();
        let state = std::env::temp_dir().join(format!("yo-busy-{}", yo_tests::random_u64()));
        std::fs::create_dir_all(&state).unwrap();
        let args = ["--state".to_owned(), state.to_string_lossy().into_owned()];
        let (config, _) = Config::parse_with(&args, &|_| None).unwrap();
        http.fault("/v1/inbox", yo_tests::Fault::Answer(429));
        let begun = Instant::now();
        let at = read(&config, &mut client, 0, begun + WITHIN);
        assert!(begun.elapsed() < WITHIN);
        let next = at + EVERY.as_secs() - now();
        assert!((AGAIN.as_secs() - 5..=AGAIN.as_secs()).contains(&next), "{next}");
        assert!(account::read_file(&config, commands::REPLACED).is_none(), "nothing is wrong with this device");
        let _ = std::fs::remove_dir_all(&state);
    }

    /// A hub that never answers holds a request no longer than it may take, and the next not at all.
    #[test]
    fn a_request_ends_in_time() {
        struct Hangs;
        impl Transport for Hangs {
            fn request(&self, _: &str, _: &str, _: &[(String, String)], _: &[u8]) -> Result<Response, String> {
                std::thread::sleep(Duration::from_secs(30));
                Err("ended".into())
            }
        }
        let begun = Instant::now();
        let until = Until { transport: Arc::new(Hangs), until: begun + Duration::from_millis(200) };
        for _ in 0..3 {
            assert_eq!(until.request("GET", "/", &[], &[]).unwrap_err(), "no answer in time");
        }
        assert!(begun.elapsed() >= Duration::from_millis(200) && begun.elapsed() < Duration::from_secs(10));
    }
}
