//! `yo listen`: the long poll, one JSON line per event on stdout, and the directory's control socket on which the other
//! commands run meanwhile, on this client.

use crate::account::{Config, Opened};
use crate::commands::{self, Context};
use crate::{Failure, FAILED, GONE};
use serde_json::{json, Value};
use std::io::{BufRead, BufReader, Read, Write};
use std::os::unix::net::{UnixListener, UnixStream};
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::mpsc::{sync_channel, Receiver, RecvTimeoutError, SyncSender};
use std::sync::Mutex;
use std::time::{Duration, Instant};
use yo_core::media::{self, Media};
use yo_core::{Client, Connections, Content, Event, Transport};

/// What waits is answered and sent (spec 3) as the app does when it comes to the foreground.
const MAINTENANCE: Duration = Duration::from_secs(3600);
/// The long poll's wait, in seconds.
const WAIT_S: u64 = 25;
/// Commands running at once on the control socket; more are told to come again.
const MAX_COMMANDS: usize = 32;
/// A command line on the control socket, at most.
const MAX_REQUEST: u64 = 64 * 1024;
/// Blobs waiting to be fetched into nothing (`--drain-media`); more are left to expire at the hub.
const MAX_DRAINING: usize = 64;
/// How long after printing a message the listener waits for a command to come on the socket (a bot's answer), and
/// how long at most for the commands under way to finish, before the work after a fetch takes the client again.
const GIVE_WAY: Duration = Duration::from_millis(100);
const GIVE_WAY_MAX: Duration = Duration::from_millis(500);
/// While an ack is on its way the hub hands out again at once what it was not told yet: polls then begin so far apart, so
/// that a bot with much mail stays well below the hub's requests per device and minute (1200).
const ACK_PAUSE: Duration = Duration::from_millis(75);

/// An inbox ack on its way, its answer once there.
type Acking = Option<Receiver<(yo_core::InboxAck, Result<yo_core::Response, String>)>>;

/// Where a listener's lines go: stdout (`yo listen`), or the connection of whoever listens through `yo serve`, which
/// may go (None then: what is to be printed is held for the next listener, nothing of it saved or acknowledged).
pub(crate) type Out = Mutex<Option<Box<dyn Write + Send>>>;

pub(crate) struct Listener<'a> {
    pub(crate) client: &'a Mutex<Client>,
    pub(crate) config: &'a Config,
    pub(crate) out: &'a Out,
    /// `yo listen`: its reader gone ends the process.
    pub(crate) exit_on_close: bool,
    pub(crate) manual_ack: bool,
    /// `--drain-media`: the blobs for the drainer (fetched and checked, never opened).
    pub(crate) drain: Option<SyncSender<Media>>,
    /// Commands on the control socket under way, and begun so far.
    pub(crate) running: AtomicUsize,
    pub(crate) begun: AtomicUsize,
    /// The long polls'; a command passes it.
    pub(crate) brake: yo_core::brake::Brake,
    /// The ack sent beside the long poll (`ack_beside`), one at a time.
    pub(crate) acking: Mutex<Acking>,
    /// The account secret, when Oy runs this account as a service (`OY_SVC_SOCKET`): each message carries its claim id.
    pub(crate) claims: Option<[u8; 32]>,
    /// `yo serve`: the lines nobody took (its listener went), for the next one, and the events of them, acknowledged
    /// once they went out.
    pub(crate) held: Mutex<(Vec<Value>, Vec<Event>)>,
    /// The ids of commands under way (`once`).
    pub(crate) under_way: crate::once::UnderWay,
    /// Held while `deliver_held` runs.
    pub(crate) delivering: Mutex<()>,
    /// Whether `keys_soon` is on.
    pub(crate) trying: AtomicBool,
}

impl yo_core::shared::Locked for Listener<'_> {
    type Content = Content;
    type Error = yo_core::Error;

    fn step<T>(&self, step: impl FnOnce(&mut Client) -> T) -> yo_core::Result<T> {
        Ok(step(&mut self.client()))
    }
}

