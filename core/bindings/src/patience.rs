//! A sign-in goes on by itself while the hub is away for a moment: `503` (no leader just now, a hub starting again) or
//! the connection broken off. Each try is the whole step again, as when the person taps once more: what it saved before
//! the first request left goes on (`YoClient::resumed`, `gone_on`), so it stays one account, one device, one
//! registration with its one attestation and admit token, also where only the answer was lost. Every other answer is
//! the person's at once. Between two tries no turn is held.

use crate::{wire, HttpTransport, YoError};
use std::sync::{Arc, Condvar, Mutex, PoisonError};
use std::time::{Duration, Instant};
use yo_core::Transport;

/// How long after its first failure a sign-in is tried again.
const PATIENCE: Duration = Duration::from_secs(15);
/// The pause after the first failure; doubled each time up to `LONGEST`, never shorter than the hub's `Retry-After`.
const FIRST: Duration = Duration::from_millis(500);
const LONGEST: Duration = Duration::from_secs(4);

/// How the last request ended.
#[derive(Clone, Copy, PartialEq)]
enum Last {
    /// With an answer that stands, or none was made.
    Answered,
    /// `503`, with the pause the hub asks for.
    Later(Duration),
    /// Without an answer.
    Broken,
}

/// The app's transport, noting how the last request ended.
pub(crate) struct Asked {
    line: Arc<dyn Transport>,
    last: Mutex<Last>,
}

impl Asked {
    pub(crate) fn on(transport: Arc<dyn HttpTransport>) -> Arc<Self> {
        Arc::new(Asked { line: wire(transport), last: Mutex::new(Last::Answered) })
    }

    fn note(&self, last: Last) {
        *self.last.lock().unwrap_or_else(PoisonError::into_inner) = last;
    }

    fn last(&self) -> Last {
        *self.last.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// The hub said "later" to the last request: the pause it asks for.
    pub(crate) fn later(&self) -> Option<Duration> {
        match self.last() {
            Last::Later(named) => Some(named),
            _ => None,
        }
    }

    /// As `later`, or the last request broke off.
    pub(crate) fn away(&self) -> Option<Duration> {
        match self.last() {
            Last::Broken => Some(Duration::ZERO),
            _ => self.later(),
        }
    }
}

/// A failure of the phone's own: its clock, a turn taken back, connections it cut off itself as it came back in front.
/// The app goes on after those, on its fresh connections (iOS: `SignInStep`).
fn own(failure: &str) -> bool {
    failure.starts_with(yo_core::net::CLOCK_FAILURE)
        || failure.contains(yo_core::relay::CUT)
        || failure.contains("shared storage")
}

impl Transport for Asked {
    fn authenticated(&self) -> bool {
        self.line.authenticated()
    }

    fn request(
        &self,
        method: &str,
        path: &str,
        headers: &[(String, String)],
        body: &[u8],
    ) -> Result<yo_core::Response, String> {
        self.request_headers(method, path, headers, body).map(|(response, _)| response)
    }

    fn request_headers(
        &self,
        method: &str,
        path: &str,
        headers: &[(String, String)],
        body: &[u8],
    ) -> Result<(yo_core::Response, Vec<(String, String)>), String> {
        let answer = self.line.request_headers(method, path, headers, body);
        self.note(match &answer {
            // A `503` telling the hub's time is the phone's clock.
            Ok((r, said)) if r.status == 503 && yo_core::ohttp::clock_told(r).is_none() => {
                let named = said.iter().find(|(name, _)| name.eq_ignore_ascii_case("retry-after"));
                let seconds = named.and_then(|(_, value)| value.trim().parse().ok()).unwrap_or(0);
                Last::Later(Duration::from_secs(seconds))
            }
            Err(failure) if !own(failure) => Last::Broken,
            _ => Last::Answered,
        });
        answer
    }

    fn get_into(&self, path: &str, sink: &mut dyn std::io::Write) -> Result<u16, String> {
        self.line.get_into(path, sink)
    }

    fn warm(&self) {
        self.line.warm();
    }
}

/// The pauses of one step.
pub(crate) struct Pauses {
    patience: Duration,
    pause: Duration,
    until: Option<Instant>,
}

impl Pauses {
    pub(crate) fn new() -> Self {
        let (patience, pause) = times();
        Pauses { patience, pause, until: None }
    }