impl Listener<'_> {
    fn client(&self) -> std::sync::MutexGuard<'_, Client> {
        self.client.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
    }

    /// Sends waiting outbox deliveries (receipts, transcripts, retries) without holding `self.client`, so commands on
    /// the control socket or `yo serve` never wait for them. Non-retryable errors (e.g. `Replaced`) surface; retryable
    /// ones leave the envelopes in the outbox for the next round.
    fn deliver_shared(&self, deliveries: yo_core::Deliveries) -> yo_core::Result<Vec<Event>> {
        match yo_core::shared::deliver(self, deliveries) {
            Ok(events) => Ok(events),
            Err(error) if !yo_core::retryable(&error) => Err(error),
            Err(_) => Ok(Vec::new()),
        }
    }

    /// Takes and sends waiting outbox envelopes without holding `self.client`.
    fn deliver_waiting(&self) -> yo_core::Result<Vec<Event>> {
        let begun = self.client().deliver_begin();
        let deliveries = match begun {
            Ok(deliveries) if !deliveries.is_empty() => deliveries,
            Ok(_) => return Ok(Vec::new()),
            Err(error) if !yo_core::retryable(&error) => return Err(error),
            Err(_) => return Ok(Vec::new()),
        };
        self.deliver_shared(deliveries)
    }

    /// Sends saved inbox acknowledgements (`POST /v1/inbox/ack`) without holding `self.client`, so a slow cross-region
    /// ack never blocks concurrent commands on the control socket or `yo serve`. Retries once on `401` after `ack_end`
    /// adjusts the hub clock, checks `stop` between requests, and loops until all batches (including ids added while
    /// an ack was in flight) are drained. Returns `Ok(true)` once `unacked` is empty, `Ok(false)` if stopped or a
    /// non-fatal ack failure left ids queued for retry.
    fn ack_waiting(&self, stop: &dyn Fn() -> bool) -> yo_core::Result<bool> {
        // One on its way first: its ids are not sent twice.
        while self.ack_answered(ACK_PAUSE)? {
            if stop() {
                return Ok(false);
            }
        }
        let mut retried = false;
        loop {
            if stop() {
                return Ok(false);
            }
            let ack = self.client().ack_begin();
            let Some(ack) = ack else { return Ok(true) };
            let response = ack.send();
            let retry_401 = matches!(&response, Ok(r) if r.status == oyip::net::api::status::UNAUTHORIZED);
            let acked = self.client().ack_end(&ack, response)?;
            if acked {
                retried = false;
                continue;
            }
            if retry_401 && !retried {
                retried = true;
                continue;
            }
            return Ok(false);
        }
    }

    /// Takes in the answer to the ack on its way, waiting for it up to `most`; whether it is still on its way. Not
    /// acknowledged: its ids are still queued, for the next one.
    fn ack_answered(&self, most: Duration) -> yo_core::Result<bool> {
        let mut acking = self.acking.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        let Some(answer) = acking.as_ref() else { return Ok(false) };
        let answer = answer.recv_timeout(most);
        if matches!(answer, Err(RecvTimeoutError::Timeout)) {
            return Ok(true);
        }
        *acking = None;
        drop(acking);
        match answer {
            Ok((ack, response)) => self.client().ack_end(&ack, response).map(|_| false),
            Err(_) => Ok(false),
        }
    }

    /// Sends the next saved inbox acknowledgements beside what follows, which waits for none of it; whether one is on
    /// its way.
    fn ack_beside(&self) -> yo_core::Result<bool> {
        if self.ack_answered(Duration::ZERO)? {
            return Ok(true);
        }
        let Some(ack) = self.client().ack_begin() else { return Ok(false) };
        let (answered, answer) = std::sync::mpsc::channel();
        std::thread::spawn(move || {
            let response = ack.send();
            let _ = answered.send((ack, response));
        });
        *self.acking.lock().unwrap_or_else(std::sync::PoisonError::into_inner) = Some(answer);
        Ok(true)
    }

    /// The long poll. With an ack on its way that one's answer is taken in as soon as it is there, not after the poll.
    fn poll(&self, wait: &yo_core::InboxWait, acking: bool) -> yo_core::Result<Result<yo_core::Response, String>> {
        if !acking {
            return Ok(wait.send());
        }
        let (answered, answer) = std::sync::mpsc::channel();
        let sending = wait.clone();
        std::thread::spawn(move || {
            let _ = answered.send(sending.send());
        });
        let ended = |_| Err("the poll ended".to_owned());
        loop {
            match answer.recv_timeout(Duration::from_millis(10)) {
                Ok(response) => return Ok(response),
                Err(RecvTimeoutError::Disconnected) => return Ok(Err("the poll ended".to_owned())),
                Err(RecvTimeoutError::Timeout) if self.ack_answered(Duration::ZERO)? => {}
                Err(RecvTimeoutError::Timeout) => return Ok(answer.recv().unwrap_or_else(ended)),
            }
        }
    }

    /// One line, flushed: whether it went out. The reader gone ends `yo listen`; of `yo serve` it is gone, and the
    /// line is held for the next (`deliver_held`).
    pub(crate) fn line(&self, value: &Value) -> bool {
        let mut out = self.out.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        let Some(writer) = out.as_mut() else {
            self.hold(value);
            return false;
        };
        if !crate::mode().json {
            drop(out);
            let Some(text) = self.text(value) else { return true };
            let mut out = self.out.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
            if let Some(writer) = out.as_mut() {
                let _ = writeln!(writer, "{text}").and_then(|()| writer.flush());
            }
            return true;
        }
        if writeln!(writer, "{value}").and_then(|()| writer.flush()).is_err() {
            if self.exit_on_close {
                std::process::exit(FAILED);
            }
            *out = None;
            self.hold(value);
            return false;
        }
        true
    }

    fn hold(&self, value: &Value) {
        // Missing Yos are said anew by the next listener's round (`say_missed`): held too, they would be said twice.
        if !self.exit_on_close && value["type"] != "ready" && *value != commands::missed() {
            self.held.lock().unwrap_or_else(std::sync::PoisonError::into_inner).0.push(value.clone());
        }
    }

    /// Whether lines wait for a listener.
    pub(crate) fn holds(&self) -> bool {
        !self.held.lock().unwrap_or_else(std::sync::PoisonError::into_inner).0.is_empty()
    }

    /// The lines held to the listener that came, then their events saved and acknowledged (as a round's after it
    /// printed them). Whether all went out.
    pub(crate) fn deliver_held(&self) -> bool {
        // One at a time: what one could not give is held again before the next looks.
        let _one = self.delivering.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        let (lines, events) = std::mem::take(&mut *self.held.lock().unwrap_or_else(std::sync::PoisonError::into_inner));
        if lines.is_empty() && events.is_empty() {
            return true;
        }
        let mut all = true;
        for line in &lines {
            // One that does not go holds itself again (`line`), and those after it are held behind it.
            if all {
                all = self.line(line);
            } else {
                self.hold(line);
            }
        }
        if !all {
            // Beside those of a round that ended meanwhile.
            self.held.lock().unwrap_or_else(std::sync::PoisonError::into_inner).1.extend(events);
            return false;
        }
        if let Err(error) = self.client().save_handed() {
            eprintln!("yo: {}", crate::reason(&error));
        }
        self.acknowledge(&events);
        true
    }

    fn contact_name(&self, user: &str) -> Option<String> {
        self.client
            .try_lock()
            .ok()?
            .contacts()
            .into_iter()
            .find(|c| c.user == user)
            .and_then(|c| c.handles.first().cloned().or(c.name))
    }

    /// An event for a person on a terminal: who by name (when the client is free to ask), none for the quiet ones.
    fn text(&self, value: &Value) -> Option<String> {
        if value["type"] == "ready" {
            let me = value["username"].as_str().unwrap_or("?").to_uppercase();
            return Some(format!("Listening as {me} · Ctrl-C to stop"));
        }
        let user = value["from"].as_str().or(value["user"].as_str());
        let name = user.and_then(|user| self.contact_name(user));
        Some(format!("{}  {}", chrono_free_time(), crate::human::event(value, name.as_deref())?))
    }

    /// The events printed, then acknowledged (all of them printed only).
    pub(crate) fn emit(&self, events: Vec<Event>) {
        if self.print_events(&events) {
            self.acknowledge(&events);
        }
    }

    /// The events printed (a photo's or video's blob to the drainer): whether every one went out.
    fn print_events(&self, events: &[Event]) -> bool {
        let mut all = true;
        for event in events {
            if let Event::Message { content, .. } | Event::GroupMessage { content, .. } = event {
                if let (Content::Photo(m) | Content::Video { media: m, .. }, Some(drain)) = (content, &self.drain) {
                    let _ = drain.try_send(m.clone());
                }
            }
            let mut value = commands::event(event, self.drain.is_none());
            if let Event::GroupMessage { user, .. } = event {
                value["from_name"] = json!(self.contact_name(user));
            }
            if let (
                Some(secret),
                Event::Message { user, sent_at_ms, .. } | Event::GroupMessage { user, sent_at_ms, .. },
            ) = (&self.claims, event)
            {
                value["claim"] = json!(crate::svc::claim_id(secret, user, *sent_at_ms));
                // Where it came in: that node's instance claims it first (Oy spec 4.5).
                value["inbox"] = json!(self.client().inbox_of(user, *sent_at_ms));
            }
            all &= self.line(&value);
        }
        all
    }

    /// The events printed acknowledged: they do not come again after a restart.
    fn acknowledge(&self, events: &[Event]) {
        if !events.is_empty() && !self.manual_ack {
            self.client().acknowledge_only(|e| events.contains(e));
        }
    }

    /// A bot answers a message on the socket within milliseconds: its answer goes first, and the ack, receipts and
    /// saves after the fetch (a save each, tens of milliseconds with a large state) take the client after it.
    fn give_way(&self, begun: usize) {
        let start = Instant::now();
        while self.begun.load(Ordering::SeqCst) == begun && start.elapsed() < GIVE_WAY {
            std::thread::sleep(Duration::from_millis(1));
        }
        while self.running.load(Ordering::SeqCst) > 0 && start.elapsed() < GIVE_WAY_MAX {
            std::thread::sleep(Duration::from_millis(1));
        }
    }

    /// One command from the control socket, counted as running when it came.
    fn command(&self, stream: UnixStream) {
        self.serve(stream);
        self.running.fetch_sub(1, Ordering::SeqCst);
        self.keys_soon();
    }

    /// After a command: a Yo that waits for a friend's new key goes when that is worth its next try (the core says when),
    /// not only once the long poll begun before it ends. One at a time, and only for tries sooner than that.
    pub(crate) fn keys_soon(&self) {
        let due = || self.client().key_due().filter(|ms| *ms < WAIT_S * 1000);
        while due().is_some() && !self.trying.swap(true, Ordering::SeqCst) {
            while let Some(ms) = due() {
                std::thread::sleep(Duration::from_millis(ms));
                yo_core::shared::deliver_left(self);
            }
            self.trying.store(false, Ordering::SeqCst);
        }
    }

    /// One command from the control socket, its answer back.
    fn serve(&self, stream: UnixStream) {
        let mut line = String::new();
        let read = BufReader::new((&stream).take(MAX_REQUEST)).read_line(&mut line);
        let request = read.ok().and_then(|_| serde_json::from_str::<Value>(&line).ok()).unwrap_or_default();
        // `{"id", "command"}`, or the words alone.
        let words = if request.is_object() { &request["command"] } else { &request };
        let command: Option<Vec<String>> = serde_json::from_value(words.clone()).ok();
        let answer = match crate::once::id_of(&request) {
            Ok(id) => self.run_now(command, id.as_deref()),
            Err(failure) => json!({ "code": failure.code, "out": failure.json() }),
        };
        let _ = (&stream).write_all(format!("{answer}\n").as_bytes());
    }

    /// A command on this listener's client (its control socket, or `yo serve`'s), as `{code, out}`.
    pub(crate) fn run(&self, command: Option<Vec<String>>, id: Option<&str>) -> Value {
        self.running.fetch_add(1, Ordering::SeqCst);
        self.begun.fetch_add(1, Ordering::SeqCst);
        let answer = self.run_now(command, id);
        self.running.fetch_sub(1, Ordering::SeqCst);
        answer
    }

    fn run_now(&self, command: Option<Vec<String>>, id: Option<&str>) -> Value {
        self.brake.pass();
        let outcome = match command {
            Some(command) if !matches!(command.first().map(String::as_str), Some("register" | "listen") | None) => {
                yo_core::timing::note(&format!("socket: {} begins", command[0]));
                let emit = |events| self.emit(events);
                let context = Context { client: self.client, config: self.config, listening: true, id, emit: &emit };
                let turn = id.map(|id| self.under_way.turn(id)).transpose();
                turn.and_then(|_turn| crate::once::run(&context, &command))
            }
            _ => Err(Failure::usage("not here: register and listen run on their own")),
        };
        match outcome {
            Ok(out) => json!({ "code": 0, "out": out }),
            Err(failure) => json!({ "code": failure.code, "out": failure.json() }),
        }
    }
}

/// Fetches the blobs of photos and videos sent to the account into nothing, one at a time, and acknowledges each that
/// came whole, once: only that counts as fetched at the hub, which deletes a blob after its last (spec 4.3). Nothing
/// of them is kept, opened or printed.
pub(crate) fn drainer(transport: &dyn Transport, blobs: &Receiver<Media>) {
    while let Ok(blob) = blobs.recv() {
        drain(transport, &blob);
    }
}

/// One blob fetched into nothing (counted and hashed as it comes, never held) and acknowledged if it came whole
/// (`--drain-media`).
pub(crate) fn drain(transport: &dyn Transport, blob: &Media) {
    if let Ok(Some(())) = media::fetch_checked(transport, blob) {
        let _ = media::ack(transport, &blob.id);
    }
}

pub fn listen(config: &Config, opened: Opened, args: &[String]) -> i32 {
    let (mut drain_media, mut manual_ack) = (false, false);
    for arg in args {
        match arg.as_str() {
            "--drain-media" => drain_media = true,
            "--manual-ack" => manual_ack = true,
            _ => return crate::print("", Err(Failure::usage("usage: yo listen [--drain-media] [--manual-ack]"))),
        }
    }
    let Opened { mut client, _lock } = opened;
    // It never opens a photo or video then: their keys are not even kept with the events.
    if drain_media {
        client.forget_media_keys();
    }
    let transport = client.transport();
    let path = config.control();
    let _ = std::fs::remove_file(&path); // a dead listener's: this process has the directory now
    let socket = match UnixListener::bind(&path) {
        Ok(socket) => socket,
        Err(error) => return crate::print("", Err(Failure::new(format!("{}: {error}", path.display())))),
    };
    let (drain, to_drain) = sync_channel(MAX_DRAINING);
    let claims = crate::svc::socket().map(|_| client.account_secret());
    let client = Mutex::new(client);
    let out: Out = Mutex::new(Some(Box::new(std::io::stdout())));
    let listener = Listener {
        client: &client,
        config,
        out: &out,
        exit_on_close: true,
        held: Mutex::default(),
        under_way: Default::default(),
        delivering: Default::default(),
        trying: Default::default(),
        manual_ack,
        drain: drain_media.then_some(drain),
        running: AtomicUsize::new(0),
        begun: AtomicUsize::new(0),
        brake: Default::default(),
        acking: Default::default(),
        claims,
    };
    std::thread::scope(|scope| -> i32 {
        // The first Yo out then needs no handshake: until it, only the signed line has traffic.
        let warming = transport.clone();
        scope.spawn(move || warming.warm());
        if drain_media {
            scope.spawn(move || drainer(transport.as_ref(), &to_drain));
        }
        scope.spawn(|| {
            for stream in socket.incoming().flatten() {
                let running = &listener.running;
                if running.fetch_add(1, Ordering::SeqCst) >= MAX_COMMANDS {
                    running.fetch_sub(1, Ordering::SeqCst);
                    let busy = Failure { retryable: true, ..Failure::new("busy") };
                    let _ =
                        (&stream).write_all(format!("{}\n", json!({ "code": FAILED, "out": busy.json() })).as_bytes());
                    continue;
                }
                listener.begun.fetch_add(1, Ordering::SeqCst);
                let listener = &listener;
                scope.spawn(move || listener.command(stream));
            }
        });
        let (user, username) = {
            let client = listener.client();
            (client.user_id().to_owned(), client.username().map(str::to_owned))
        };
        listener.line(&json!({ "type": "ready", "user": user, "username": username }));
        let (code, _) = receive(&listener, &|| false, None);
        if code == GONE {
            match listener.client().removed_as_inactive() {
                true => eprintln!("yo: {}", crate::REMOVED_INACTIVE),
                false => eprintln!("yo: this device was removed for good (replaced, or the name released)"),
            }
        }
        std::process::exit(code)
    })
}

/// What `receive` returns when what it fetched went to nobody (`yo serve`, its reader gone): held for the next listener
/// (`deliver_held`), nothing of it acknowledged until it went out.
pub(crate) const LOST: i32 = -1;

/// The long poll, without holding the client while it waits: until the hub no longer knows the device (`GONE`), or
/// `stop` says so before a round (`yo serve`: nobody listens any more; 0), or what it fetched went to nobody (`LOST`). `maintained`: when its maintenance ran
/// last (None: first); returned with the code.
pub(crate) fn receive(
    listener: &Listener,
    stop: &dyn Fn() -> bool,
    maintained: Option<Instant>,
) -> (i32, Option<Instant>) {
    receive_with(listener, stop, maintained, &crate::account::group_send)
}

pub(crate) fn receive_with(
    listener: &Listener,
    stop: &dyn Fn() -> bool,
    mut maintained: Option<Instant>,
    ask_group_send: &dyn Fn(&Config) -> Option<bool>,
) -> (i32, Option<Instant>) {
    let mut failures = 0u32;
    let mut features_at: Option<Instant> = None;
    let mut missed_said = false;
    loop {
        if stop() {
            return (0, maintained);
        }
        listener.brake.wait();
        let began = Instant::now();
        // A fresh account needs its profile key before the first event can trigger a reply on the socket.
        let result = if let Err(error) = crate::commands::noted_asked(listener.client, listener.config) {
            // Noted as replaced: nothing goes, and nothing is taken in, before the hub says otherwise.
            Err(error)
        } else if maintained.is_none_or(|at| at.elapsed() >= MAINTENANCE) {
            maintained = Some(Instant::now());
            if features_at.is_none_or(|at| at.elapsed() >= crate::account::FEATURES_REFRESH) {
                if let Some(on) = ask_group_send(listener.config) {
                    let _ = listener.client().set_group_send(on);
                    features_at = Some(Instant::now());
                }
            }
            // A vault let in while listening (a sibling sealed it the key): the recovery key saved here before goes
            // (issue #20).
            if listener.client().has_vault() {
                let _ = crate::account::forget_recovery(listener.config);
            }
            match maintain_round(listener, stop) {
                Some(result) => result,
                None => return (0, maintained),
            }
        } else {
            match sync_round(listener, WAIT_S, stop) {
                Some(result) => result,
                None => return (0, maintained),
            }
        };
        match result {
            Ok(events) => {
                failures = 0;
                crate::account::mark_own_device_fetched(listener.config, &listener.client());
                crate::fetch::note(listener.config);
                let probes = listener.client().take_probes();
                let connects = listener.client().take_connect_requests();
                let progress = !(events.is_empty() && probes.is_empty() && connects.is_empty());
                listener.brake.answered(began, progress);
                let message = events.iter().any(|e| matches!(e, Event::Message { .. } | Event::GroupMessage { .. }));
                let begun = listener.begun.load(Ordering::SeqCst);
                let mut printed = listener.print_events(&events);
                yo_core::timing::note(&format!("listen: {} events printed", events.len()));
                let probed = !probes.is_empty();
                for request in &probes {
                    printed &= listener.line(&commands::probe(request, listener.claims.as_ref()));
                }
                for request in connects {
                    printed &= listener.line(&commands::connect(&request));
                }
                // Of a `yo send` before this one ran.
                for request in crate::fetch::take_requests(listener.config, listener.claims.is_some()) {
                    printed &= listener.line(&request);
                }
                // Its reader gone (`yo serve`): nothing saved or acknowledged, the hub hands it all out again; a
                // claim id makes one that went out twice answered once.
                if !printed {
                    listener.held.lock().unwrap_or_else(std::sync::PoisonError::into_inner).1.extend(events);
                    return (LOST, maintained);
                }
                if message || probed {
                    listener.give_way(begun);
                }
                // Not saved: the hub sends them again, after a restart they come once more.
                if let Err(error) = listener.client().save_handed() {
                    eprintln!("yo: {}", crate::reason(&error));
                }
                listener.acknowledge(&events);
                // Said, but not to be saved as said (no room on the disk): not again with every round.
                let say = || {
                    missed_said = missed_said || listener.line(&commands::missed());
                    missed_said
                };
                if !commands::say_missed(listener.client, say) {
                    // Nothing is held: whoever listens by now is served on.
                    return (0, maintained);
                }
                missed_said &= listener.client().missed();
                // A `410` in it the next poll says as well.
                let _ = listener.ack_answered(ACK_PAUSE.saturating_sub(began.elapsed()));
                yo_core::timing::note("listen: round done");
            }
            Err(error) if crate::gone(&error) => {
                crate::commands::note_replaced(listener.config);
                return (GONE, maintained);
            }
            // A `401` (a clock off, a hub restarting) is waited out like the network: never final.
            Err(error) => {
                let due = listener.client().deferred_due();
                let s = pause_s(&error, due, &mut failures);
                eprintln!("yo: {}, retrying in {s} s", crate::reason(&error));
                std::thread::sleep(Duration::from_secs(s));
            }
        }
    }
}

/// How long to wait after a round that failed: 1, 2, 4 … 60 seconds, back to 1 after a success. Not longer each time
/// where the hub is well and only will not say yet who some new senders are (`InboxBusy` with messages of theirs parked):
/// until it does (`due`, ms), as friends' Yos may be behind theirs.
fn pause_s(error: &yo_core::Error, due: Option<u64>, failures: &mut u32) -> u64 {
    if let (yo_core::Error::InboxBusy, Some(ms)) = (error, due) {
        return ms.div_ceil(1000).clamp(2, 60);
    }
    let s = (1u64 << (*failures).min(6)).min(60);
    *failures += 1;
    s
}

/// The local time of day, HH:MM, without a time zone library: UTC offset from `date`, once.
fn chrono_free_time() -> String {
    static OFFSET: std::sync::OnceLock<i64> = std::sync::OnceLock::new();
    let offset = *OFFSET.get_or_init(|| {
        let out = std::process::Command::new("date").arg("+%z").output().ok();
        let text = out.map(|o| String::from_utf8_lossy(&o.stdout).trim().to_owned()).unwrap_or_default();
        let sign = if text.starts_with('-') { -1 } else { 1 };
        let digits: i64 = text.trim_start_matches(['+', '-']).parse().unwrap_or(0);
        sign * ((digits / 100) * 3600 + (digits % 100) * 60)
    });
    let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map_or(0, |d| d.as_secs() as i64);
    let day = (now + offset).rem_euclid(86400);
    format!("{:02}:{:02}", day / 3600, (day % 3600) / 60)
}

/// One maintenance round: pending inbox acks and waiting outbox deliveries run without holding the client mutex.
/// Returns `None` if `stop()` became true before `maintenance_shared` started. If `ack_waiting` cannot drain pending
/// acks due to a transient failure, stops with a retryable error instead of falling back to synchronous ack under the
/// client mutex inside `maintenance_shared`.
fn maintain_round(listener: &Listener, stop: &dyn Fn() -> bool) -> Option<yo_core::Result<Vec<Event>>> {
    match listener.ack_waiting(stop) {
        Ok(true) => {}
        Ok(false) if stop() => return None,
        Ok(false) => return Some(Err(yo_core::Error::Network("inbox ack did not complete".into()))),
        Err(error) => return Some(Err(error)),
    }
    let mut events = match listener.deliver_waiting() {
        Ok(events) => events,
        Err(error) => return Some(Err(error)),
    };
    if stop() {
        if !events.is_empty() {
            listener.client().hand_back(&events);
        }
        return None;
    }
    // Bind before matching so the MutexGuard drops before `hand_back` locks the client on error.
    let maintained = listener.client().maintenance_shared();
    match maintained {
        Ok(received) => events.extend(received),
        Err(error) => {
            if !events.is_empty() {
                listener.client().hand_back(&events);
            }
            return Some(Err(error));
        }
    }
    match listener.deliver_waiting() {
        Ok(more) => events.extend(more),
        Err(error) => {
            if !events.is_empty() {
                listener.client().hand_back(&events);
            }
            return Some(Err(error));
        }
    }
    Some(Ok(events))
}