    /// The pause before the next try, at least `named`; none: it was tried long enough.
    pub(crate) fn next(&mut self, named: Duration) -> Option<Duration> {
        let now = Instant::now();
        let left = self.until.get_or_insert(now + self.patience).saturating_duration_since(now);
        // The last try is at the end of the time, not a long pause before it.
        let pause = named.max(self.pause.min(left));
        self.pause = (self.pause * 2).min(LONGEST);
        (!left.is_zero() && pause <= left).then_some(pause)
    }
}

/// The person's Cancel, for the tries on one `StateDb`.
#[derive(Default)]
pub(crate) struct Stop(Mutex<u64>, Condvar);

impl Stop {
    fn count(&self) -> u64 {
        *self.0.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Ends every step under way here: no further try.
    pub(crate) fn stop(&self) {
        *self.0.lock().unwrap_or_else(PoisonError::into_inner) += 1;
        self.1.notify_all();
    }

    /// Waits `pause`; false: stopped since `began`.
    fn wait(&self, began: u64, pause: Duration) -> bool {
        let count = self.0.lock().unwrap_or_else(PoisonError::into_inner);
        let (count, _) =
            self.1.wait_timeout_while(count, pause, |count| *count == began).unwrap_or_else(PoisonError::into_inner);
        *count == began
    }
}

/// Runs `step` until it is through, fails for good, was tried long enough or `stop` says so: then its last failure.
pub(crate) fn tried<T>(
    transport: Arc<dyn HttpTransport>,
    stop: &Stop,
    step: impl FnMut(&Arc<dyn Transport>) -> Result<T, YoError>,
) -> Result<T, YoError> {
    run(transport, stop, Asked::away, step)
}

/// `tried`, or a single try where `again` is false.
pub(crate) fn tried_if<T>(
    again: bool,
    transport: Arc<dyn HttpTransport>,
    stop: &Stop,
    step: impl FnMut(&Arc<dyn Transport>) -> Result<T, YoError>,
) -> Result<T, YoError> {
    run(transport, stop, |asked| asked.away().filter(|_| again), step)
}

/// `tried` for a step the app itself asks again without a connection: only the hub's "later" is waited out here.
pub(crate) fn tried_later<T>(
    transport: Arc<dyn HttpTransport>,
    step: impl FnMut(&Arc<dyn Transport>) -> Result<T, YoError>,
) -> Result<T, YoError> {
    run(transport, &Stop::default(), Asked::later, step)
}

fn run<T>(
    transport: Arc<dyn HttpTransport>,
    stop: &Stop,
    passing: impl Fn(&Asked) -> Option<Duration>,
    mut step: impl FnMut(&Arc<dyn Transport>) -> Result<T, YoError>,
) -> Result<T, YoError> {
    let began = stop.count();
    let asked = Asked::on(transport);
    let http: Arc<dyn Transport> = asked.clone();
    let mut pauses = Pauses::new();
    loop {
        asked.note(Last::Answered);
        let failed = match step(&http) {
            Err(failed @ (YoError::Refused { status: 503 } | YoError::Network { .. })) => failed,
            done => return done,
        };
        match passing(&asked).and_then(|named| pauses.next(named)) {
            Some(pause) if stop.wait(began, pause) => {}
            _ => return Err(failed),
        }
    }
}

#[cfg(not(feature = "test-support"))]
fn times() -> (Duration, Duration) {
    (PATIENCE, FIRST)
}

#[cfg(feature = "test-support")]
std::thread_local! {
    static TIMES: std::cell::Cell<(Duration, Duration)> = const { std::cell::Cell::new((Duration::ZERO, FIRST)) };
}

#[cfg(feature = "test-support")]
fn times() -> (Duration, Duration) {
    TIMES.get()
}

/// For tests: how long this thread's sign-ins are tried again, and the first pause. None unless set, so a test that
/// breaks one off sees it broken off.
#[cfg(feature = "test-support")]
pub fn patience_for_tests(patience: Duration, first: Duration) {
    TIMES.set((patience, first));
}

/// For tests: the apps' own times.
#[cfg(feature = "test-support")]
pub fn patience_of_the_apps() -> (Duration, Duration) {
    (PATIENCE, FIRST)
}