/// One sync round: pending inbox acks (beside the rest), waiting outbox deliveries, and the inbox long poll all run
/// without holding the client mutex, so concurrent commands on the control socket or `yo serve` do not wait behind them. Returns `None` if
/// `stop()` became true before the long poll started.
fn sync_round(listener: &Listener, wait_s: u64, stop: &dyn Fn() -> bool) -> Option<yo_core::Result<Vec<Event>>> {
    if stop() {
        return None;
    }
    // What comes meanwhile (another probe) is answered at once, not after a round trip through the mesh.
    let acking = match listener.ack_beside() {
        Ok(acking) => acking,
        Err(error) => return Some(Err(error)),
    };
    let begun = listener.client().sync_begin_shared_no_ack(wait_s);
    let (wait, deliveries) = match begun {
        Ok(pair) => pair,
        Err(error) => return Some(Err(error)),
    };
    let mut events = match deliveries {
        Some(deliveries) => match listener.deliver_shared(deliveries) {
            Ok(events) => events,
            Err(error) => return Some(Err(error)),
        },
        None => Vec::new(),
    };
    if stop() {
        if !events.is_empty() {
            listener.client().hand_back(&events);
        }
        return None;
    }
    let response = match listener.poll(&wait, acking) {
        Ok(response) => response,
        Err(error) => {
            if !events.is_empty() {
                listener.client().hand_back(&events);
            }
            return Some(Err(error));
        }
    };
    yo_core::timing::note("listen: inbox answered");
    // Printed before they are saved: a bot's answer goes first (`sync_end_unsaved`), the save after.
    // Bind before matching so the MutexGuard drops before `hand_back` locks the client on error.
    let received = listener.client().sync_end_unsaved(&wait, response);
    match received {
        Ok(received) => {
            events.extend(received);
            Some(Ok(events))
        }
        Err(error) => {
            if !events.is_empty() {
                listener.client().hand_back(&events);
            }
            Some(Err(error))
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::AtomicBool;
    use std::sync::Arc;
    use yo_core::statedb::{DbStore, Loaded, StateDb};
    use yo_core::{Push, Response, SendYo};

    /// Transport wrapper that blocks one matching request until `release` fires (or `delay` elapses).
    /// Blocking on a channel makes overlap with a concurrent command deterministic while still timing out at `delay`
    /// if the caller holds the client mutex across the request.
    struct GatedTransport {
        inner: Arc<yo_tests::Http>,
        method: &'static str,
        path: String,
        delay: Duration,
        armed: AtomicBool,
        in_flight: AtomicBool,
        entered: Mutex<Option<SyncSender<()>>>,
        release: Mutex<Option<Receiver<()>>>,
    }

    impl Transport for GatedTransport {
        fn request(
            &self,
            method: &str,
            path: &str,
            headers: &[(String, String)],
            body: &[u8],
        ) -> Result<Response, String> {
            if method == self.method && path == self.path && self.armed.swap(false, Ordering::SeqCst) {
                self.in_flight.store(true, Ordering::SeqCst);
                if let Some(tx) = self.entered.lock().unwrap().take() {
                    let _ = tx.send(());
                }
                if let Some(rx) = self.release.lock().unwrap().take() {
                    let _ = rx.recv_timeout(self.delay);
                } else {
                    std::thread::sleep(self.delay);
                }
                self.in_flight.store(false, Ordering::SeqCst);
            }
            self.inner.request(method, path, headers, body)
        }
    }

    fn test_config(name: &str) -> Config {
        let dir =
            std::env::temp_dir().join(format!("yo-listen-{name}-{}-{}", std::process::id(), yo_tests::random_u64()));
        std::fs::create_dir_all(&dir).unwrap();
        Config {
            state: dir,
            hub: None,
            network: None,
            trust_roots: Vec::new(),
            zk_params: None,
            recovery_lookups: None,
            ohttp_keys: Vec::new(),
            small_envelopes: false,
        }
    }

    /// Registers a `StateDb`-backed client with `transport` and warms sessions with `alice` and `bob`.
    fn backed_bot(
        config: &Config,
        key: [u8; 32],
        transport: Arc<dyn Transport>,
        alice: &mut Client,
        bob: &mut Client,
    ) -> (Client, Arc<StateDb>) {
        let db = Arc::new(StateDb::open_fresh(config.state.join("state.sqlite"), key, Arc::new(|_| {})).unwrap());
        let store = Arc::new(DbStore::new(db.clone(), None, None).read_on_demand());
        let mut bot = Client::register_username_saved(
            transport,
            store,
            key,
            &yo_tests::username(yo_tests::name_number()),
            None,
            None,
            None,
            Push::none(),
            None,
        )
        .unwrap();

        alice.send_yo(bot.user_id()).unwrap();
        let events = bot.sync(0).unwrap();
        assert_eq!(events.iter().filter(|e| matches!(e, Event::Message { .. })).count(), 1);
        bot.after_sync().unwrap();
        bot.send_yo(alice.user_id()).unwrap();
        let _ = alice.sync(0).unwrap();
        // As an app does after each fetch: her key goes to the bot, whose receipts then go to her (sealed, never signed).
        alice.after_sync().unwrap();
        bot.send_yo(bob.user_id()).unwrap();
        let bob_init = bob.sync(0).unwrap();
        assert_eq!(bob_init.iter().filter(|e| matches!(e, Event::Message { .. })).count(), 1);
        bob.after_sync().unwrap();
        let _ = bot.sync(0).unwrap();
        bot.after_sync().unwrap();
        (bot, db)
    }

    #[test]
    fn concurrent_send_does_not_wait_for_slow_inbox_ack() {
        let hub = yo_tests::TestHub::start();
        let mut alice =
            yo_tests::register(yo_tests::Http::new(hub.url()), &yo_tests::username(yo_tests::name_number()), None);
        let mut bob =
            yo_tests::register(yo_tests::Http::new(hub.url()), &yo_tests::username(yo_tests::name_number()), None);

        let config = test_config("ack");
        let key = [6u8; 32];
        let (entered_tx, entered_rx) = sync_channel(1);
        let (release_tx, release_rx) = sync_channel(1);
        let transport = Arc::new(GatedTransport {
            inner: yo_tests::Http::new(hub.url()),
            method: "POST",
            path: oyip::net::api::INBOX_ACK.to_owned(),
            delay: Duration::from_millis(300),
            armed: AtomicBool::new(false),
            in_flight: AtomicBool::new(false),
            entered: Mutex::new(Some(entered_tx)),
            release: Mutex::new(Some(release_rx)),
        });
        let (mut bot, db) = backed_bot(&config, key, transport.clone(), &mut alice, &mut bob);
        // Stateless bot (like PING): no receipts or transcripts, so POST /v1/inbox/ack is the sole pre-poll request.
        bot.set_stateless().unwrap();
        let bot_user = bot.user_id().to_owned();

        let client = Mutex::new(bot);
        let out: Out = Mutex::new(Some(Box::new(std::io::sink())));
        let listener = Listener {
            client: &client,
            config: &config,
            out: &out,
            exit_on_close: false,
            manual_ack: false,
            drain: None,
            running: AtomicUsize::new(0),
            begun: AtomicUsize::new(0),
            brake: Default::default(),
            acking: Default::default(),
            claims: None,
            held: Mutex::default(),
            under_way: Default::default(),
            delivering: Default::default(),
            trying: Default::default(),
        };

        // Round 1: receive Alice's Yo and persist it so its inbox id is queued for POST /v1/inbox/ack in round 2.
        alice.send_yo(&bot_user).unwrap();
        let round1 = sync_round(&listener, 0, &|| false).unwrap().unwrap();
        assert_eq!(round1.iter().filter(|e| matches!(e, Event::Message { .. })).count(), 1);
        listener.client().save_handed().unwrap();
        listener.acknowledge(&round1);

        // Round 2: delay POST /v1/inbox/ack by 300 ms and fire a concurrent `send` to Bob while it is in flight.
        transport.armed.store(true, Ordering::SeqCst);
        let (send_elapsed, completed_while_in_flight) = std::thread::scope(|scope| {
            let syncing = scope.spawn(|| sync_round(&listener, 0, &|| false));
            entered_rx.recv_timeout(Duration::from_secs(5)).expect("POST /v1/inbox/ack started");
            let start = Instant::now();
            let answer = listener.run(Some(vec!["send".to_owned(), bob.user_id().to_owned()]), None);
            let elapsed = start.elapsed();
            let in_flight = transport.in_flight.load(Ordering::SeqCst);
            let _ = release_tx.send(());
            assert_eq!(answer["code"], 0, "{answer}");
            assert_eq!(answer["out"]["sent"], true, "{answer}");
            let round2 = syncing.join().unwrap().unwrap().unwrap();
            assert!(round2.is_empty(), "no redelivery after ack in round2: {round2:?}");
            (elapsed, in_flight)
        });

        assert!(completed_while_in_flight, "send did not finish while POST /v1/inbox/ack was still in flight");
        assert!(
            send_elapsed < Duration::from_millis(150),
            "concurrent send waited {send_elapsed:?} behind 300 ms POST /v1/inbox/ack"
        );

        // Round 3 confirms Alice's message was acknowledged at the hub (0 duplicates).
        let round3 = sync_round(&listener, 0, &|| false).unwrap().unwrap();
        assert!(round3.is_empty(), "alice message reappeared after ack: {round3:?}");

        // Verify Bob received the Yo exactly once (0 lost, 0 duplicates).
        let bob_events = bob.sync(0).unwrap();
        assert_eq!(bob_events.iter().filter(|e| matches!(e, Event::Message { .. })).count(), 1);
        let bob_again = bob.sync(0).unwrap();
        assert!(bob_again.iter().all(|e| !matches!(e, Event::Message { .. })));

        // Reopen state.sqlite from disk: outbox drained and state intact.
        let (loaded, backing) = db.load_backed(&key).unwrap();
        let Loaded::Newer { state, records, .. } = loaded else {
            panic!("state.sqlite did not load");
        };
        let (reopened, _) =
            Client::from_backed_snapshot(yo_tests::Http::new(hub.url()), *state, records, backing).unwrap();
        assert_eq!(reopened.waiting(), 0, "outbox must be drained on disk");
        let _ = std::fs::remove_dir_all(&config.state);
    }

    #[test]
    fn concurrent_send_does_not_wait_for_slow_outbox_delivery() {
        let hub = yo_tests::TestHub::start();
        let mut alice =
            yo_tests::register(yo_tests::Http::new(hub.url()), &yo_tests::username(yo_tests::name_number()), None);
        let mut bob =
            yo_tests::register(yo_tests::Http::new(hub.url()), &yo_tests::username(yo_tests::name_number()), None);

        let config = test_config("deliver");
        let key = [7u8; 32];
        let alice_deliver = oyip::net::api::deliver_path(&yo_tests::user_id(alice.user_id()));
        let (entered_tx, entered_rx) = sync_channel(1);
        let (release_tx, release_rx) = sync_channel(1);
        let transport = Arc::new(GatedTransport {
            inner: yo_tests::Http::new(hub.url()),
            method: "POST",
            path: alice_deliver,
            delay: Duration::from_millis(300),
            armed: AtomicBool::new(false),
            in_flight: AtomicBool::new(false),
            entered: Mutex::new(Some(entered_tx)),
            release: Mutex::new(Some(release_rx)),
        });
        let (bot, db) = backed_bot(&config, key, transport.clone(), &mut alice, &mut bob);
        let bot_user = bot.user_id().to_owned();

        let client = Mutex::new(bot);
        let out: Out = Mutex::new(Some(Box::new(std::io::sink())));
        let listener = Listener {
            client: &client,
            config: &config,
            out: &out,
            exit_on_close: false,
            manual_ack: false,
            drain: None,
            running: AtomicUsize::new(0),
            begun: AtomicUsize::new(0),
            brake: Default::default(),
            acking: Default::default(),
            claims: None,
            held: Mutex::default(),
            under_way: Default::default(),
            delivering: Default::default(),
            trying: Default::default(),
        };

        // Alice sends a fresh Yo; round 1 receives and saves it, queueing a delivery receipt for Alice in round 2.
        alice.send_yo(&bot_user).unwrap();
        let round1 = sync_round(&listener, 0, &|| false).unwrap().unwrap();
        assert_eq!(round1.iter().filter(|e| matches!(e, Event::Message { .. })).count(), 1);
        listener.client().save_handed().unwrap();
        listener.acknowledge(&round1);

        // Arm a 300 ms gated delay on the listener's outbox delivery (receipt to Alice) in round 2.
        transport.armed.store(true, Ordering::SeqCst);
        let (send_elapsed, completed_while_in_flight) = std::thread::scope(|scope| {
            let syncing = scope.spawn(|| sync_round(&listener, 0, &|| false));
            entered_rx.recv_timeout(Duration::from_secs(5)).expect("outbox delivery started");
            let start = Instant::now();
            let answer = listener.run(Some(vec!["send".to_owned(), bob.user_id().to_owned()]), None);
            let elapsed = start.elapsed();
            let in_flight = transport.in_flight.load(Ordering::SeqCst);
            let _ = release_tx.send(());
            assert_eq!(answer["code"], 0, "{answer}");
            assert_eq!(answer["out"]["sent"], true, "{answer}");
            let round2 = syncing.join().unwrap().unwrap().unwrap();
            assert!(round2.is_empty(), "no spurious events in round2: {round2:?}");
            (elapsed, in_flight)
        });

        assert!(completed_while_in_flight, "send did not finish while outbox delivery was still in flight");
        assert!(
            send_elapsed < Duration::from_millis(100),
            "concurrent send waited {send_elapsed:?} behind 300 ms outbox delivery"
        );

        // Verify Bob received the Yo exactly once (0 lost, 0 duplicates).
        let bob_events = bob.sync(0).unwrap();
        let bob_msgs: Vec<_> = bob_events.iter().filter(|e| matches!(e, Event::Message { .. })).collect();
        assert_eq!(bob_msgs.len(), 1, "bob expected 1 message, got {bob_events:?}");
        let bob_again = bob.sync(0).unwrap();
        assert!(
            bob_again.iter().all(|e| !matches!(e, Event::Message { .. })),
            "bob got duplicate message: {bob_again:?}"
        );

        // Reopen state.sqlite from disk: outbox drained and acknowledged events cleared (no replay after restart).
        let (loaded, backing) = db.load_backed(&key).unwrap();
        let Loaded::Newer { state, records, .. } = loaded else {
            panic!("state.sqlite did not load");
        };
        let (reopened, _) =
            Client::from_backed_snapshot(yo_tests::Http::new(hub.url()), *state, records, backing).unwrap();
        assert_eq!(reopened.waiting(), 0, "outbox must be drained on disk");
        let _ = std::fs::remove_dir_all(&config.state);
    }

    #[test]
    fn concurrent_send_does_not_wait_for_slow_maintenance_delivery() {
        let hub = yo_tests::TestHub::start();
        let mut alice =
            yo_tests::register(yo_tests::Http::new(hub.url()), &yo_tests::username(yo_tests::name_number()), None);
        let mut bob =
            yo_tests::register(yo_tests::Http::new(hub.url()), &yo_tests::username(yo_tests::name_number()), None);

        let config = test_config("maint");
        let key = [8u8; 32];
        let alice_deliver = oyip::net::api::deliver_path(&yo_tests::user_id(alice.user_id()));
        let (entered_tx, entered_rx) = sync_channel(1);
        let (release_tx, release_rx) = sync_channel(1);
        let transport = Arc::new(GatedTransport {
            inner: yo_tests::Http::new(hub.url()),
            method: "POST",
            path: alice_deliver,
            delay: Duration::from_millis(300),
            armed: AtomicBool::new(false),
            in_flight: AtomicBool::new(false),
            entered: Mutex::new(Some(entered_tx)),
            release: Mutex::new(Some(release_rx)),
        });
        let (bot, db) = backed_bot(&config, key, transport.clone(), &mut alice, &mut bob);
        let bot_user = bot.user_id().to_owned();

        let client = Mutex::new(bot);
        let out: Out = Mutex::new(Some(Box::new(std::io::sink())));
        let listener = Listener {
            client: &client,
            config: &config,
            out: &out,
            exit_on_close: false,
            manual_ack: false,
            drain: None,
            running: AtomicUsize::new(0),
            begun: AtomicUsize::new(0),
            brake: Default::default(),
            acking: Default::default(),
            claims: None,
            held: Mutex::default(),
            under_way: Default::default(),
            delivering: Default::default(),
            trying: Default::default(),
        };

        // Alice sends a Yo; maintenance_shared receives it and queues a receipt delivered outside the lock.
        alice.send_yo(&bot_user).unwrap();
        transport.armed.store(true, Ordering::SeqCst);
        let (send_elapsed, completed_while_in_flight) = std::thread::scope(|scope| {
            let maintaining = scope.spawn(|| maintain_round(&listener, &|| false));
            entered_rx.recv_timeout(Duration::from_secs(5)).expect("maintenance outbox delivery started");
            let start = Instant::now();
            let answer = listener.run(Some(vec!["send".to_owned(), bob.user_id().to_owned()]), None);
            let elapsed = start.elapsed();
            let in_flight = transport.in_flight.load(Ordering::SeqCst);
            let _ = release_tx.send(());
            assert_eq!(answer["code"], 0, "{answer}");
            assert_eq!(answer["out"]["sent"], true, "{answer}");
            let events = maintaining.join().unwrap().unwrap().unwrap();
            assert_eq!(events.iter().filter(|e| matches!(e, Event::Message { .. })).count(), 1);
            listener.acknowledge(&events);
            (elapsed, in_flight)
        });

        assert!(completed_while_in_flight, "send did not finish while maintenance delivery was still in flight");
        assert!(
            send_elapsed < Duration::from_millis(100),
            "concurrent send waited {send_elapsed:?} behind 300 ms maintenance delivery"
        );

        let bob_events = bob.sync(0).unwrap();
        assert_eq!(bob_events.iter().filter(|e| matches!(e, Event::Message { .. })).count(), 1);
        let (loaded, backing) = db.load_backed(&key).unwrap();
        let Loaded::Newer { state, records, .. } = loaded else {
            panic!("state.sqlite did not load");
        };
        let (reopened, _) =
            Client::from_backed_snapshot(yo_tests::Http::new(hub.url()), *state, records, backing).unwrap();
        assert_eq!(reopened.waiting(), 0, "outbox must be drained on disk");
        let _ = std::fs::remove_dir_all(&config.state);
    }

    #[test]
    fn sync_round_stops_before_long_poll_when_stop_turns_true_during_delivery() {
        let hub = yo_tests::TestHub::start();
        let mut alice =
            yo_tests::register(yo_tests::Http::new(hub.url()), &yo_tests::username(yo_tests::name_number()), None);
        let mut bob =
            yo_tests::register(yo_tests::Http::new(hub.url()), &yo_tests::username(yo_tests::name_number()), None);

        let config = test_config("stop");
        let key = [9u8; 32];
        let alice_deliver = oyip::net::api::deliver_path(&yo_tests::user_id(alice.user_id()));
        let (entered_tx, entered_rx) = sync_channel(1);
        let (release_tx, release_rx) = sync_channel(1);
        let transport = Arc::new(GatedTransport {
            inner: yo_tests::Http::new(hub.url()),
            method: "POST",
            path: alice_deliver,
            delay: Duration::from_millis(300),
            armed: AtomicBool::new(false),
            in_flight: AtomicBool::new(false),
            entered: Mutex::new(Some(entered_tx)),
            release: Mutex::new(Some(release_rx)),
        });
        let (bot, _db) = backed_bot(&config, key, transport.clone(), &mut alice, &mut bob);
        let bot_user = bot.user_id().to_owned();

        let client = Mutex::new(bot);
        let out: Out = Mutex::new(Some(Box::new(std::io::sink())));
        let listener = Listener {
            client: &client,
            config: &config,
            out: &out,
            exit_on_close: false,
            manual_ack: false,
            drain: None,
            running: AtomicUsize::new(0),
            begun: AtomicUsize::new(0),
            brake: Default::default(),
            acking: Default::default(),
            claims: None,
            held: Mutex::default(),
            under_way: Default::default(),
            delivering: Default::default(),
            trying: Default::default(),
        };

        alice.send_yo(&bot_user).unwrap();
        let round1 = sync_round(&listener, 0, &|| false).unwrap().unwrap();
        listener.client().save_handed().unwrap();
        listener.acknowledge(&round1);

        // While outbox delivery is in flight, flip `stop` to true: sync_round must return None without starting the
        // 25-second long poll.
        let stopped = AtomicBool::new(false);
        transport.armed.store(true, Ordering::SeqCst);
        let outcome = std::thread::scope(|scope| {
            let syncing = scope.spawn(|| sync_round(&listener, WAIT_S, &|| stopped.load(Ordering::SeqCst)));
            entered_rx.recv_timeout(Duration::from_secs(5)).expect("delivery started");
            stopped.store(true, Ordering::SeqCst);
            let _ = release_tx.send(());
            syncing.join().unwrap()
        });
        assert!(outcome.is_none(), "sync_round should stop before long poll");
        let _ = std::fs::remove_dir_all(&config.state);
    }

    #[test]
    fn ack_waiting_retries_on_401_drains_new_unacked_and_surfaces_410() {
        let hub = yo_tests::TestHub::start();
        let mut alice =
            yo_tests::register(yo_tests::Http::new(hub.url()), &yo_tests::username(yo_tests::name_number()), None);
        let mut bob =
            yo_tests::register(yo_tests::Http::new(hub.url()), &yo_tests::username(yo_tests::name_number()), None);

        let config = test_config("ack-edges");
        let key = [11u8; 32];
        let http = yo_tests::Http::new(hub.url());
        let (entered_tx, entered_rx) = sync_channel(1);
        let (release_tx, release_rx) = sync_channel(1);
        let transport = Arc::new(GatedTransport {
            inner: http.clone(),
            method: "POST",
            path: oyip::net::api::INBOX_ACK.to_owned(),
            delay: Duration::from_secs(5),
            armed: AtomicBool::new(false),
            in_flight: AtomicBool::new(false),
            entered: Mutex::new(Some(entered_tx)),
            release: Mutex::new(Some(release_rx)),
        });
        let (mut bot, _db) = backed_bot(&config, key, transport.clone(), &mut alice, &mut bob);
        bot.set_stateless().unwrap();
        let bot_user = bot.user_id().to_owned();

        let client = Mutex::new(bot);
        let out: Out = Mutex::new(Some(Box::new(std::io::sink())));
        let listener = Listener {
            client: &client,
            config: &config,
            out: &out,
            exit_on_close: false,
            manual_ack: false,
            drain: None,
            running: AtomicUsize::new(0),
            begun: AtomicUsize::new(0),
            brake: Default::default(),
            acking: Default::default(),
            claims: None,
            held: Mutex::default(),
            under_way: Default::default(),
            delivering: Default::default(),
            trying: Default::default(),
        };

        // 1) 401 on POST /v1/inbox/ack: ack_waiting retries once with a fresh signature and drains the ack.
        alice.send_yo(&bot_user).unwrap();
        let round1 = sync_round(&listener, 0, &|| false).unwrap().unwrap();
        assert_eq!(round1.iter().filter(|e| matches!(e, Event::Message { .. })).count(), 1);
        listener.client().save_handed().unwrap();
        listener.acknowledge(&round1);

        http.fault(oyip::net::api::INBOX_ACK, yo_tests::Fault::Answer(401));
        assert!(listener.ack_waiting(&|| false).unwrap());
        assert!(listener.client().ack_begin().is_none(), "401 retry should have drained unacked");
        let after_401 = sync_round(&listener, 0, &|| false).unwrap().unwrap();
        assert!(after_401.is_empty(), "hub must not redeliver after retried ack: {after_401:?}");

        // 2) New unacked id saved while ack_waiting()'s first POST is in flight: the SAME ack_waiting() call loops
        // and drains the second batch too.
        alice.send_yo(&bot_user).unwrap();
        let round2 = sync_round(&listener, 0, &|| false).unwrap().unwrap();
        assert_eq!(round2.iter().filter(|e| matches!(e, Event::Message { .. })).count(), 1);
        listener.client().save_handed().unwrap();
        listener.acknowledge(&round2);

        transport.armed.store(true, Ordering::SeqCst);
        let drained = std::thread::scope(|scope| {
            let acking = scope.spawn(|| listener.ack_waiting(&|| false));
            entered_rx.recv_timeout(Duration::from_secs(5)).expect("first ack in flight");
            // While batch 1 is in flight, receive and save another Yo from Alice so its id enters `unacked`.
            alice.send_yo(&bot_user).unwrap();
            let wait = listener.client().sync_begin_shared_no_ack(0).unwrap().0;
            let resp = wait.send();
            let extra = listener.client().sync_end_unsaved(&wait, resp).unwrap();
            assert_eq!(extra.iter().filter(|e| matches!(e, Event::Message { .. })).count(), 1);
            listener.client().save_handed().unwrap();
            listener.acknowledge(&extra);
            let _ = release_tx.send(());
            acking.join().unwrap().unwrap()
        });
        assert!(drained, "single ack_waiting() call should have drained both batches");
        assert!(listener.client().ack_begin().is_none(), "second batch must be drained in the same call");
        let after_both = sync_round(&listener, 0, &|| false).unwrap().unwrap();
        assert!(after_both.is_empty(), "neither message should be redelivered: {after_both:?}");

        // 3) 410 GONE (`inactive`) surfaces Error::Replaced and preserves removed_as_inactive().
        alice.send_yo(&bot_user).unwrap();
        let round3 = sync_round(&listener, 0, &|| false).unwrap().unwrap();
        assert_eq!(round3.iter().filter(|e| matches!(e, Event::Message { .. })).count(), 1);
        listener.client().save_handed().unwrap();
        listener.acknowledge(&round3);

        http.fault(oyip::net::api::INBOX_ACK, yo_tests::Fault::Body(410, b"inactive"));
        let err = listener.ack_waiting(&|| false).unwrap_err();
        assert!(crate::gone(&err), "expected Replaced error on 410, got {err:?}");
        assert!(listener.client().removed_as_inactive(), "inactive reason must be preserved");
        let _ = std::fs::remove_dir_all(&config.state);
    }

    /// What comes while an ack is still on its way (a quarter of a second over a mesh) is printed at once, not after
    /// it (PING answered the second of two probes so late); and each thing once, though the hub hands out again what it
    /// was not told yet.
    #[test]
    fn what_comes_during_an_ack_is_printed_before_the_ack_is_answered_and_once() {
        #[derive(Clone, Default)]
        struct Lines(Arc<Mutex<Vec<u8>>>);
        impl Write for Lines {
            fn write(&mut self, bytes: &[u8]) -> std::io::Result<usize> {
                self.0.lock().unwrap().write(bytes)
            }
            fn flush(&mut self) -> std::io::Result<()> {
                Ok(())
            }
        }
        let hub = yo_tests::TestHub::start();
        let someone = || {
            let name = yo_tests::username(yo_tests::name_number());
            yo_tests::register(yo_tests::Http::new(hub.url()), &name, None)
        };
        let (mut alice, mut bob) = (someone(), someone());
        let config = test_config("ack-beside");
        let (entered_tx, entered_rx) = sync_channel(1);
        let (release_tx, release_rx) = sync_channel(1);
        let transport = Arc::new(GatedTransport {
            inner: yo_tests::Http::new(hub.url()),
            method: "POST",
            path: oyip::net::api::INBOX_ACK.to_owned(),
            delay: Duration::from_secs(5),
            armed: AtomicBool::new(false),
            in_flight: AtomicBool::new(false),
            entered: Mutex::new(Some(entered_tx)),
            release: Mutex::new(Some(release_rx)),
        });
        let (mut bot, _db) = backed_bot(&config, [13u8; 32], transport.clone(), &mut alice, &mut bob);
        bot.set_stateless().unwrap();
        let bot_user = bot.user_id().to_owned();
        let client = Mutex::new(bot);
        let lines = Lines::default();
        let out: Out = Mutex::new(Some(Box::new(lines.clone())));
        let listener = test_listener(&client, &config, &out);
        let printed = || lines.0.lock().unwrap().iter().filter(|b| **b == b'\n').count();
        let until = |what: &dyn Fn() -> bool, most: u64| {
            let end = Instant::now() + Duration::from_secs(most);
            while !what() && Instant::now() < end {
                std::thread::sleep(Duration::from_millis(5));
            }
            what()
        };
        let stopped = AtomicBool::new(false);
        let (early, after) = std::thread::scope(|scope| {
            scope
                .spawn(|| receive_with(&listener, &|| stopped.load(Ordering::SeqCst), Some(Instant::now()), &|_| None));
            transport.armed.store(true, Ordering::SeqCst);
            alice.send_yo(&bot_user).unwrap();
            entered_rx.recv_timeout(Duration::from_secs(5)).expect("the first ack");
            assert_eq!(printed(), 1);
            alice.send_yo(&bot_user).unwrap();
            let early = until(&|| printed() == 2, 2) && transport.in_flight.load(Ordering::SeqCst);
            let _ = release_tx.send(());
            assert!(until(&|| printed() >= 2, 5), "the second never came");
            // Told of both in the end, no ack left over.
            let told = until(&|| listener.client().ack_begin().is_none(), 5);
            stopped.store(true, Ordering::SeqCst);
            alice.send_yo(&bot_user).unwrap(); // ends the long poll
            (early, told)
        });
        assert!(early, "the second waited for the ack of the first");
        assert!(after, "never acknowledged");
        assert_eq!(printed(), 3, "each once");
        let _ = std::fs::remove_dir_all(&config.state);
    }

    #[test]
    fn a_pause_grows_but_for_senders_the_hub_does_not_name_yet() {
        let (offline, busy) = (yo_core::Error::Network("no connection".into()), yo_core::Error::InboxBusy);
        let mut failures = 0;
        let grown: Vec<u64> = (0..8).map(|_| pause_s(&offline, Some(5_000), &mut failures)).collect();
        assert_eq!(grown, [1, 2, 4, 8, 16, 32, 60, 60]);
        // As long as the core says, however often, and it changes nothing for other failures.
        for (ms, s) in [(0, 2), (30_001, 31), (60_000, 60), (24 * 3600 * 1000, 60)] {
            assert_eq!(pause_s(&busy, Some(ms), &mut failures), s);
        }
        assert_eq!(failures, 8);
        // Nothing parked: the hub itself has too many requests of this device.
        assert_eq!(pause_s(&busy, None, &mut 0), 1);
    }

    #[test]
    fn sync_round_surfaces_replaced_without_deadlocking() {
        let hub = yo_tests::TestHub::start();
        let mut alice =
            yo_tests::register(yo_tests::Http::new(hub.url()), &yo_tests::username(yo_tests::name_number()), None);
        let mut bob =
            yo_tests::register(yo_tests::Http::new(hub.url()), &yo_tests::username(yo_tests::name_number()), None);

        let config = test_config("replaced");
        let key = [10u8; 32];
        let http = yo_tests::Http::new(hub.url());
        let (bot, _db) = backed_bot(&config, key, http.clone(), &mut alice, &mut bob);

        let client = Mutex::new(bot);
        let out: Out = Mutex::new(Some(Box::new(std::io::sink())));
        let listener = Listener {
            client: &client,
            config: &config,
            out: &out,
            exit_on_close: false,
            manual_ack: false,
            drain: None,
            running: AtomicUsize::new(0),
            begun: AtomicUsize::new(0),
            brake: Default::default(),
            acking: Default::default(),
            claims: None,
            held: Mutex::default(),
            under_way: Default::default(),
            delivering: Default::default(),
            trying: Default::default(),
        };

        http.fault("/v1/inbox", yo_tests::Fault::Answer(410));
        let err = sync_round(&listener, 0, &|| false).unwrap().unwrap_err();
        assert!(crate::gone(&err), "expected Replaced/gone error, got {err:?}");
        let _ = std::fs::remove_dir_all(&config.state);
    }

    /// A command whose listener ended with the word "replaced", its Yo queued by then, runs again under its id: nothing
    /// goes any more, and it does not say "sent". With nothing noted, or the hub knowing the device, it goes, once.
    #[test]
    fn a_command_run_again_on_a_replaced_device_sends_nothing() {
        let hub = yo_tests::TestHub::start();
        let someone = || {
            let name = yo_tests::username(yo_tests::name_number());
            yo_tests::register(yo_tests::Http::new(hub.url()), &name, None)
        };
        let (mut alice, mut bob) = (someone(), someone());
        let config = test_config("again");
        let http = yo_tests::Http::new(hub.url());
        let (bot, _db) = backed_bot(&config, [11u8; 32], http.clone(), &mut alice, &mut bob);
        let to = yo_tests::user_id(alice.user_id());
        let command = ["send".to_owned(), alice.user_id().to_owned()];
        let client = Mutex::new(bot);
        let mut yos = || {
            let events = alice.sync(0).unwrap();
            alice.after_sync().unwrap();
            events.iter().filter(|e| matches!(e, Event::Message { .. })).count()
        };
        for (noted, gone) in [(false, false), (true, false), (true, true)] {
            let id = crate::once::new_id().unwrap();
            let context = Context {
                client: &client,
                config: &config,
                listening: false,
                id: Some(&id),
                emit: &|_: Vec<Event>| {},
            };
            http.fault(&oyip::net::api::deliver_path(&to), yo_tests::Fault::Answer(503));
            let first = crate::once::run(&context, &command).map_err(|failure| failure.error);
            assert_eq!(first.unwrap()["sent"], false);
            assert_eq!(yos(), 0);
            if noted {
                crate::commands::note_replaced(&config);
            }
            if gone {
                http.fault("/v1/devices", yo_tests::Fault::Answer(410));
            }
            let again = crate::once::run(&context, &command).map_err(|failure| (failure.code, failure.error));
            match gone {
                true => assert_eq!(again, Err((crate::GONE, "this device was replaced".to_owned()))),
                false => assert_eq!(again.unwrap()["sent"], true),
            }
            assert_eq!(yos(), usize::from(!gone), "noted {noted}, gone {gone}");
        }
        let _ = std::fs::remove_dir_all(&config.state);
    }

    fn test_listener<'a>(client: &'a Mutex<Client>, config: &'a Config, out: &'a Out) -> Listener<'a> {
        Listener {
            client,
            config,
            out,
            exit_on_close: false,
            manual_ack: false,
            drain: None,
            running: AtomicUsize::new(0),
            begun: AtomicUsize::new(0),
            brake: Default::default(),
            acking: Default::default(),
            claims: None,
            held: Mutex::default(),
            under_way: Default::default(),
            delivering: Default::default(),
            trying: Default::default(),
        }
    }

    /// The hub limits lookups (`429`), here or in a listener. Of a name: nothing is queued, and it is an error. Of their
    /// keys: it waits, and says so also when it is asked again and the name cannot be.
    #[test]
    fn a_yo_to_a_name_the_hub_does_not_tell_now_is_never_sent() {
        for listening in [false, true] {
            let mut limits = oy_hub::config::Config::for_tests();
            limits.limits.lookup_per_device_day = 0;
            let hub = yo_tests::TestHub::start_with(limits, "127.0.0.1:0");
            let someone = |http| yo_tests::register(http, &yo_tests::username(yo_tests::name_number()), None);
            let alice = someone(yo_tests::Http::new(hub.url()));
            let send = ["send".to_owned(), alice.username().unwrap().to_owned()];
            let config = test_config("limited");
            let run = |client: &Mutex<Client>, id: &str| {
                let emit = &|_: Vec<Event>| {};
                let context = Context { client, config: &config, listening, id: Some(id), emit };
                crate::once::run(&context, &send).map_err(|failure| failure.code)
            };
            let http = yo_tests::Http::new(hub.url());
            let client = Mutex::new(someone(http.clone()));
            http.fault("/v1/lookup", yo_tests::Fault::Answer(429));
            for _ in 0..2 {
                assert_eq!(run(&client, "name"), Err(crate::FAILED));
                assert!(client.lock().unwrap().outbox_view().is_empty());
                assert_eq!(client.lock().unwrap().command("name"), None, "it may run again");
            }

            let client = Mutex::new(someone(yo_tests::Http::new(hub.url())));
            assert_eq!(run(&client, "keys").unwrap()["sent"], false);
            for _ in 0..2 {
                let answer = run(&client, "keys").unwrap();
                assert_eq!((&answer["sent"], &answer["waiting"]), (&json!(false), &json!("rate_limited")), "{answer}");
                assert!(answer["retry_at_ms"].is_u64(), "{answer}");
            }
            assert_eq!(client.lock().unwrap().outbox_view().iter().map(|e| e.count).sum::<usize>(), 1);
            let _ = std::fs::remove_dir_all(&config.state);
        }
    }

    /// A friend's new key the hub had not heard of yet: with a listener on, its long poll begun before, the Yo goes after
    /// seconds and not with the end of the poll; a friend's new key that stays refused is not tried on and on.
    #[test]
    fn a_yo_refused_too_early_goes_while_the_long_poll_is_on() {
        let hub = yo_tests::TestHub::start();
        let someone = |http| yo_tests::register(http, &yo_tests::username(yo_tests::name_number()), None);
        let mut alice = someone(yo_tests::Http::new(hub.url()));
        let http = yo_tests::Http::new(hub.url());
        let mut bob = someone(http.clone());
        let (a_name, a_id) = (alice.username().unwrap().to_owned(), alice.user_id().to_owned());
        bob.send(&a_name, Content::Yo).unwrap();
        alice.sync(0).unwrap();
        alice.send(bob.user_id(), Content::Yo).unwrap();
        bob.sync(0).unwrap();
        alice.sync(0).unwrap();
        // Each has the other's key, as after the apps' next round: what goes before that is a request.
        for _ in 0..2 {
            for client in [&mut alice, &mut bob] {
                client.maintenance().unwrap();
                client.sync(0).unwrap();
            }
        }
        let (client, config, out) = (Mutex::new(bob), test_config("early"), Mutex::new(None));
        let listener = test_listener(&client, &config, &out);
        let deliver = oyip::net::api::deliver_path(&yo_tests::user_id(&a_id));
        let refused = || (0..50).for_each(|_| http.fault(&deliver, yo_tests::Fault::Answer(403)));
        let send = || {
            let (ours, theirs) = UnixStream::pair().unwrap();
            (&ours).write_all(format!("{}\n", json!(["send", a_name])).as_bytes()).unwrap();
            let began = Instant::now();
            listener.command(theirs);
            began.elapsed()
        };
        let mut yos = || alice.sync(0).unwrap().iter().filter(|e| matches!(e, Event::Message { .. })).count();
        // The hub hears of the key a second later. That the Yo waits is told nowhere: it may be a block.
        refused();
        let took = std::thread::scope(|scope| {
            scope.spawn(|| {
                std::thread::sleep(Duration::from_secs(1));
                let client = client.lock().unwrap();
                assert_eq!((client.waiting(), client.outbox_diagnosis().len()), (0, 1), "it waits, untold");
                assert!(client.key_due().is_some(), "and the listener is told when to try");
                http.faults.lock().unwrap().clear();
            });
            send()
        });
        assert_eq!((yos(), client.lock().unwrap().outbox_diagnosis().len()), (1, 0), "{took:?}");
        assert!((2..15).contains(&took.as_secs()), "{took:?}");
        // Always refused: a few tries, then the long poll's.
        refused();
        let took = send();
        assert!(took.as_secs() < 60, "{took:?}");
        assert_eq!((yos(), client.lock().unwrap().outbox_diagnosis().len()), (0, 1), "{took:?}");
        let _ = std::fs::remove_dir_all(&config.state);
    }

    /// A Yo the hub refuses for good leaves the outbox: it was not sent, though nothing waits.
    #[test]
    fn a_yo_the_hub_refuses_for_good_is_not_sent() {
        for status in [403, 404] {
            let hub = yo_tests::TestHub::start();
            let someone = |http| yo_tests::register(http, &yo_tests::username(yo_tests::name_number()), None);
            let alice = someone(yo_tests::Http::new(hub.url()));
            let http = yo_tests::Http::new(hub.url());
            let (client, config) = (Mutex::new(someone(http.clone())), test_config("refused"));
            let send = ["send".to_owned(), alice.username().unwrap().to_owned()];
            // Twice: the core reads anew after the first, and asks once more.
            let deliver = oyip::net::api::deliver_path(&yo_tests::user_id(alice.user_id()));
            (0..2).for_each(|_| http.fault(&deliver, yo_tests::Fault::Answer(status)));
            let emit = &|_: Vec<Event>| {};
            let context = Context { client: &client, config: &config, listening: false, id: Some("one"), emit };
            for _ in 0..2 {
                let answer = crate::once::run(&context, &send).map_err(|failure| failure.code);
                assert_eq!(answer, Err(crate::FAILED), "{status}");
            }
            assert!(client.lock().unwrap().outbox_view().is_empty(), "{status}");
            let _ = std::fs::remove_dir_all(&config.state);
        }
    }

    /// Noted as replaced, and the hub gives no clear answer: no command and no listener sends, or says "sent". Once the
    /// hub knows the device the note is gone and each goes, once. Without the note nothing is asked: it waits as ever.
    #[test]
    fn noted_as_replaced_nothing_goes_without_a_clear_answer() {
        let hub = yo_tests::TestHub::start();
        let someone = || {
            let name = yo_tests::username(yo_tests::name_number());
            yo_tests::register(yo_tests::Http::new(hub.url()), &name, None)
        };
        let (mut alice, mut bob) = (someone(), someone());
        let config = test_config("unclear");
        let http = yo_tests::Http::new(hub.url());
        let (bot, _db) = backed_bot(&config, [12u8; 32], http.clone(), &mut alice, &mut bob);
        let to = yo_tests::user_id(alice.user_id());
        let send = ["send".to_owned(), alice.user_id().to_owned()];
        let client = Mutex::new(bot);
        let mut yos = || {
            let events = alice.sync(0).unwrap();
            alice.after_sync().unwrap();
            events.iter().filter(|e| matches!(e, Event::Message { .. })).count()
        };
        let run = |id: &str, command: &[String]| {
            let emit = &|_: Vec<Event>| {};
            let context = Context { client: &client, config: &config, listening: false, id: Some(id), emit };
            crate::once::run(&context, command).map_err(|failure| (failure.code, failure.retryable, failure.error))
        };
        let new = || crate::once::new_id().unwrap();
        let noted = || crate::account::read_file(&config, "replaced").is_some();
        let (devices, deliver) = ("/v1/devices", oyip::net::api::deliver_path(&to));
        use yo_tests::Fault;
        let unclear: [fn() -> Fault; 3] = [|| Fault::Answer(503), || Fault::Answer(429), || Fault::LoseAnswer];
        for (status, fault) in unclear.into_iter().enumerate() {
            // A new one: not even queued.
            crate::commands::note_replaced(&config);
            let id = new();
            for command in [&send[..], &["sync".to_owned()]] {
                http.fault(devices, fault());
                let (code, retryable, said) = run(&id, command).unwrap_err();
                assert!(code != 0 && code != crate::GONE && retryable, "{status}: {code}");
                assert!(said.contains("may have been replaced") && said.contains("nothing was sent"), "{said}");
            }
            assert!(noted() && client.lock().unwrap().outbox_view().is_empty(), "{status}");
            assert_eq!(yos(), 0, "{status}");
            assert_eq!(run(&id, &send).unwrap()["sent"], true, "{status}: the hub knows the device");
            assert_eq!((yos(), noted()), (1, false), "{status}");

            // One that waits already: it stays, and goes once.
            let id = new();
            http.fault(&deliver, Fault::Answer(503));
            assert_eq!(run(&id, &send).unwrap()["sent"], false);
            crate::commands::note_replaced(&config);
            http.fault(devices, fault());
            let (code, retryable, said) = run(&id, &send).unwrap_err();
            assert!(code != 0 && code != crate::GONE && !retryable && said.contains("do not send it again"), "{said}");
            assert_eq!((yos(), noted()), (0, true), "{status}");
            // Nor does a listener take it along.
            let out: Out = Mutex::new(Some(Box::new(std::io::sink())));
            let listener = test_listener(&client, &config, &out);
            http.fault(devices, fault());
            let rounds = std::sync::atomic::AtomicU32::new(0);
            receive(&listener, &|| rounds.fetch_add(1, Ordering::SeqCst) > 0, None);
            assert_eq!((yos(), noted()), (0, true), "{status}: the listener");
            assert_eq!(run(&id, &send).unwrap()["sent"], true, "{status}");
            assert_eq!((yos(), noted()), (1, false), "{status}");
        }
        // Without the note: not asked, and what the hub does not take waits.
        http.fault(devices, Fault::Answer(410));
        http.fault(&deliver, Fault::Answer(503));
        let id = new();
        assert_eq!(run(&id, &send).unwrap()["sent"], false);
        assert_eq!(yos(), 0);
        assert_eq!(run(&id, &send).unwrap()["sent"], true);
        assert_eq!(yos(), 1);
        let _ = std::fs::remove_dir_all(&config.state);
    }

    #[test]
    fn give_way_waits_for_a_reply_past_the_old_20ms_window() {
        let hub = yo_tests::TestHub::start();
        let bot =
            yo_tests::register(yo_tests::Http::new(hub.url()), &yo_tests::username(yo_tests::name_number()), None);
        let config = test_config("giveway");
        let client = Mutex::new(bot);
        let out: Out = Mutex::new(Some(Box::new(std::io::sink())));
        let listener = Listener {
            client: &client,
            config: &config,
            out: &out,
            exit_on_close: false,
            manual_ack: false,
            drain: None,
            running: AtomicUsize::new(0),
            begun: AtomicUsize::new(0),
            brake: Default::default(),
            acking: Default::default(),
            claims: None,
            held: Mutex::default(),
            under_way: Default::default(),
            delivering: Default::default(),
            trying: Default::default(),
        };

        let begun = listener.begun.load(Ordering::SeqCst);
        let (started_tx, started_rx) = sync_channel(1);
        let finished_after_cmd = std::thread::scope(|scope| {
            let cmd_done = Arc::new(AtomicBool::new(false));
            let done_flag = cmd_done.clone();
            let listener_ref = &listener;
            let waiting = scope.spawn(move || {
                let _ = started_tx.send(());
                listener_ref.give_way(begun);
                done_flag.load(Ordering::SeqCst)
            });
            started_rx.recv_timeout(Duration::from_secs(5)).unwrap();
            // Simulate a bot script taking 45 ms before invoking `yo send`, then 25 ms running it.
            std::thread::sleep(Duration::from_millis(45));
            listener.running.fetch_add(1, Ordering::SeqCst);
            listener.begun.fetch_add(1, Ordering::SeqCst);
            std::thread::sleep(Duration::from_millis(25));
            cmd_done.store(true, Ordering::SeqCst);
            listener.running.fetch_sub(1, Ordering::SeqCst);
            waiting.join().unwrap()
        });
        assert!(finished_after_cmd, "give_way returned before the 45 ms bot reply finished");
        let _ = std::fs::remove_dir_all(&config.state);
    }
}
