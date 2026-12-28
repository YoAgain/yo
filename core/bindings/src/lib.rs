//! The Swift and Kotlin API: a thin UniFFI layer over `yo_core`. Client operations may block on HTTP or SQLite.

/// The transport, the keychain item and the generic helpers are the client core's (namespace `oy`).
pub use oy_client::bindings::{Header, HttpResult, HttpTransport};
use oy_client::identity;
use std::collections::{BTreeMap, HashSet};
use std::panic::Location;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError, TryLockError};
use std::time::{Duration, Instant};
use yo_core::backup::{Door, PasskeyDoor};
use yo_core::bots::Friend as FriendInfo;
use yo_core::connect::ConnectionInfo;
use yo_core::groups::GroupView;
use yo_core::security::SecurityStatus;
use yo_core::shared;
use yo_core::state::Registering;
use yo_core::statedb::{DbStore, Loaded};
use yo_core::{Bots, Connections};
use yo_core::{Client, ContactInfo, Content, Event, SessionInfo};

uniffi::setup_scaffolding!();

mod adding;
mod android;
#[cfg(test)]
mod attestation_tests;
mod given;
#[cfg(test)]
mod help_tests;
mod keychain;
#[cfg(test)]
mod later_tests;
mod list;
#[cfg(test)]
mod name_field_tests;
mod patience;
mod product;
mod qr;
#[cfg(test)]
mod relay_tests;
mod removals;
mod undelivered;
mod vault;
pub use adding::*;
pub use keychain::*;
pub use list::*;
pub use product::*;
pub use qr::*;
pub use removals::*;
pub use undelivered::*;
pub use vault::*;

#[derive(Debug, thiserror::Error, uniffi::Error)]
pub enum YoError {
    #[error("network: {message}")]
    Network { message: String },
    #[error("refused: {status}")]
    Refused { status: u16 },
    /// The phone's date and time are off beyond what the hub's time corrects (spec 4.1), or TLS refused the hub's
    /// certificate for its dates: the user checks them. Nothing was lost.
    #[error("the phone's clock is off")]
    Clock,
    #[error("not on Yo")]
    NotOnYo,
    #[error("blocked")]
    Blocked,
    /// A Yo to a group with no other member left: nobody to send it to (leave it instead).
    #[error("the group is empty")]
    GroupEmpty,
    /// The upload this photo or video shares with other chats is closed (`upload_media_shared`). Nothing was queued:
    /// `media_again`, `upload_media_to`, and its Yo with that. Never told to the person.
    #[error("the shared upload is closed")]
    MediaClosed,
    /// The contact's app is too old: the Yo waits in the outbox until it is updated.
    #[error("the contact must update Yo")]
    Outdated,
    /// A verified contact's key changed: `confirm_identity` first. Nothing was queued.
    #[error("identity not confirmed")]
    Unconfirmed,
    /// The same, found as this message was delivered: it waits in the outbox and goes once the key is confirmed.
    #[error("held until the identity is confirmed")]
    Held,
    #[error("this device was replaced")]
    Replaced,
    /// The account has the most devices (multi-device): register again with `replace` naming one of these.
    #[error("the account has the most devices")]
    DeviceLimit { devices: Vec<YoDevice> },
    #[error("protocol: {message}")]
    Protocol { message: String },
    #[error("state")]
    State,
    /// This client is closed (`close`, or at a step its state was gone or another device's or account's): every step
    /// fails so. The app opens the state again (a new client); never a fault of the state itself (`State`).
    #[error("closed")]
    Closed,
    /// The state could not be saved: nothing that needed it left.
    #[error("save: {message}")]
    Save { message: String },
}

/// What a callback (`StateLock::lock`) threw, if it was no `YoError`.
impl From<uniffi::UnexpectedUniFFICallbackError> for YoError {
    fn from(error: uniffi::UnexpectedUniFFICallbackError) -> Self {
        YoError::Save { message: error.reason }
    }
}

impl From<yo_core::Error> for YoError {
    fn from(error: yo_core::Error) -> Self {
        use yo_core::Error as E;
        match error {
            E::Network(message) if message.starts_with(yo_core::net::CLOCK_FAILURE) => YoError::Clock,
            E::Network(message) => YoError::Network { message },
            E::Clock => YoError::Clock,
            E::Refused(status) => YoError::Refused { status },
            // The address's limit, by the hub or in front of it: "too many tries", never "no connection".
            E::Limited(_) | E::InboxBusy => YoError::Refused { status: 429 },
            E::NoSuchAccount => YoError::NotOnYo,
            E::Blocked => YoError::Blocked,
            E::GroupEmpty => YoError::GroupEmpty,
            E::MediaClosed => YoError::MediaClosed,
            E::Outdated => YoError::Outdated,
            E::Unconfirmed => YoError::Unconfirmed,
            E::Replaced => YoError::Replaced,
            E::DeviceLimit(devices) => {
                YoError::DeviceLimit { devices: devices.into_iter().map(YoDevice::from).collect() }
            }
            E::State => YoError::State,
            E::Save(message) => YoError::Save { message },
            other => YoError::Protocol { message: other.to_string() },
        }
    }
}

fn protocol(what: &str) -> YoError {
    YoError::Protocol { message: what.into() }
}

#[derive(uniffi::Record)]
pub struct SupportMessage {
    pub id: u64,
    pub from_team: bool,
    pub text: String,
    pub created_at: u64,
    pub read_at: u64,
}

/// A thread another device of this account showed (`take_seen`): its notifications go here too.
#[derive(uniffi::Record)]
pub struct SeenThread {
    /// User id (32 hex digits) or group id (64 hex digits).
    pub thread: String,
    /// Shown through the message sent at this time (ms since 1970): what its notifications' ids end in.
    pub through_ms: u64,
}

/// One of this account's devices (`own_devices`): its number, when it registered and was last seen (ms since 1970,
/// to the hour), and the app it named ("ios/202611241344", empty if none).
#[derive(Debug, uniffi::Record)]
pub struct YoDevice {
    pub number: u8,
    pub created_at_ms: u64,
    pub last_seen_ms: u64,
    pub app: String,
    /// Its name as the account's vault has it (Oy spec 2.6); the hub never sees it.
    #[uniffi(default = None)]
    pub name: Option<String>,
}

impl From<yo_core::OwnDevice> for YoDevice {
    fn from(d: yo_core::OwnDevice) -> Self {
        YoDevice {
            number: d.number,
            created_at_ms: d.created_at,
            last_seen_ms: d.last_seen_at,
            app: String::from_utf8_lossy(d.app.as_slice()).into_owned(),
            name: None,
        }
    }
}

#[derive(uniffi::Record)]
pub struct SupportThread {
    pub messages: Vec<SupportMessage>,
    pub unread: u32,
}

/// The turn for writing the shared `StateDb` between an app and its extensions, implemented by the app (iOS: a
/// file lock that expiring background time takes back). Taken around each step that may write, never for a read; the
/// database itself is locked only for a step's final compare-and-swap, never across a request.
#[uniffi::export(with_foreign)]
pub trait StateLock: Send + Sync {
    /// Takes the turn. Refused background time returns an error without a turn; `unlock` follows only a success.
    fn lock(&self) -> Result<(), YoError>;
    /// Whether the turn is still this process's, asked right before each write.
    fn held(&self) -> bool;
    /// Gives it back. `saved`: the state was written in the turn (the other processes may want to look).
    fn unlock(&self, saved: bool);
    /// What the turn is at now, told as it begins and as it goes on: places in the code only ("lib.rs:12 waits for
    /// lib.rs:34"), for the report of a turn held long.
    fn doing(&self, step: String);
    /// Whether the app is in front now: only then may a step wait for the hub while it holds the turn. Never within an
    /// extension's or an intent's request, nor on the way to the background.
    fn front(&self) -> bool;
}

/// A place in the code as reports name it: the file's name and the line.
fn place(at: &Location<'_>) -> String {
    format!("{}:{}", at.file().rsplit(['/', '\\']).next().unwrap_or_default(), at.line())
}

/// How long a step between requests tries for a turn that is refused at once.
const AGAIN: Duration = Duration::from_secs(1);

/// The turn held, given back when dropped (also when the step panics), saying whether the step wrote.
struct Turn<'a> {
    lock: &'a dyn StateLock,
    store: Option<Arc<DbStore>>,
}

impl<'a> Turn<'a> {
    fn take(lock: &'a dyn StateLock, store: Option<Arc<DbStore>>) -> Result<Self, YoError> {
        lock.lock()?;
        Ok(Turn { lock, store })
    }

    /// `take`, refused at once tried again for `AGAIN`: what is under way with the hub is not given up for a turn that
    /// comes a moment later. Nothing ran without it, so nothing goes twice. One waited for in vain is not waited for
    /// again. Never on the main thread, which gets none.
    fn take_again(lock: &'a dyn StateLock, store: Option<Arc<DbStore>>) -> Result<Self, YoError> {
        let (began, mut pause) = (Instant::now(), Duration::from_millis(25));
        loop {
            match Self::take(lock, store.clone()) {
                Err(_) if began.elapsed() + pause < AGAIN => {
                    std::thread::sleep(pause);
                    pause *= 2;
                }
                taken => return taken,
            }
        }
    }
}

impl Drop for Turn<'_> {
    fn drop(&mut self) {
        // Taken back early: the unwritten step is dropped and the next one starts again from the database.
        if let Some(store) = self.store.as_ref().filter(|_| !self.lock.held()) {
            store.took(None);
        }
        self.lock.unlock(self.store.as_ref().is_some_and(|store| store.take_saved()));
    }
}

/// One Yo that more than one process may try to send (a widget's, cut off by iOS, then the app): kept by the app where
/// all of them see it. Every call comes in the turn (`StateLock`), so `take` gives it to one of them only.
#[uniffi::export(with_foreign)]
pub trait OneSend: Send + Sync {
    /// Takes it to queue it. False: another has, or its time is over.
    fn take(&self) -> bool;
    /// Nothing was queued after `take`: it is there to be taken again.
    fn put_back(&self);
    /// It is in the saved outbox: it goes from there, never sent a second time.
    fn queued(&self);
}

/// A send's steps, noting whether a step after its Yo was queued found no turn (`Locked::forget`).
struct Sending<'a> {
    client: &'a YoClient,
    target: &'a shared::Target,
    left: AtomicBool,
    /// A step queued something for the target.
    queued: AtomicBool,
    /// Saved with what a step queues (`Client::for_command`).
    number: Option<&'a str>,
}

impl<'a> Sending<'a> {
    fn new(client: &'a YoClient, target: &'a shared::Target, queued: bool) -> Self {
        Sending { client, target, left: AtomicBool::new(false), queued: AtomicBool::new(queued), number: None }
    }

    /// What a send answers: with its Yo in the saved outbox it succeeded (spec 3.2), though the turn was taken back
    /// before the hub's answer could be. Told as failed, it would be sent a second time.
    fn answer(&self, sent: Result<Vec<Event>, YoError>) -> Result<Vec<YoEvent>, YoError> {
        match sent {
            Err(_) if self.left.load(Ordering::Relaxed) => Ok(Vec::new()),
            Err(YoError::Unconfirmed) if self.queued.load(Ordering::Relaxed) => Err(YoError::Held),
            sent => Ok(self.client.hand_after(sent?)),
        }
    }
}

impl shared::Locked for Sending<'_> {
    type Content = Content;
    type Error = YoError;

    fn step<T>(&self, step: impl FnOnce(&mut Client) -> T) -> Result<T, YoError> {
        self.client.with_again(|c| {
            let before = waits_for(c, self.target);
            let done = c.for_command(self.number, step);
            self.queued.fetch_or(waits_for(c, self.target) > before, Ordering::Relaxed);
            done
        })
    }

    fn forget(&self, deliveries: &yo_core::Deliveries) {
        self.left.store(true, Ordering::Relaxed);
        self.client.forget(deliveries);
    }

    fn in_memory(&self, change: impl FnOnce(&mut Client)) {
        shared::Locked::in_memory(self.client, change);
    }

    fn current(&self) -> Result<(), YoError> {
        self.client.current(|_| ())
    }

    fn front(&self) -> bool {
        shared::Locked::front(self.client)
    }

    /// They are in the state, and `given` knows that no call brought them.
    fn keep(&self, _: Vec<Event>) {}
}

/// How much waits in the outbox for `target`: more after a send that failed, and its message is there.
fn waits_for(c: &Client, target: &shared::Target) -> usize {
    waiting_entries(c, target).iter().map(|e| e.count).sum()
}

fn waiting_entries(c: &Client, target: &shared::Target) -> Vec<yo_core::OutboxEntry> {
    let (user, group) = match target {
        shared::Target::User(to) if Client::is_user_id(to) => (Some(to.to_lowercase()), None),
        shared::Target::User(name) => (c.pinned_contact(name), None),
        shared::Target::Group(id) => (None, Some(id)),
    };
    let ours = |e: &yo_core::OutboxEntry| match group {
        Some(id) => e.group.as_ref() == Some(id),
        None => e.group.is_none() && user.as_ref() == Some(&e.user),
    };
    c.outbox_view().into_iter().filter(ours).collect()
}

/// How long `send_waits` lets a delivery under way end before it says that a Yo waits.
const UNDER_WAY: std::time::Duration = std::time::Duration::from_secs(2);

/// Whether some of what waits for `target` is being posted now, or goes right after that.
fn under_way(c: &Client, target: &shared::Target) -> bool {
    waiting_entries(c, target).iter().any(|e| e.reason == yo_core::OutboxReason::Sending)
}

/// Whether the hub has nothing yet of what was sent to `target`: a group's reached someone once it took one member's.
fn all_waits(c: &Client, target: &shared::Target) -> bool {
    let waiting = waiting_entries(c, target);
    let shared::Target::Group(id) = target else { return !waiting.is_empty() };
    let groups = c.groups();
    let Some(group) = groups.iter().find(|g| g.id == *id) else { return !waiting.is_empty() };
    let mut others = group.members.iter().filter(|m| *m != c.user_id()).peekable();
    others.peek().is_some() && others.all(|m| waiting.iter().any(|e| e.user == *m))
}

/// A step of `send_once`.
enum Once {
    /// Another has it, or its time is over.
    NotOurs,
    Queued(yo_core::Deliveries),
    /// No session yet: nothing changed.
    NoSession,
}
/// Around each access to a `StateDb` (iOS: background time, so the app is never suspended inside SQLite with a lock on
/// the shared database, 0xdead10cc). `begin` false refuses the access; `end` follows every accepted one, its
/// connection closed.
#[uniffi::export(with_foreign)]
pub trait StateAccess: Send + Sync {
    fn begin(&self) -> bool;
    fn end(&self);
}

struct Access(Arc<dyn StateAccess>);

impl yo_core::statedb::Access for Access {
    fn begin(&self) -> bool {
        self.0.begin()
    }
    fn end(&self) {
        self.0.end()
    }
}

/// Receives a fixed error kind, suitable for counted diagnostics.
#[uniffi::export(with_foreign)]
pub trait StateDiagnostics: Send + Sync {
    fn failure(&self, kind: String);
}

/// The account's state, one SQLite database (WAL) the app and its extensions share, opened by each process.
#[derive(uniffi::Object)]
pub struct StateDb(Arc<yo_core::statedb::StateDb>, Mutex<Option<Client>>, patience::Stop);

impl StateDb {
    /// A registration the hub answered (`registration::answered`). One refused for good goes from the database;
    /// `register_replacing_db` still has it, in memory only.
    fn answered(&self, key: &[u8; 32], http: &Arc<dyn yo_core::Transport>, error: yo_core::Error) -> YoError {
        if let yo_core::Error::DeviceLimit(_) = &error {
            *self.aside() = self.unanswered(key, http).unwrap_or_default();
        }
        yo_core::registration::answered(&self.0, error).into()
    }

    /// The registration the hub has not answered yet, none if there is no state or it signed in. It saves nothing.
    fn unanswered(&self, key: &[u8; 32], http: &Arc<dyn yo_core::Transport>) -> yo_core::Result<Option<Client>> {
        let Loaded::Newer { state, records, .. } = self.0.load(None, key)? else { return Ok(None) };
        let (client, _) = Client::from_snapshot(http.clone(), *state, records, false)?;
        Ok(client.is_registering().then_some(client))
    }

    fn aside(&self) -> MutexGuard<'_, Option<Client>> {
        self.1.lock().unwrap_or_else(PoisonError::into_inner)
    }
}

/// A registration given up (`StateDb::give_up_registration`), gone from the database.
#[derive(uniffi::Object)]
pub struct YoGivenUp(Mutex<Client>);

#[uniffi::export]
impl YoGivenUp {
    /// The hub may have taken the device though its answer was lost: it leaves the account, asked once. Only ever this
    /// registration's own device, whose keys were nowhere else. True: gone there. False: the hub has none, or keeps it
    /// (an account's only device; with the vault in force, where Devices removes it).
    pub fn leave(&self) -> Result<bool, YoError> {
        let mut client = self.0.lock().unwrap_or_else(PoisonError::into_inner);
        match client.leave() {
            Err(yo_core::Error::Refused(401)) => Ok(false),
            left => Ok(left?),
        }
    }
}

#[uniffi::export]
impl StateDb {
    /// Opens the current database, creating an empty schema if needed.
    #[uniffi::constructor]
    pub fn open_fresh(
        path: String,
        state_key: Vec<u8>,
        diagnostics: Arc<dyn StateDiagnostics>,
    ) -> Result<Arc<Self>, YoError> {
        let report: yo_core::statedb::Report = Arc::new(move |kind| diagnostics.failure(kind));
        let db = yo_core::statedb::StateDb::open_fresh(path, key_of(state_key)?, report)?;
        Ok(Arc::new(Self(Arc::new(db), Mutex::new(None), patience::Stop::default())))
    }

    /// Every later access to this database runs within `access`.
    pub fn set_access(&self, access: Arc<dyn StateAccess>) {
        self.0.set_access(Some(Arc::new(Access(access))));
    }

    /// Whether there is a state (an account on this phone).
    pub fn has_state(&self) -> Result<bool, YoError> {
        Ok(self.0.word()?.is_some())
    }

    /// Whether the state signed in (its registration answered): an old install's migration is done only then.
    pub fn registered(&self) -> Result<bool, YoError> {
        Ok(self.0.registered::<Content>()?)
    }

    /// The person's Cancel while a sign-in into this database goes on by itself (`patience`): no further try. The call
    /// under way returns its last failure once its request, if one is out, is answered; then `give_up_registration`.
    pub fn stop_trying(&self) {
        self.2.stop();
    }

    /// Given up by the person (Cancel): a registration the hub has not answered yet goes, so no later start finishes it.
    /// None if there was none; a state that signed in stays. Its `leave` is for after, off the person's way.
    pub fn give_up_registration(
        &self,
        transport: Arc<dyn HttpTransport>,
        state_key: Vec<u8>,
    ) -> Result<Option<Arc<YoGivenUp>>, YoError> {
        self.stop_trying();
        *self.aside() = None;
        let http: Arc<dyn yo_core::Transport> = wire(transport);
        let Some(client) = self.unanswered(&key_of(state_key)?, &http)? else { return Ok(None) };
        self.0.clear()?;
        Ok(Some(Arc::new(YoGivenUp(Mutex::new(client)))))
    }

    /// Signed out: the state goes. Every client on it is closed at its next step.
    pub fn clear(&self) -> Result<(), YoError> {
        *self.aside() = None;
        Ok(self.0.clear()?)
    }
}

/// A client on a `StateDb`: its store, and the turn its writing steps take when processes share it.
struct Shared {
    store: Arc<DbStore>,
    lock: Option<Arc<dyn StateLock>>,
    /// Linked into an account with a vault (`YoClient::in_vault`).
    admitted: bool,
}

impl Shared {
    fn new(db: &StateDb, word: Option<String>, lock: Option<Arc<dyn StateLock>>) -> Self {
        let held = lock.clone().map(|lock| Box::new(move || lock.held()) as Box<dyn Fn() -> bool + Send + Sync>);
        // Read on demand in every process (app, extensions, watch): none holds the whole state, each reads again
        // only what another one saved (`Client::catch_up`), and a save over another's state is refused (its word).
        Shared { store: Arc::new(DbStore::new(db.0.clone(), word, held).read_on_demand()), lock, admitted: false }
    }

    /// After a registration: one store for the client and for `catch_up`. Without a lock the client comes back with one
    /// of its own: each of its saves then looked like another process's here, the state was read again before every
    /// step, and what was still to be acknowledged at the hub was forgotten with it: the hub sent it again at once,
    /// without end.
    fn keep(&self, client: &mut Client, db: &StateDb, key: [u8; 32]) -> Result<(), YoError> {
        self.store.took(db.0.word()?);
        client.keep_in(self.store.clone(), key);
        Ok(())
    }
}

impl YoClient {
    /// This account's registration saved here (a lost answer, a kill, iOS took the time back): it goes on as it is, also
    /// where the hub answered and only what follows was cut off. A new device would stand beside the one the hub has, and
    /// a link's admit token is good once. None: there is none, or the hub has that device no more.
    fn resumed(
        http: &Arc<dyn yo_core::Transport>,
        db: &Arc<StateDb>,
        key: &[u8; 32],
        lock: &Option<Arc<dyn StateLock>>,
        turn: &mut Option<Turn<'_>>,
        secret: [u8; 32],
    ) -> Result<Option<Arc<Self>>, YoError> {
        let (word, mut state, records, backing) = match db.0.load_backed(key) {
            Ok((Loaded::Newer { word, state, records }, backing)) => (word, state, records, backing),
            // Not readable now is not none: a new device would replace the one that may be waiting there.
            Err(error @ yo_core::Error::Save(_)) if storage_in_the_way(&error.clone().into()) => {
                return Err(error.into())
            }
            _ => return Ok(None),
        };
        // By its public half: the state keeps the secret as the curve has it, the app the bytes it drew.
        if identity::public_of(&state.account_secret) != identity::public_of(&secret) {
            return Ok(None);
        }
        let answered = asked_again(&mut state.registering);
        let admitted = state.admit_hash.is_some();
        let (mut client, _) = Client::from_backed_snapshot(http.clone(), *state, records, backing)?;
        vault::set_up(&mut client);
        let shared = Shared { admitted, ..Shared::new(db, Some(word), lock.clone()) };
        if let Some(turn) = turn {
            turn.store = Some(shared.store.clone());
        }
        client.persist_to(shared.store.clone(), *key)?;
        match client.finish_registration() {
            Err(yo_core::Error::Refused(400) | yo_core::Error::Replaced) if answered => return Ok(None),
            done => done.map_err(|e| db.answered(key, http, e))?,
        }
        drop(turn.take());
        Ok(Some(Self::on(client, shared)))
    }
}

/// Makes a registration the hub answered one whose answer was lost: the hub is asked for the device, then what follows is
/// done again. Whether it was answered: then there is nothing to send again (the hub refuses the empty one, `400`).
fn asked_again(registering: &mut Option<Registering>) -> bool {
    registering
        .get_or_insert_with(|| Registering {
            request: Vec::new(),
            sent: true,
            attest_challenge: None,
            vault_headers: Vec::new(),
        })
        .request
        .is_empty()
}

/// The turn for a step that writes from the start (opening, registering), before its store is known.
#[track_caller]
fn first_turn(lock: &Option<Arc<dyn StateLock>>) -> Result<Option<Turn<'_>>, YoError> {
    let turn = lock.as_deref().map(|lock| Turn::take(lock, None)).transpose()?;
    if let Some(turn) = &turn {
        turn.lock.doing(place(Location::caller()));
    }
    Ok(turn)
}

/// The hub the app talks to (`use_hub`): over Oblivious HTTP to its pinned key (spec 4.1) unless direct.
static HUB: Mutex<Option<(String, bool)>> = Mutex::new(None);

/// The app's `Yo-App` (`use_app`), named inside every wrapped request: the hub takes the one inside first, and the
/// TLS proxy may change the outer one (spec 4.1).
static APP: Mutex<Option<String>> = Mutex::new(None);

/// Sets the app's `Yo-App` ("yo/ios/BUILD VERSION"), as its transport names it on direct requests.
#[uniffi::export]
pub fn use_app(wire: String) {
    *APP.lock().unwrap_or_else(PoisonError::into_inner) = Some(wire);
}

/// Sets the hub's address. Every later request to a hub with a pinned OHTTP key (`yo_core::ohttp::PINNED`) goes
/// wrapped to `/v1/ohttp`, never falling back to direct requests; `direct` (debug builds only) sends them as before.
/// Before it is called, or for a hub without a pinned key, requests go direct.
#[uniffi::export]
pub fn use_hub(url: String, direct: bool) {
    *HUB.lock().unwrap_or_else(PoisonError::into_inner) = Some((url, direct));
}

/// The nearest node's host (Oy spec 4.1 Relay) of the hub the app talks to, shared by every client of the process:
/// learned from the hub's answers (`Oy-Relay`), kept in the app's file (`use_relay_store`). Transport only: the hub
/// stays `use_hub`'s (its pinned keys, trust roots, the vault's scope); only OHTTP posts and ticket transfers go there.
static RELAY: Mutex<Option<Arc<yo_core::relay::Relay>>> = Mutex::new(None);
static RELAY_STORE: Mutex<Option<String>> = Mutex::new(None);

/// The file the relay is kept in across launches (one line, the host; the app's own, written by the core). Call it
/// before the first client, beside `use_hub`; without it the relay is learned anew at every launch. The same path
/// again changes nothing.
#[uniffi::export]
pub fn use_relay_store(path: String) {
    let path = Some(path).filter(|p| !p.is_empty());
    let changed = {
        let mut store = RELAY_STORE.lock().unwrap_or_else(PoisonError::into_inner);
        std::mem::replace(&mut *store, path.clone()) != path
    };
    if changed {
        *RELAY.lock().unwrap_or_else(PoisonError::into_inner) = None;
    }
}

/// The relay of the shared hub `url`: the process's one, or a new one from the store. One lock at a time.
fn relay_of(url: &str) -> Arc<yo_core::relay::Relay> {
    let store: Option<std::path::PathBuf> =
        RELAY_STORE.lock().unwrap_or_else(PoisonError::into_inner).clone().map(Into::into);
    let mut relay = RELAY.lock().unwrap_or_else(PoisonError::into_inner);
    match relay.as_ref() {
        Some(kept) if kept.serves(url) => kept.clone(),
        _ => {
            let made = Arc::new(yo_core::relay::Relay::new(url, store));
            *relay = Some(made.clone());
            made
        }
    }
}

/// The node the app's wrapped requests go to now, for Settings › Status: its place if its name tells one (an airport's
/// code: `hub-fra-2` is in Frankfurt), else the name.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum YoNode {
    Frankfurt,
    Tokyo,
    Chicago,
    Named { name: String },
}

impl YoNode {
    /// Of a relay host, `<node>.<domain>`.
    fn of(host: &str) -> YoNode {
        let name = host.split('.').next().unwrap_or(host);
        name.split('-')
            .find_map(|part| match part {
                "fra" => Some(YoNode::Frankfurt),
                "nrt" => Some(YoNode::Tokyo),
                "ord" => Some(YoNode::Chicago),
                _ => None,
            })
            .unwrap_or_else(|| YoNode::Named { name: name.to_owned() })
    }
}

/// The node requests go to now; none: the shared host (no node named yet, the named one rests after a failure, or
/// requests go direct). Read from what the process knows: it sends nothing.
#[uniffi::export]
pub fn connected_node() -> Option<YoNode> {
    let hub = HUB.lock().unwrap_or_else(PoisonError::into_inner).clone();
    let Some((url, false)) = hub else { return None };
    if yo_core::ohttp::pinned(&url).is_empty() {
        return None;
    }
    relay_of(&url).current(std::time::Instant::now()).map(|host| YoNode::of(&host))
}

/// The app's transport as the core's: wrapped in Oblivious HTTP for a pinned hub (`use_hub`), else direct. Only the
/// wrapped requests' lines (OHTTP posts, ticket transfers) go to the nearest node's relay host once the hub named one;
/// a direct transport never does.
fn wire(transport: Arc<dyn HttpTransport>) -> Arc<dyn yo_core::Transport> {
    let hub = HUB.lock().unwrap_or_else(PoisonError::into_inner).clone();
    let (keys, url) = match hub {
        Some((url, false)) => (yo_core::ohttp::pinned(&url), url),
        _ => (Vec::new(), String::new()),
    };
    if keys.is_empty() {
        return Arc::new(Http(transport));
    }
    let relay = relay_of(&url);
    let line = |anonymous| -> Arc<dyn yo_core::Transport> {
        Arc::new(yo_core::relay::Relayed::new(Arc::new(Line { app: transport.clone(), anonymous }), relay.clone()))
    };
    let mut ohttp = yo_core::ohttp::Ohttp::new(line(false), line(true), keys);
    if let Some(app) = APP.lock().unwrap_or_else(PoisonError::into_inner).as_deref() {
        ohttp = ohttp.with_app(app);
    }
    Arc::new(Wrapped { app: transport.clone(), ohttp })
}

/// On a wrapped request (`POST /v1/ohttp`) only, for the app and never sent: which connection it takes
/// (`signed`/`anonymous`, spec 1.1) and the request inside (`METHOD /path`), for the app's own timeouts and marks.
pub const HEADER_LINE: &str = "yo-ohttp-line";
pub const HEADER_INNER: &str = "yo-ohttp-inner";
const OHTTP_PATH: &str = "/v1/ohttp";

std::thread_local! {
    /// The request `Wrapped` is sending on this thread, for its line's hint.
    static INNER: std::cell::RefCell<String> = const { std::cell::RefCell::new(String::new()) };
    /// What the last device list answered on this thread said of the account's backup (`HEADER_BACKUP`).
    static BACKUP: std::cell::Cell<Option<bool>> = const { std::cell::Cell::new(None) };
    /// Whether the answer the app is being told of on this thread is the hub's "later" (`opened_later`).
    static LATER: std::cell::Cell<bool> = const { std::cell::Cell::new(false) };
}

/// Asked within `HttpTransport::opened`: whether that answer is the hub's "later" (`503` with `Retry-After`: an election,
/// another node out of reach), after which the core tries again. A `503` without it is a hub that stopped.
#[uniffi::export]
pub fn opened_later() -> bool {
    LATER.get()
}

/// The hub's own answer, for the app as a direct one (426: this build is too old).
fn tell_opened(app: &dyn HttpTransport, method: &str, path: &str, status: u16, headers: &[(String, String)]) {
    LATER.set(status == 503 && headers.iter().any(|(name, _)| name.eq_ignore_ascii_case("retry-after")));
    app.opened(method.to_owned(), path.to_owned(), status);
    LATER.set(false);
}

/// On the answer to `GET /v1/devices`: `1` the account has a backup at the hub (a recovery key's or a passkey's way
/// back), `0` it has none. A hub that does not say sends none.
const HEADER_BACKUP: &str = "yo-backup";

fn note_backup(method: &str, path: &str, headers: &[(String, String)]) {
    if method == "GET" && path == "/v1/devices" {
        let said = headers.iter().find(|(name, _)| name.eq_ignore_ascii_case(HEADER_BACKUP));
        BACKUP.set(said.and_then(|(_, value)| match value.as_str() {
            "1" => Some(true),
            "0" => Some(false),
            _ => None,
        }));
    }
}

struct Wrapped {
    app: Arc<dyn HttpTransport>,
    ohttp: yo_core::ohttp::Ohttp,
}

impl yo_core::Transport for Wrapped {
    fn authenticated(&self) -> bool {
        yo_core::Transport::authenticated(&self.ohttp)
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
        INNER.with(|inner| *inner.borrow_mut() = format!("{method} {path}"));
        let answer = yo_core::Transport::request_headers(&self.ohttp, method, path, headers, body);
        INNER.with(|inner| inner.borrow_mut().clear());
        if let Ok((response, headers)) = &answer {
            note_backup(method, path, headers);
            tell_opened(self.app.as_ref(), method, path, response.status, headers);
        }
        answer
    }
}

/// One line of Oblivious HTTP over the app's transport, its connection named for the app (`HEADER_LINE`).
struct Line {
    app: Arc<dyn HttpTransport>,
    anonymous: bool,
}

impl yo_core::Transport for Line {
    fn request(
        &self,
        method: &str,
        path: &str,
        headers: &[(String, String)],
        body: &[u8],
    ) -> Result<yo_core::Response, String> {
        self.request_headers(method, path, headers, body).map(|(response, _)| response)
    }

    /// With the answer's headers: the hub's `Oy-Relay` on them (`yo_core::relay::Relayed`).
    fn request_headers(
        &self,
        method: &str,
        path: &str,
        headers: &[(String, String)],
        body: &[u8],
    ) -> Result<(yo_core::Response, Vec<(String, String)>), String> {
        let mut headers = headers.to_vec();
        if path == OHTTP_PATH {
            let line = if self.anonymous { "anonymous" } else { "signed" };
            headers.push((HEADER_LINE.to_owned(), line.to_owned()));
            headers.push((HEADER_INNER.to_owned(), INNER.with(|inner| inner.borrow().clone())));
        }
        yo_core::Transport::request_headers(&Http(self.app.clone()), method, path, &headers, body)
    }
}

struct Http(Arc<dyn HttpTransport>);

impl yo_core::Transport for Http {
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
        let headers = headers.iter().map(|(name, value)| Header { name: name.clone(), value: value.clone() }).collect();
        let result = self.0.request(method.to_owned(), path.to_owned(), headers, body.to_vec());
        match result.error {
            Some(error) => Err(error),
            None => {
                let headers: Vec<_> = result.headers.into_iter().map(|h| (h.name, h.value)).collect();
                note_backup(method, path, &headers);
                Ok((yo_core::Response { status: result.status, body: result.body }, headers))
            }
        }
    }
}

/// A photo or video a Yo carries (spec 3.2); the app keeps the key until it is seen. UniFFI has no fixed-size arrays.
#[derive(uniffi::Record, Clone, PartialEq)]
pub struct YoMedia {
    pub id: Vec<u8>,
    pub key: Vec<u8>,
    pub sha256: Vec<u8>,
    /// The ciphertext's size.
    pub size: u32,
    pub width: u16,
    pub height: u16,
}

impl From<yo_core::Media> for YoMedia {
    fn from(m: yo_core::Media) -> Self {
        YoMedia {
            id: m.id.to_vec(),
            key: m.key.to_vec(),
            sha256: m.sha256.to_vec(),
            size: m.size,
            width: m.width,
            height: m.height,
        }
    }
}

impl TryFrom<YoMedia> for yo_core::Media {
    type Error = YoError;

    fn try_from(m: YoMedia) -> Result<Self, YoError> {
        let bad = |_| protocol("media");
        Ok(yo_core::Media {
            id: m.id.try_into().map_err(bad)?,
            key: m.key.try_into().map_err(bad)?,
            sha256: m.sha256.try_into().map_err(bad)?,
            size: m.size,
            width: m.width,
            height: m.height,
        })
    }
}

/// A photo or video sealed under a new key: what its Yo carries, and the ciphertext to upload (spec 4.3).
#[derive(uniffi::Record)]
pub struct SealedMedia {
    pub media: YoMedia,
    pub ciphertext: Vec<u8>,
}

/// A group made: its id, and what the inbox brought while making it.
#[derive(uniffi::Record)]
pub struct CreatedGroup {
    pub id: String,
    pub events: Vec<YoEvent>,
}

/// How a group is left (`YoClient::leaving_group`).
#[derive(uniffi::Enum)]
pub enum GroupLeaving {
    /// Someone else is in it: they are told first (the "left" picture), then `leave_group`.
    Others,
    /// Nobody else is in it: `leave_group` at once, and the group ends.
    Alone,
    /// This account is not in it any more (left on another device, removed): nothing to do.
    Gone,
}

/// The answer of `YoClient::leaving_group`, and what the inbox brought on the way.
#[derive(uniffi::Record)]
pub struct LeavingGroup {
    pub how: GroupLeaving,
    pub events: Vec<YoEvent>,
}

/// Seals a photo or video (at most 10 MiB) under a key of its own, with a new id. No client: call it anywhere.
#[uniffi::export]
pub fn seal_media(plain: Vec<u8>, width: u16, height: u16) -> Result<SealedMedia, YoError> {
    let (media, ciphertext) = yo_core::media::seal(&plain, width, height)?;
    Ok(SealedMedia { media: media.into(), ciphertext })
}

/// What `upload_media_shared` did: `media` is what the Yo names, this chat's own or the one shared.
#[derive(uniffi::Record)]
pub struct SharedUpload {
    pub media: YoMedia,
    pub events: Vec<YoEvent>,
}

/// The same sealed photo or video for an upload of its own, after `YoError::MediaClosed`: under a new id.
#[uniffi::export]
pub fn media_again(media: YoMedia) -> Result<YoMedia, YoError> {
    Ok(yo_core::media::again(&media.try_into()?).into())
}

/// Whether an error means "later", not "never" (spec 3.2, `yo_core::retry_later`).
#[uniffi::export]
pub fn retry_later(error: &YoError) -> bool {
    match error {
        YoError::Network { .. } | YoError::Save { .. } | YoError::Clock => true,
        YoError::Refused { status } => yo_core::retryable(&yo_core::Error::Refused(*status)),
        _ => false,
    }
}

/// Whether only this phone's storage keeps the state from being read or written now: full, the file held or locked, an
/// I/O error. The state itself is as it was, so however long it lasts the app waits and opens it again: it is never
/// deleted, put aside or registered anew for this. False for what the state itself says: it is damaged or of a newer
/// build ("InvalidDatabase", "Constraint", "UnsupportedVersion"), or not this key's (`State`).
#[uniffi::export]
pub fn storage_in_the_way(error: &YoError) -> bool {
    match error {
        YoError::Save { message } => {
            !matches!(message.as_str(), "InvalidDatabase" | "Constraint" | "UnsupportedVersion")
        }
        _ => false,
    }
}

/// Whether a Yo the core did not take, which the app keeps with its number (`YoUndelivered::send_numbered`), goes by
/// itself later: no connection, the hub busy or its limit, the state another process's for a moment or the turn on it
/// over, this phone's clock or full storage. `Closed`: with the client the app opens next. Any other: its bar asks.
#[uniffi::export]
pub fn yo_goes_later(error: &YoError) -> bool {
    match error {
        YoError::Closed => true,
        YoError::Save { message } => {
            matches!(message.as_str(), "Busy" | yo_core::statedb::TURN_ENDED)
                || matches!(product::product_problem_of(error), yo_ui::Problem::StorageFull)
        }
        _ => product::product_wait_of(error).is_none() && product::product_media_wait_of(error).is_some(),
    }
}

#[derive(uniffi::Enum)]
pub enum SendTarget {
    Contact { id: String },
    Group { id: String },
}

impl From<SendTarget> for shared::Target {
    fn from(target: SendTarget) -> Self {
        match target {
            SendTarget::Contact { id } => shared::Target::User(id),
            SendTarget::Group { id } => shared::Target::Group(id),
        }
    }
}

/// A target as an app keeps it: a user id, a name, or "group:" and the group's id.
#[uniffi::export]
pub fn send_target(to: String) -> SendTarget {
    match shared::Target::parse(&to) {
        shared::Target::User(id) => SendTarget::Contact { id },
        shared::Target::Group(id) => SendTarget::Group { id },
    }
}

#[derive(uniffi::Enum, PartialEq)]
pub enum MessageKind {
    Yo,
    /// A Yo with a photo (JPEG or HEIC).
    Photo {
        media: YoMedia,
    },
    /// A Yo with a short video (MP4 or QuickTime).
    Video {
        media: YoMedia,
        duration_ms: u32,
    },
    Unsupported {
        kind: u16,
    },
}

impl From<Content> for MessageKind {
    fn from(content: Content) -> Self {
        match content {
            Content::Yo | Content::Profile { .. } => MessageKind::Yo,
            Content::Photo(media) => MessageKind::Photo { media: media.into() },
            Content::Video { media, duration_ms } => MessageKind::Video { media: media.into(), duration_ms },
            Content::Unknown(kind) => MessageKind::Unsupported { kind },
            // Never an event (spec 3.2).
            Content::Receipt
            | Content::Group(_)
            | Content::ProfileKey(_)
            | Content::Probe(_)
            | Content::Sync(_)
            | Content::Connect { .. }
            | Content::ProbeReply(_) => MessageKind::Unsupported { kind: 0 },
        }
    }
}

impl TryFrom<MessageKind> for Content {
    type Error = YoError;

    fn try_from(kind: MessageKind) -> Result<Self, YoError> {
        Ok(match kind {
            MessageKind::Yo => Content::Yo,
            MessageKind::Photo { media } => Content::Photo(media.try_into()?),
            MessageKind::Video { media, duration_ms } => Content::Video { media: media.try_into()?, duration_ms },
            MessageKind::Unsupported { .. } => return Err(protocol("content kind")),
        })
    }
}

/// `user` is the contact's user id: what `contacts()` describes and `send` takes to answer.
#[derive(uniffi::Enum, PartialEq)]
pub enum YoEvent {
    NewChat {
        user: String,
    },
    Message {
        user: String,
        sent_at_ms: u64,
        kind: MessageKind,
    },
    Profile {
        user: String,
        name: String,
    },
    IdentityChanged {
        user: String,
    },
    /// A Yo from `user` to a group (id): `groups()` describes it.
    GroupMessage {
        group: String,
        user: String,
        sent_at_ms: u64,
        kind: MessageKind,
    },
    /// A group came, changed or was left: read `groups()` again.
    GroupChanged {
        group: String,
    },
    /// The hub lists a device more for this account (`user`: its own id), never for a contact: for the app to show.
    DeviceAdded {
        user: String,
    },
    /// A service answered: read `connections()` again.
    ConnectionChanged {
        user: String,
    },
    /// Another device of this account sent this to `user`: the thread shows it as sent ("Sent Yo!").
    Sent {
        user: String,
        sent_at_ms: u64,
        kind: MessageKind,
    },
    /// What the user sent to `user` (to one member of `group`) waited until its end and goes no more: `YoUndelivered`
    /// keeps it for the bar. No push, sound or banner, and nothing is said of why. A group's is not shown.
    NotSent {
        user: String,
        group: Option<String>,
        sent_at_ms: u64,
        kind: MessageKind,
    },
}

impl From<Event> for YoEvent {
    fn from(event: Event) -> Self {
        match event {
            Event::NewChat { user } => YoEvent::NewChat { user },
            Event::Message { user, sent_at_ms, content } => YoEvent::Message { user, sent_at_ms, kind: content.into() },
            Event::Profile { user, name } => YoEvent::Profile { user, name },
            Event::IdentityChanged { user } => YoEvent::IdentityChanged { user },
            Event::GroupMessage { group, user, sent_at_ms, content } => {
                YoEvent::GroupMessage { group, user, sent_at_ms, kind: content.into() }
            }
            Event::GroupChanged { group } => YoEvent::GroupChanged { group },
            Event::DeviceAdded { user } => YoEvent::DeviceAdded { user },
            // Yo's one app field is its services' connections (`s`).
            Event::AppChanged { user, .. } => YoEvent::ConnectionChanged { user },
            Event::Sent { user, sent_at_ms, content } => YoEvent::Sent { user, sent_at_ms, kind: content.into() },
            Event::NotSent { user, group, sent_at_ms, content } => {
                YoEvent::NotSent { user, group, sent_at_ms, kind: content.into() }
            }
        }
    }
}

// The core's own view types, exported as they are under the names the apps know.

/// A page of the contacts list (`contacts_page`), and where the next one starts (none: no more).
#[derive(uniffi::Record)]
pub struct YoContactPage {
    pub contacts: Vec<ContactInfo>,
    pub next: Option<String>,
}

/// A page of the friends list (`friends_page`), and where the next one starts (none: no more).
#[derive(uniffi::Record)]
pub struct YoFriendPage {
    pub friends: Vec<FriendInfo>,
    pub next: Option<String>,
}

#[uniffi::remote(Record)]
#[uniffi(name = "YoContact")]
pub struct ContactInfo {
    pub user: String,
    pub handles: Vec<String>,
    pub name: Option<String>,
    pub verified: bool,
    pub code: bool,
    pub unconfirmed: bool,
    pub blocked: bool,
    pub gone: bool,
    pub outdated: bool,
    pub accepted: bool,
    pub bot: bool,
}

#[uniffi::remote(Record)]
#[uniffi(name = "YoConnection")]
pub struct ConnectionInfo {
    pub user: String,
    pub name: String,
    pub connected: bool,
    pub waiting: bool,
    pub refused: bool,
    pub ending: bool,
}

#[uniffi::remote(Record)]
#[uniffi(name = "YoGroup")]
pub struct GroupView {
    pub id: String,
    pub name: String,
    pub members: Vec<String>,
    pub revision: u32,
    pub left: bool,
    pub accepted: bool,
}

#[uniffi::remote(Record)]
pub struct SecurityStatus {
    pub account_key: String,
    pub device_key: String,
    pub prekeys_at_hub: u32,
    pub refill_pending: bool,
    pub signed_prekey_days: u64,
    pub devices: u32,
    pub pq_sessions: u32,
    pub contacts: u32,
    pub verified: u32,
}

#[uniffi::remote(Record)]
#[uniffi(name = "YoSession")]
pub struct SessionInfo {
    pub device: String,
    pub usable: bool,
    pub retrying: bool,
}

#[uniffi::remote(Record)]
#[uniffi(name = "YoFriend")]
pub struct FriendInfo {
    pub user: String,
    pub name: Option<String>,
    pub color: Option<u8>,
    pub blocked: bool,
    /// A service ("/" before its name), as any device of the account found.
    pub bot: bool,
}

/// Whether the account key the hub names for a user is the one their scanned code says (`YoClient::code_mark`).
#[uniffi::export]
pub fn code_matches(user: String, account_key: Vec<u8>, mark: String) -> bool {
    let Ok(account_key) = account_key.try_into() else { return false };
    yo_core::Found { user, username: None, bot: false, account_key }.code_matches(&mark)
}

/// Who a name is (`YoClient::whois`).
#[derive(uniffi::Record)]
pub struct YoWhois {
    pub user: String,
    /// The username as its owner writes it ("YoGPT"); none from a hub before spellings.
    pub username: Option<String>,
    /// The account declares itself a bot.
    pub bot: bool,
    /// The account key the hub names, for a scanned code (`code_matches`, `YoClient::match_code`).
    pub account_key: Vec<u8>,
}

/// A device for `device_joined`: its number is given again to another one, which registered at another time.
fn device_id(device: &YoDevice) -> (u8, u64) {
    (device.number, device.created_at_ms)
}

/// `contacts` with the services another device of the account found (`Bots`).
fn services_marked(client: &Client, mut contacts: Vec<ContactInfo>) -> Vec<ContactInfo> {
    let services = client.services();
    contacts.iter_mut().for_each(|contact| contact.bot |= services.contains_key(&contact.user));
    contacts
}

fn key_of(key: Vec<u8>) -> Result<[u8; 32], YoError> {
    key.try_into().map_err(|_| YoError::State)
}

fn keys_of(keys: Vec<Vec<u8>>) -> Result<Vec<[u8; 32]>, YoError> {
    keys.into_iter().map(key_of).collect()
}

/// The backup record (spec 2.4) as the hub has it: K wrapped by the passkey (or empty) and the recovery key, what K
/// seals, the locator (16 bytes or empty), and the doors' auth keys.
#[derive(uniffi::Record, Clone)]
pub struct YoBackup {
    pub by_passkey: Vec<u8>,
    pub by_code: Vec<u8>,
    pub sealed: Vec<u8>,
    pub locator: Vec<u8>,
    pub auth_passkey: Vec<u8>,
    pub auth_code: Vec<u8>,
}

impl From<YoBackup> for yo_core::Backup {
    fn from(b: YoBackup) -> Self {
        yo_core::Backup {
            version: yo_core::BACKUP_VERSION,
            by_passkey: b.by_passkey.into(),
            by_code: b.by_code.into(),
            sealed: b.sealed.into(),
            locator: b.locator.into(),
            auth_passkey: b.auth_passkey.into(),
            auth_code: b.auth_code.into(),
        }
    }
}

impl From<yo_core::Backup> for YoBackup {
    fn from(b: yo_core::Backup) -> Self {
        YoBackup {
            by_passkey: b.by_passkey.into(),
            by_code: b.by_code.into(),
            sealed: b.sealed.into(),
            locator: b.locator.into(),
            auth_passkey: b.auth_passkey.into(),
            auth_code: b.auth_code.into(),
        }
    }
}

/// What opens the backup: the passkey's PRF output, or the recovery key (64 characters, `recovery_key_parse`).
#[derive(uniffi::Enum)]
pub enum YoDoor {
    Passkey { prf: Vec<u8> },
    RecoveryKey { key: String },
}

fn recovery_key(key: &str) -> Result<yo_core::backup::AccountEntropyPool, YoError> {
    yo_core::backup::parse_recovery_key(key).ok_or(YoError::State)
}

/// A backup opened by a door: K, what K sealed (the app's JSON), and the record as the hub has it.
#[derive(uniffi::Record)]
pub struct YoOpenedBackup {
    pub k: Vec<u8>,
    pub sealed: Vec<u8>,
    pub record: YoBackup,
}

/// The passkey's door in a record being made (`YoClient::put_backup`).
#[derive(uniffi::Enum)]
pub enum YoPasskeyDoor {
    /// None: the recovery key alone opens it.
    None,
    /// A passkey, by its PRF output.
    New { prf: Vec<u8> },
    /// As in this record, under the same recovery key (K the same): its wrap and its auth key, or none.
    Keep { record: YoBackup },
}

fn backup_record(sealed: &[u8], recovery_key: &str, passkey: &YoPasskeyDoor) -> Result<yo_core::Backup, YoError> {
    let code = self::recovery_key(recovery_key)?;
    let kept: yo_core::Backup;
    let (k, door) = match passkey {
        YoPasskeyDoor::None => (yo_core::backup::new_k(), PasskeyDoor::None),
        YoPasskeyDoor::New { prf } => (yo_core::backup::new_k(), PasskeyDoor::New(prf)),
        YoPasskeyDoor::Keep { record } => {
            kept = record.clone().into();
            let opened = yo_core::backup::open(kept.clone(), &Door::Code(&code)).ok_or(YoError::State)?;
            (opened.k.clone(), PasskeyDoor::Keep(&kept))
        }
    };
    Ok(yo_core::backup::make(&k, sealed, &code, door)?)
}

/// Fetches and opens the backup record a door opens, by user id when given, else by the recovery key's locator.
#[uniffi::export]
pub fn open_backup(
    transport: Arc<dyn HttpTransport>,
    user_id: Option<Vec<u8>>,
    door: YoDoor,
) -> Result<Option<YoOpenedBackup>, YoError> {
    let code;
    let door = match &door {
        YoDoor::Passkey { prf } => Door::Passkey(prf),
        YoDoor::RecoveryKey { key } => {
            code = recovery_key(key)?;
            Door::Code(&code)
        }
    };
    let opened = patience::tried(transport, &patience::Stop::default(), |http| {
        Ok(Client::open_backup(http.as_ref(), user_id.as_deref(), &door)?)
    })?;
    Ok(opened.map(|o| YoOpenedBackup { k: o.k.to_vec(), sealed: o.plain, record: o.record.into() }))
}

/// Sign-out's "stop waking this phone", for a copy of the signed-out state the app kept aside (`db`) because the hub
/// did not confirm at once (`YoClient::push_off`): the device of that state asks again. `true`: done, the copy can go
/// (the hub confirmed, the device is gone there, or the copy holds no state this key opens: it never will); `false`:
/// not now (the network, the hub away), kept for the next try.
#[uniffi::export]
pub fn push_off_parked(transport: Arc<dyn HttpTransport>, db: Arc<StateDb>, state_key: Vec<u8>) -> bool {
    // A guest: it takes in nothing of the inbox, and one process at a time asks (the app's own lock on the copy).
    match YoClient::open_db(transport, db, state_key, true, None) {
        Ok(client) => client.push_off(),
        Err(error) => !push_off_retried(&error),
    }
}

/// A consistent copy of the state database at `from` in a new file `to`: SQLite's `VACUUM INTO`, one read transaction
/// over the database and its WAL, so a write or checkpoint of another process meanwhile never mixes two states. What
/// a sign-out keeps aside for `push_off_parked`. `Save` when it could not be made.
#[uniffi::export]
pub fn state_snapshot(from: String, to: String) -> Result<(), YoError> {
    let failed = |_| YoError::Save { message: "Snapshot".into() };
    let conn = rusqlite::Connection::open_with_flags(
        &from,
        rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY | rusqlite::OpenFlags::SQLITE_OPEN_NO_MUTEX,
    )
    .map_err(failed)?;
    conn.busy_timeout(std::time::Duration::from_secs(5)).map_err(failed)?;
    conn.execute("VACUUM INTO ?1", [&to]).map_err(failed)?;
    Ok(())
}

/// Whether a push unregistration that failed with `error` is tried again later: the network, the hub away or busy,
/// a save that did not go. Anything else ends it (the device gone or replaced at the hub, a state that does not open).
fn push_off_retried(error: &YoError) -> bool {
    match error {
        YoError::Network { .. } | YoError::Save { .. } | YoError::Clock => true,
        YoError::Refused { status } => *status == 408 || *status == 429 || *status >= 500,
        _ => false,
    }
}

/// The most members the hub's groups may have (`group_size` in `/.well-known/yo-hub`, asked direct: OHTTP carries only
/// `/v1/`), for `YoClient::set_group_size`. A hub that names none: 20.
#[uniffi::export]
pub fn hub_group_size(transport: Arc<dyn HttpTransport>) -> Result<u32, YoError> {
    Ok(Client::hub_group_size(&Http(transport))? as u32)
}

/// Whether the hub takes one message for several accounts of a group (`group_send` in `/.well-known/yo-hub`, asked
/// direct: OHTTP carries only `/v1/`), for `YoClient::set_group_send`. A hub from before (`404`): `false`.
#[uniffi::export]
pub fn hub_group_send(transport: Arc<dyn HttpTransport>) -> Result<bool, YoError> {
    Ok(Client::hub_group_send(&Http(transport))?)
}

/// Whether a username (NFC) is free, also in other spellings and look-alikes. `Refused` 400: no username; 429:
/// asked too often.
#[uniffi::export]
pub fn username_free(transport: Arc<dyn HttpTransport>, username: String) -> Result<bool, YoError> {
    Ok(Client::username_free(&*wire(transport), &username)?)
}

/// A link this device opened (spec 2.5): show `text` (as a QR code, or to paste), keep it for `link_wait`.
#[derive(Debug, uniffi::Record)]
pub struct YoLinkRequest {
    pub id: String,
    pub secret: Vec<u8>,
    pub text: String,
    /// Link v2 (ML-KEM-1024, Oy spec 2.5): the hub kept the key, the text holds its hash.
    #[uniffi(default = false)]
    pub pq: bool,
}

/// A link read from another device's text: nothing sent until the owner confirms (`YoClient::link_approve`).
#[derive(Debug, uniffi::Record)]
pub struct YoLinkOffer {
    pub id: String,
    pub key: Vec<u8>,
    #[uniffi(default = false)]
    pub pq: bool,
}

/// What the old device handed over: register with it (`register_username_db` with `username`, `account_secret`
/// and `legacy_storage_key`) as an added device.
#[derive(Debug, uniffi::Record)]
pub struct YoLinked {
    pub username: String,
    pub account_secret: Vec<u8>,
    pub legacy_storage_key: Option<Vec<u8>>,
    /// Link v2 into an account with a vault (Oy spec 2.6): register with `register_linked_db`, which takes the
    /// device into the vault. None: as before.
    #[uniffi(default = None)]
    pub vault: Option<YoLinkedVault>,
}

/// What a v2 link hands over besides the account: the account's id, its vault key, the admit token, the link key.
#[derive(Debug, Clone, uniffi::Record)]
pub struct YoLinkedVault {
    pub user_id: Vec<u8>,
    pub vault_key: Vec<u8>,
    pub admit: Vec<u8>,
    pub mailbox_seed: Vec<u8>,
}

/// New device: opens a link at the hub with a one-time key (spec 2.5). `Refused` 404: the hub adds no devices.
#[uniffi::export]
pub fn link_start(transport: Arc<dyn HttpTransport>) -> Result<YoLinkRequest, YoError> {
    let r = patience::tried(transport, &patience::Stop::default(), |http| Ok(yo_core::link::start(http.as_ref())?))?;
    Ok(YoLinkRequest { id: r.id, secret: r.secret.to_vec(), text: r.text, pq: r.pq })
}

/// New device: waits up to `wait_s` (≤ 60) for the bundle; `None` none yet, `Refused` 404 the link is over.
#[uniffi::export]
pub fn link_wait(
    transport: Arc<dyn HttpTransport>,
    request: YoLinkRequest,
    wait_s: u64,
) -> Result<Option<YoLinked>, YoError> {
    let request =
        yo_core::link::Request { id: request.id, secret: key_of(request.secret)?, text: request.text, pq: request.pq };
    let linked = patience::tried_later(transport, |http| Ok(yo_core::link::wait(http.as_ref(), &request, wait_s)?))?;
    Ok(linked.map(|l| {
        let vault = match (l.user_id, l.vault_key, l.admit, l.mailbox_seed) {
            (Some(user), Some(vault_key), Some(admit), Some(seed)) => Some(YoLinkedVault {
                user_id: user.to_vec(),
                vault_key: vault_key.to_vec(),
                admit: admit.to_vec(),
                mailbox_seed: seed.to_vec(),
            }),
            _ => None,
        };
        YoLinked {
            username: l.username,
            account_secret: l.account_secret.to_vec(),
            legacy_storage_key: l.legacy_storage_key.map(|k| k.to_vec()),
            vault,
        }
    }))
}

/// Whether a scanned or pasted text is a link code, v1 (`yo-link:`) or v2 (`yo-link2:`, a hub with the vault):
/// the apps read it as one (`link_offer`) before trying a friend's code. As `link_offer` reads it: the prefix as
/// written, around it only whitespace.
#[uniffi::export]
pub fn is_link_code(text: String) -> bool {
    let text = text.trim();
    [yo_core::link::PREFIX, yo_core::link::PREFIX_PQ].iter().any(|prefix| text.starts_with(prefix))
}

/// Old device: reads a link's text (`yo-link:…` or `yo-link2:…`); the app asks the owner before `link_approve`.
#[uniffi::export]
pub fn link_offer(text: String) -> Result<YoLinkOffer, YoError> {
    let o = yo_core::link::offer(&text)?;
    Ok(YoLinkOffer { id: o.id, key: o.key.to_vec(), pq: o.pq })
}

/// A device attestation for `Register` (spec 4.2): the platform's payload (1 App Attest, 2 Play Integrity) over
/// the unsigned challenge from `attest_open_challenge`.
#[derive(uniffi::Record)]
pub struct YoAttest {
    pub platform: u8,
    pub payload: Vec<u8>,
    pub challenge: Vec<u8>,
}

/// A name check: `status` 204 free, 409 taken, 400 no username or too short, 429 asked too often; `name_min` the
/// hub's minimum for this caller (`Yo-Name-Min`), `None` from a hub before it.
#[derive(uniffi::Record)]
pub struct YoNameCheck {
    pub status: u16,
    pub name_min: Option<u32>,
}

/// An unsigned attestation challenge before registering (spec 4.2); `None`: attestation is off at the hub.
#[uniffi::export]
pub fn attest_open_challenge(transport: Arc<dyn HttpTransport>) -> Result<Option<Vec<u8>>, YoError> {
    Ok(Client::attest_open_challenge(&*wire(transport))?)
}

/// A name check with the hub's minimum (spec 2.2). `challenge`: the attested unsigned challenge, `None` without.
#[uniffi::export]
pub fn username_check(
    transport: Arc<dyn HttpTransport>,
    username: String,
    challenge: Option<Vec<u8>>,
) -> Result<YoNameCheck, YoError> {
    let check = Client::username_check(&*wire(transport), &username, challenge.as_deref())?;
    Ok(YoNameCheck { status: check.status, name_min: check.name_min })
}

/// What the sign-up name field shows (`yo_core::name_field`).
#[derive(uniffi::Enum, Clone, Copy, PartialEq, Eq, Debug)]
pub enum YoNamePhase {
    Empty,
    Checking,
    Ok,
    TooShort,
    Taken,
    Invalid,
    Offline,
}

/// What a tap on Sign Up does: go, wait for the answer (button spinner), or shake.
#[derive(uniffi::Enum, Clone, Copy, PartialEq, Eq, Debug)]
pub enum YoSignUp {
    Go,
    Wait,
    Shake,
}

/// The name field for the UI: spinner only while `Checking` (hint empty); `min` the hub's minimum ("Minimum N
/// characters"); `bad` the forbidden characters typed ("No spaces", "No @"); `decided` a pending Sign Up's answer.
#[derive(uniffi::Record)]
pub struct YoNameState {
    pub phase: YoNamePhase,
    pub min: Option<u32>,
    pub bad: Vec<String>,
    pub signup_pending: bool,
    pub decided: Option<YoSignUp>,
}

fn sign_up_of(s: yo_core::name_field::SignUp) -> YoSignUp {
    use yo_core::name_field::SignUp;
    match s {
        SignUp::Go => YoSignUp::Go,
        SignUp::Wait => YoSignUp::Wait,
        SignUp::Shake => YoSignUp::Shake,
    }
}

fn wall_ms() -> u64 {
    std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map_or(0, |d| d.as_millis() as u64)
}

/// The sign-up name field: one per welcome screen, made when it shows so the device check is usually back
/// before the name is typed. Blocking calls (`start_device_check`, `check`) go off the main thread. A screen that starts
/// its tasks anew makes a new field: each check runs once.
#[derive(uniffi::Object)]
pub struct YoNameField {
    transport: Arc<dyn HttpTransport>,
    field: Mutex<yo_core::name_field::NameField>,
    changed: std::sync::Condvar,
    challenge: Mutex<Option<Vec<u8>>>,
}

#[uniffi::export]
impl YoNameField {
    #[uniffi::constructor]
    pub fn new(transport: Arc<dyn HttpTransport>) -> Arc<Self> {
        Arc::new(YoNameField {
            transport,
            field: Mutex::new(yo_core::name_field::NameField::new(wall_ms())),
            changed: std::sync::Condvar::new(),
            challenge: Mutex::new(None),
        })
    }

    /// Fetches the unsigned challenge for the platform to attest over (App Attest, Play Integrity); `None`
    /// (off at the hub, no answer): the device is not verifiable, nothing to attest.
    pub fn start_device_check(&self) -> Option<Vec<u8>> {
        let challenge =
            patience::tried_later(self.transport.clone(), |http| Ok(Client::attest_open_challenge(http.as_ref())?))
                .ok()
                .flatten();
        match &challenge {
            Some(c) => *self.challenge.lock().unwrap_or_else(PoisonError::into_inner) = Some(c.clone()),
            None => self.device_done(0, None),
        }
        challenge
    }

    /// The platform's attestation over the challenge (1 App Attest, 2 Play Integrity); `None` for any failure. One that
    /// comes after `DEVICE_TIMEOUT_MS` still counts (`check_again`).
    pub fn device_done(&self, platform: u8, payload: Option<Vec<u8>>) {
        let challenge = self.challenge.lock().unwrap_or_else(PoisonError::into_inner).clone();
        let attested = match (payload, challenge) {
            (Some(payload), Some(challenge)) => Some(yo_core::Attested { platform, payload, challenge }),
            _ => None,
        };
        self.lock().device_done(attested, wall_ms());
        self.changed.notify_all();
    }

    /// The text changed: the check number to run with `check` (after the app's typing pause), or `None` when
    /// the state is already known (empty, forbidden characters). `own_key`: this device keeps a new-account key for
    /// the text (its own interrupted sign-up), so taken counts as free.
    pub fn typed(&self, text: String, own_key: bool) -> Option<u64> {
        let mut field = self.lock();
        field.typed_own(&text, own_key);
        let seq = (field.view().phase == yo_core::name_field::Phase::Checking).then(|| field.seq());
        self.changed.notify_all();
        seq
    }

    /// Runs check `seq` at the hub, waiting for the device check (at most `DEVICE_TIMEOUT_MS`); a newer text
    /// drops it. Too short without an attestation that came while the hub was asked: asked once more with it, and a
    /// waiting Sign Up goes by that answer. Returns the state after.
    pub fn check(&self, mut seq: u64) -> YoNameState {
        let mut field = self.lock();
        loop {
            let query = loop {
                if field.seq() != seq {
                    return Self::state_of(&field, None);
                }
                if let Some(q) = field.tick(wall_ms()).or_else(|| field.due_query()) {
                    break q;
                }
                if field.view().phase != yo_core::name_field::Phase::Checking {
                    return Self::state_of(&field, None);
                }
                field = self
                    .changed
                    .wait_timeout(field, std::time::Duration::from_millis(100))
                    .unwrap_or_else(|e| e.into_inner())
                    .0;
            };
            drop(field);
            let asked = patience::Asked::on(self.transport.clone());
            let mut pauses = patience::Pauses::new();
            let answer = loop {
                let answer = Client::username_check(asked.as_ref(), &query.text, query.challenge.as_deref())
                    .map(|c| (c.status, c.name_min))
                    .map_err(drop);
                field = self.lock();
                // The hub says "later", or the connection broke off with Sign Up tapped: asked again, the spinner stays.
                let away = if field.view().signup_pending { asked.away() } else { asked.later() };
                let Some(pause) = away.and_then(|named| pauses.next(named)) else { break answer };
                let same = |field: &mut yo_core::name_field::NameField| field.seq() == query.seq;
                field = self.changed.wait_timeout_while(field, pause, same).unwrap_or_else(|e| e.into_inner()).0;
                if field.seq() != query.seq {
                    break answer;
                }
                drop(field);
            };
            if field.seq() != query.seq {
                return Self::state_of(&field, None); // a newer text's: its own check, and the app's to ask again
            }
            let decided = field.answered(query.seq, answer);
            match field.check_again() {
                Some(again) => seq = again.seq,
                None => return Self::state_of(&field, decided.map(sign_up_of)),
            }
            if decided.is_some() {
                field.sign_up(); // it waits on
            }
        }
    }

    /// The name shown is too short, and the device check has said since that the device is genuine, after its time: the
    /// check to run for it once more (`check`); the state is then `Checking`. The app asks when the device check is
    /// done and after every check it has shown. `None`: nothing to check.
    pub fn check_again(&self) -> Option<u64> {
        self.lock().check_again().map(|query| query.seq)
    }

    /// Sign Up tapped: `Wait` while checking, then `check`'s `decided` says.
    pub fn sign_up(&self) -> YoSignUp {
        sign_up_of(self.lock().sign_up())
    }

    /// `text` is checked anew, whatever is known of it: the check number to run, as from `typed`. For Sign Up on a name
    /// that could not be checked; and for Cancel while a Sign Up waits for the check: it waits no more, and the check
    /// under way decides nothing.
    pub fn check_anew(&self, text: String, own_key: bool) -> Option<u64> {
        let mut field = self.lock();
        field.typed_own("", false);
        field.typed_own(&text, own_key);
        let seq = (field.view().phase == yo_core::name_field::Phase::Checking).then(|| field.seq());
        self.changed.notify_all();
        seq
    }

    pub fn state(&self) -> YoNameState {
        Self::state_of(&self.lock(), None)
    }

    /// The attestation for `register_username_db`, if the device attested.
    pub fn attestation(&self) -> Option<YoAttest> {
        self.lock().attestation().map(|a| YoAttest { platform: a.platform, payload: a.payload, challenge: a.challenge })
    }

    /// How long the device check took (ms), once done.
    pub fn device_ms(&self) -> Option<u64> {
        self.lock().device_ms
    }
}

impl YoNameField {
    fn lock(&self) -> MutexGuard<'_, yo_core::name_field::NameField> {
        self.field.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn state_of(field: &yo_core::name_field::NameField, decided: Option<YoSignUp>) -> YoNameState {
        use yo_core::name_field::Phase;
        let view = field.view();
        let phase = match view.phase {
            Phase::Empty => YoNamePhase::Empty,
            Phase::Checking => YoNamePhase::Checking,
            Phase::Ok => YoNamePhase::Ok,
            Phase::TooShort => YoNamePhase::TooShort,
            Phase::Taken => YoNamePhase::Taken,
            Phase::Invalid => YoNamePhase::Invalid,
            Phase::Offline => YoNamePhase::Offline,
        };
        YoNameState { phase, min: view.min, bad: view.bad, signup_pending: view.signup_pending, decided }
    }
}

/// `wire` for help and the services' catalog: inside OHTTP or not at all. Before the hub is named (`use_hub`) it would
/// go direct; then it is no answer instead, and the app keeps what it was sending, or has.
fn inside_wire(transport: Arc<dyn HttpTransport>) -> Result<Arc<dyn yo_core::Transport>, YoError> {
    if HUB.lock().unwrap_or_else(PoisonError::into_inner).is_none() {
        return Err(YoError::Network { message: "no hub named".into() });
    }
    Ok(wire(transport))
}

/// A message to the Yo team by the install id. `Refused` 429: the day's are used up, or the thread is full.
#[uniffi::export]
pub fn help_send(
    transport: Arc<dyn HttpTransport>,
    install: String,
    text: String,
    app_version: String,
) -> Result<(), YoError> {
    Ok(yo_core::help::send_message(&*inside_wire(transport)?, &install, &text, &app_version)?)
}

/// The install's thread with the Yo team (empty before its first message).
#[uniffi::export]
pub fn help_thread(transport: Arc<dyn HttpTransport>, install: String) -> Result<SupportThread, YoError> {
    let thread = yo_core::help::thread(&*inside_wire(transport)?, &install)?;
    let messages = thread.messages.into_iter().map(|m| SupportMessage {
        id: m.id,
        from_team: m.from_team == 1,
        text: String::from_utf8_lossy(m.text.as_slice()).into_owned(),
        created_at: m.created_at,
        read_at: m.read_at,
    });
    Ok(SupportThread { unread: thread.unread, messages: messages.collect() })
}

/// The team's answers read, through the id shown last.
#[uniffi::export]
pub fn help_read(transport: Arc<dyn HttpTransport>, install: String, through: u64) -> Result<(), YoError> {
    Ok(yo_core::help::read(&*inside_wire(transport)?, &install, through)?)
}

/// A crash (`crash` true) or error report, the JSON the app made, by the install id: the hub's status (204 taken,
/// 4xx never taken, 426, 429 and 5xx later again). Err: no answer, also while OHTTP does not work (a report about just
/// that waits with the others): kept and sent later, never direct.
#[uniffi::export]
pub fn help_diagnostic(
    transport: Arc<dyn HttpTransport>,
    install: String,
    crash: bool,
    report: String,
) -> Result<u16, YoError> {
    let kind = if crash { yo_core::help::Diagnostic::Crash } else { yo_core::help::Diagnostic::Error };
    Ok(yo_core::help::send_diagnostic(&*inside_wire(transport)?, &install, kind, report.as_bytes())?)
}

/// The services' catalog (Oy spec 4.5) of the app's hub, JSON as it came: words from outside, for the app to check. The
/// same for everybody; the request names no account. `Refused` 404: a hub from before it, and the app keeps the one it
/// has.
#[uniffi::export]
pub fn services_catalog(transport: Arc<dyn HttpTransport>) -> Result<Vec<u8>, YoError> {
    Ok(yo_core::services::catalog(&*inside_wire(transport)?)?)
}

/// A service's logo (PNG), by the path the catalog names it with (`/services/NAME.png?v=…`), nothing else.
#[uniffi::export]
pub fn service_logo(transport: Arc<dyn HttpTransport>, path: String) -> Result<Vec<u8>, YoError> {
    Ok(yo_core::services::logo(&*inside_wire(transport)?, &path)?)
}

/// What may be typed as a username (spec 2.2), so the app's field can never disagree with the hub.
#[uniffi::export]
pub fn username_canonical(typed: String) -> String {
    yo_core::handle::canonical(&typed)
}

/// Whether a name is a username as the hub takes it (spec 2.2).
#[uniffi::export]
pub fn username_valid(name: String) -> bool {
    yo_core::handle::check_username_form(&name).is_ok()
}

/// What two usernames are compared by (spec 2.2): one skeleton, one name.
#[uniffi::export]
pub fn username_skeleton(name: String) -> String {
    yo_core::handle::skeleton(&name)
}

#[derive(uniffi::Object)]
pub struct YoClient {
    client: Mutex<Client>,
    /// What the main thread asks: `client` is held as long as a step's request takes.
    device: Mutex<Device>,
    /// For fetching media without the client's lock, so a fetch never waits behind a network call.
    transport: Arc<dyn yo_core::Transport>,
    /// Who took `client` last: what a step waits for.
    taken_by: Mutex<&'static Location<'static>>,
    /// Each step takes in what another process wrote first.
    shared: Shared,
    /// The state went away under this client (`client`).
    closed: AtomicBool,
    probe: Mutex<()>,
    /// The long polls' (`sync`).
    brake: yo_core::brake::Brake,
    /// The account's devices the person knows of, once one was asked for (`device_joined`): number, registered.
    devices: Mutex<Option<HashSet<(u8, u64)>>>,
    /// When the hub last answered this device, and the question whether it still is the account's (`still_here`).
    met: Met,
    /// Whose turn it is to upload what goes to several chats (`upload_media_shared`).
    sharing: shared::Turns,
    /// What this device's acknowledgements of photos and videos are tagged with (`ack_media`).
    ack_key: yo_core::media::AckKey,
    /// What the app got of what the state holds for it.
    given: given::Given,
}

/// When the hub last answered this device (`YoClient::still_here`), and the one question at a time.
#[derive(Default)]
struct Met {
    hub: Mutex<Option<std::time::SystemTime>>,
    /// How many questions ended, and whether the last one said that another device has the account.
    asked: Mutex<(u64, bool)>,
    asking: Mutex<()>,
    /// The hub said that another device has the account, and the state could not take it in yet (another process had the
    /// turn): the core does not refuse by itself. Nothing goes until it is taken in or the hub gives out the inbox.
    untold: AtomicBool,
    /// How many steps may have taken what waits before it was asked about (`InHand`).
    in_hand: AtomicUsize,
    /// One is still out that nobody waits for any more.
    out: Arc<AtomicBool>,
    /// Longer than `PATIENCE`, for a test on a busy machine.
    patience: Mutex<Option<std::time::Duration>>,
}

impl Met {
    /// So long without an answer, and another device may well have the account by now. Shorter: a gap in the coverage,
    /// where what waits goes at once.
    const LONG: std::time::Duration = std::time::Duration::from_secs(60);
    /// What waits is held no longer than this by a slow way or a hub that says nothing.
    const PATIENCE: std::time::Duration = std::time::Duration::from_secs(1);

    fn now(&self) {
        *locked(&self.hub) = Some(std::time::SystemTime::now());
    }

    /// The inbox was given out to this device: it is the account's.
    fn hears(&self) {
        self.untold.store(false, Ordering::Release);
        self.now();
    }

    fn untold(&self) -> bool {
        self.untold.load(Ordering::Acquire)
    }

    /// Also when the clock went back: nobody knows.
    fn long_ago(&self) -> bool {
        locked(&self.hub).and_then(|at| at.elapsed().ok()).is_none_or(|since| since >= Self::LONG)
    }
}

/// From before a step that takes what waits until it is asked about or put back: on its way by the state, it still
/// counts as waiting (`YoClient::waited`).
struct InHand<'a>(Option<&'a Met>);

impl<'a> InHand<'a> {
    fn new(met: &'a Met) -> Self {
        met.in_hand.fetch_add(1, Ordering::SeqCst);
        InHand(Some(met))
    }
}

impl Drop for InHand<'_> {
    fn drop(&mut self) {
        if let Some(met) = self.0 {
            met.in_hand.fetch_sub(1, Ordering::SeqCst);
        }
    }
}

fn locked<T>(of: &Mutex<T>) -> MutexGuard<'_, T> {
    of.lock().unwrap_or_else(PoisonError::into_inner)
}

/// Whose device the client is, as its last step left it.
struct Device {
    user: String,
    name: Option<String>,
    key: [u8; 32],
    inactive: bool,
}

impl Device {
    fn of(client: &Client) -> Self {
        Device {
            user: client.user_id().to_owned(),
            name: client.username().map(str::to_owned),
            key: client.device_key(),
            inactive: client.removed_as_inactive(),
        }
    }

    fn is_of(&self, client: &Client) -> bool {
        self.user == client.user_id()
            && self.name.as_deref() == client.username()
            && self.key == client.device_key()
            && self.inactive == client.removed_as_inactive()
    }
}

/// The client's mutex taken; let go, `YoClient::device` is what the step left.
struct Held<'a> {
    client: MutexGuard<'a, Client>,
    device: &'a Mutex<Device>,
}

impl std::ops::Deref for Held<'_> {
    type Target = Client;

    fn deref(&self) -> &Client {
        &self.client
    }
}

impl std::ops::DerefMut for Held<'_> {
    fn deref_mut(&mut self) -> &mut Client {
        &mut self.client
    }
}

impl Drop for Held<'_> {
    fn drop(&mut self) {
        let mut device = self.device.lock().unwrap_or_else(PoisonError::into_inner);
        if !device.is_of(&self.client) {
            *device = Device::of(&self.client);
        }
    }
}

impl YoClient {
    fn on(mut client: Client, shared: Shared) -> Arc<Self> {
        vault::set_up(&mut client);
        Arc::new(YoClient {
            device: Mutex::new(Device::of(&client)),
            transport: client.transport(),
            ack_key: client.ack_key(),
            sharing: Default::default(),
            client: Mutex::new(client),
            taken_by: Mutex::new(Location::caller()),
            shared,
            closed: AtomicBool::new(false),
            probe: Mutex::new(()),
            brake: Default::default(),
            devices: Mutex::new(None),
            met: Met::default(),
            given: Default::default(),
        })
    }

    fn known_devices(&self) -> MutexGuard<'_, Option<HashSet<(u8, u64)>>> {
        self.devices.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// The client unless closed; with `catch_up`, on the database's current state. A client whose state is gone or
    /// another account's is closed: it stops saving and every step fails with `Closed`.
    #[track_caller]
    fn client(&self, catch_up: bool) -> Result<Held<'_>, YoError> {
        self.client_telling(catch_up, |_| ())
    }

    /// The client's mutex, noting who has it; behind another step, `doing` is told which.
    #[track_caller]
    fn taken(&self, doing: impl Fn(&str)) -> Held<'_> {
        let by = || self.taken_by.lock().unwrap_or_else(PoisonError::into_inner);
        let client = match self.client.try_lock() {
            Ok(client) => client,
            Err(TryLockError::Poisoned(client)) => client.into_inner(),
            Err(TryLockError::WouldBlock) => {
                let other = place(*by());
                doing(&format!(" waits for {other}"));
                self.client.lock().unwrap_or_else(PoisonError::into_inner)
            }
        };
        *by() = Location::caller();
        Held { client, device: &self.device }
    }

    /// Never waits for a step: for the main thread, also of a closed client.
    fn device(&self) -> MutexGuard<'_, Device> {
        self.device.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// `client`, saying what it is at.
    #[track_caller]
    fn client_telling(&self, catch_up: bool, doing: impl Fn(&str)) -> Result<Held<'_>, YoError> {
        let mut client = self.taken(&doing);
        doing(" reads the state");
        if self.closed.load(Ordering::Relaxed) {
            return Err(YoError::Closed);
        }
        if !catch_up {
            return Ok(client);
        }
        let store = &self.shared.store;
        let current = client.catch_up(store)?;
        if !current {
            client.stop_persisting();
            store.took(None);
            self.closed.store(true, Ordering::Relaxed);
            return Err(YoError::Closed);
        }
        Ok(client)
    }

    /// One step that may write. The turn comes before the client's mutex, so local readers run while the writer waits.
    #[track_caller]
    fn with<T>(&self, f: impl FnOnce(&mut Client) -> T) -> Result<T, YoError> {
        self.with_turn(Turn::take, false, f)
    }

    /// `with` for a step that says what became of what it sent: that goes in the turn, on its thread, one by one.
    #[track_caller]
    fn with_sent<T>(&self, f: impl FnOnce(&mut Client) -> T) -> Result<T, YoError> {
        self.with_turn(Turn::take, true, f)
    }

    /// `with` for a step between requests (`Turn::take_again`).
    #[track_caller]
    fn with_again<T>(&self, f: impl FnOnce(&mut Client) -> T) -> Result<T, YoError> {
        self.with_turn(Turn::take_again, false, f)
    }

    #[track_caller]
    fn with_turn<'a, T>(
        &'a self,
        take: impl FnOnce(&'a dyn StateLock, Option<Arc<DbStore>>) -> Result<Turn<'a>, YoError>,
        sends: bool,
        f: impl FnOnce(&mut Client) -> T,
    ) -> Result<T, YoError> {
        let (done, left) = self.in_turn(take, sends, f)?;
        // Replaced: they stay (`unsent_yos`), and the next look at the inbox says so.
        if left && self.still_here().is_ok() {
            shared::deliver_left(self);
        }
        Ok(done)
    }

    /// `with_turn` that only says whether something is to go now.
    #[track_caller]
    fn in_turn<'a, T>(
        &'a self,
        take: impl FnOnce(&'a dyn StateLock, Option<Arc<DbStore>>) -> Result<Turn<'a>, YoError>,
        sends: bool,
        f: impl FnOnce(&mut Client) -> T,
    ) -> Result<(T, bool), YoError> {
        let at = Location::caller();
        if self.closed.load(Ordering::Relaxed) {
            return Err(YoError::Closed);
        }
        let shared = &self.shared;
        let turn = shared.lock.as_deref().map(|lock| take(lock, Some(shared.store.clone()))).transpose()?;
        let doing = |what: &str| {
            if let Some(lock) = shared.lock.as_deref() {
                lock.doing(place(at) + what);
            }
        };
        let mut client = self.client_telling(true, doing)?;
        doing("");
        if shared.lock.is_none() {
            return Ok((f(&mut client), false));
        }
        // Envelopes go on several threads, and the turn is this one's: they go once it is given back.
        // Both said anew: a step that panicked left its own.
        client.deliver_here(sends);
        client.outbox_left();
        if !sends {
            client.leave_outbox();
        }
        let done = f(&mut client);
        client.deliver_here(false);
        let left = client.outbox_left();
        drop(client);
        drop(turn);
        Ok((done, left))
    }

    /// `send`, its Yo saved with `number` (`YoUndelivered::send_numbered`).
    fn send_as(&self, target: SendTarget, kind: MessageKind, number: Option<&str>) -> Result<Vec<YoEvent>, YoError> {
        self.brake.pass();
        self.ask_first()?;
        let content = Content::try_from(kind)?;
        let target = target.into();
        let sending = Sending { number, ..Sending::new(self, &target, false) };
        sending.answer(shared::send(&sending, &target, content))
    }

    /// `send_once` from where it was taken or not. None: another has it.
    fn send_begun(
        &self,
        begun: Once,
        target: &shared::Target,
        content: &Content,
        once: &Arc<dyn OneSend>,
    ) -> Result<Option<Vec<YoEvent>>, YoError> {
        let sent = match begun {
            Once::NotOurs => return Ok(None),
            Once::Queued(deliveries) => {
                let sending = Sending::new(self, target, true);
                let sent = shared::deliver(&sending, deliveries);
                sending.answer(sent)
            }
            // Not to be sent in steps: the core's own way in one, taken all through it. Then queued where the outbox has
            // or had it, put back only where nothing of it was saved:
            // - `Ok`: saved, whatever came after. `Outdated`: comes only after the save, it waits for their update.
            // - What may go later (`retry_later`): once it is saved the core keeps this to itself (`Ok`, sent again from the
            //   outbox), so it came before. `GroupEmpty`, `MediaClosed`: found before anything is made.
            // - `Unconfirmed` comes before the save or after it: the outbox says which.
            // - Any other comes before the save and after it alike (`NotOnYo`: no such account, or the hub refusing the
            //   delivery): left taken, told, never sent again.
            Once::NoSession => {
                let sent = self.with_sent(|c| {
                    once.take().then(|| {
                        let before = waits_for(c, target);
                        let sent = match target {
                            shared::Target::User(user) => c.send(user, content.clone()),
                            shared::Target::Group(id) => c.send_group(id, content.clone()),
                        };
                        match &sent {
                            Ok(_) | Err(yo_core::Error::Outdated) => once.queued(),
                            Err(yo_core::Error::Unconfirmed) if waits_for(c, target) > before => {
                                once.queued();
                                return Err(YoError::Held);
                            }
                            Err(
                                yo_core::Error::GroupEmpty | yo_core::Error::Unconfirmed | yo_core::Error::MediaClosed,
                            ) => once.put_back(),
                            Err(e) if yo_core::retry_later(e) => once.put_back(),
                            Err(_) => {}
                        }
                        Ok(sent?)
                    })
                })?;
                match sent {
                    Some(sent) => Ok(self.hand_after(sent?)),
                    None => return Ok(None),
                }
            }
        }?;
        Ok(Some(sent))
    }

    /// For tests (`Met::patience`).
    #[doc(hidden)]
    pub fn wait_for_hub(&self, at_most: std::time::Duration) {
        *locked(&self.met.patience) = Some(at_most);
    }

    /// Whether a Yo waited for the hub for long (no network, or it was down), or since before this process.
    fn waited(&self) -> bool {
        use yo_core::OutboxReason::{Next, Offline, Sending};
        // Read with the client held, as it is taken and put back: what is seen on its way has its `InHand`.
        let waits = |c: &Client| {
            let in_hand = self.met.in_hand.load(Ordering::SeqCst) > 0;
            (in_hand || c.waiting_unheld() > 0)
                && c.outbox_view().iter().any(|e| matches!(e.reason, Offline | Next) || in_hand && e.reason == Sending)
        };
        self.met.long_ago() && self.look(waits).unwrap_or(false)
    }

    /// `InHand` for a step that takes all that waits. Not counted where that is only what the app sends by itself
    /// (receipts, keys, names): a Yo tapped meanwhile is not held up for it. What another step has on its way may be a Yo
    /// and wait again by then.
    fn in_hand(&self) -> InHand<'_> {
        let sending = |c: &Client| c.outbox_view().iter().any(|e| e.reason == yo_core::OutboxReason::Sending);
        if self.met.long_ago() && !self.look(|c| c.waiting_unheld() > 0 || sending(c)).unwrap_or(true) {
            return InHand(None);
        }
        InHand::new(&self.met)
    }

    /// Before what waited for long goes: another device may have the account by now, and the hub, not told who sends,
    /// takes a Yo of this one all the same; the friend's app drops it. So the inbox is asked first, once for all that
    /// waits, and only its clear "replaced" holds them back (`unsent_yos`). No answer, or any other: they go.
    fn still_here(&self) -> Result<(), YoError> {
        if !self.met.untold() && !self.waited() {
            return Ok(());
        }
        let before = locked(&self.met.asked).0;
        let _one = locked(&self.met.asking);
        let (asked, replaced) = *locked(&self.met.asked);
        // Another step asked meanwhile, for these too.
        if asked != before {
            return if replaced { Err(YoError::Replaced) } else { Ok(()) };
        }
        let answer = self.ask_inbox().and_then(|()| self.not_untold());
        *locked(&self.met.asked) = (asked + 1, matches!(answer, Err(YoError::Replaced)));
        answer
    }

    /// Before a call that sends or uploads something new: what waited for long would go with it. Replaced: the core has
    /// it noted and refuses the call itself, or it is refused here.
    fn ask_first(&self) -> Result<(), YoError> {
        _ = self.still_here();
        self.not_untold()
    }

    fn not_untold(&self) -> Result<(), YoError> {
        if self.met.untold() {
            return Err(YoError::Replaced);
        }
        Ok(())
    }

    /// What a step took to send (`taken`: since before it), once `still_here` had its say. On their way they do not
    /// count as waiting: taken anew.
    fn still_to_go(
        &self,
        deliveries: yo_core::Deliveries,
        taken: InHand,
    ) -> Result<Option<yo_core::Deliveries>, YoError> {
        if !self.met.untold() && !self.met.long_ago() {
            return Ok(Some(deliveries));
        }
        shared::Locked::forget(self, &deliveries);
        drop(taken);
        self.still_here()?;
        let deliveries = shared::deliver_begin(self).ok().filter(|d| !d.is_empty());
        if deliveries.is_none() {
            // Signed out meanwhile: nothing more is asked for that account.
            self.current(|_| ())?;
        }
        Ok(deliveries)
    }

    /// None of the answer is taken in but "replaced": the rest comes again with the next look.
    fn ask_inbox(&self) -> Result<(), YoError> {
        let out = self.met.out.clone();
        if out.swap(true, Ordering::AcqRel) {
            return Ok(());
        }
        let taken = self.in_hand();
        let look = match shared::sync_begin(&Asking(self), 0) {
            Ok((look, deliveries)) => {
                if let Some(deliveries) = deliveries {
                    shared::Locked::forget(self, &deliveries);
                }
                Arc::new(look)
            }
            // Whoever sends says it.
            _ => {
                out.store(false, Ordering::Release);
                return Ok(());
            }
        };
        drop(taken);
        let (said, says) = std::sync::mpsc::channel();
        let (asks, done) = (look.clone(), out.clone());
        let ask = move || {
            let answer = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| asks.send()));
            done.store(false, Ordering::Release);
            _ = answer.map(|answer| said.send(answer));
        };
        if std::thread::Builder::new().spawn(ask).is_err() {
            out.store(false, Ordering::Release);
            return Ok(());
        }
        match says.recv_timeout(locked(&self.met.patience).unwrap_or(Met::PATIENCE)) {
            Ok(Ok(answer)) if answer.status == 410 => {
                let noted = shared::sync_end(&Asking(self), &look, Ok(answer), false, false);
                // Signed out meanwhile: this client sends nothing more.
                if let Err(YoError::Closed) = noted {
                    return Err(YoError::Closed);
                }
                self.met.untold.store(!matches!(noted, Err(YoError::Replaced)), Ordering::Release);
                Err(YoError::Replaced)
            }
            Ok(Ok(answer)) if (200..300).contains(&answer.status) => {
                self.met.hears();
                Ok(())
            }
            // The hub is there, whatever it says: not asked again with every try. But a hub that starts anew (`503`) takes
            // no "replaced" back.
            Ok(Ok(_)) => {
                if !self.met.untold() {
                    self.met.now();
                }
                Ok(())
            }
            Ok(Err(_)) | Err(_) => Ok(()),
        }
    }

    /// The outbox sent without the turn; what does not go now waits for the next round.
    fn deliver_waiting(&self) -> Vec<Event> {
        // Replaced: the inbox says so right after.
        if let Err(YoError::Replaced) = self.still_here() {
            return Vec::new();
        }
        match shared::deliver_begin(self) {
            Ok(deliveries) if !deliveries.is_empty() => shared::deliver(self, deliveries).unwrap_or_default(),
            _ => Vec::new(),
        }
    }

    /// One look at the inbox, with the work due before it. What it needs from the hub is asked without the turn
    /// (`shared::sync_begin`, `shared::sync_end`): no turn is held for more than one request.
    /// `parts`: a full answer is handed out before the next is asked for (`sync_part`).
    fn receive_round(&self, wait_s: u64, unsaved: bool, parts: bool) -> Result<Vec<Event>, YoError> {
        let taken = self.in_hand();
        let (wait, deliveries) = shared::sync_begin(self, wait_s)?;
        // None: nothing waits, or a guest, which sends nothing.
        let deliveries = match deliveries {
            Some(deliveries) => self.still_to_go(deliveries, taken)?,
            None => {
                drop(taken);
                None
            }
        };
        // The outbox goes as `deliver` does, without the turn: under it, a slow network kept the notification service
        // and every other step waiting as long as the envelopes took (past their 10 s, the push showed unread), and a
        // long turn is one iOS may suspend the app in (0xdead10cc). What does not go now waits for the next sync.
        // A fetch that does not wait (a push's pass) sends it beside the inbox's request, not before: the receipt for the
        // last Yo no longer holds up the new one (a round trip, ~150 ms on a phone). A long poll sends it first, so what
        // it delivered is not held for the poll's seconds.
        // An answer begun before the hub said "replaced" (a long poll) takes nothing back.
        let untold = self.met.untold();
        let (mut delivered, response) = if wait_s == 0 {
            std::thread::scope(|scope| {
                let delivering = deliveries.map(|deliveries| scope.spawn(|| shared::deliver(self, deliveries)));
                let response = wait.send();
                let delivered = delivering.and_then(|delivering| delivering.join().ok()?.ok()).unwrap_or_default();
                (delivered, response)
            })
        } else {
            let delivered = match deliveries {
                Some(deliveries) => shared::deliver(self, deliveries).unwrap_or_default(),
                None => Vec::new(),
            };
            (delivered, wait.send())
        };
        // Before the steps that take it in, each of which may send what waits.
        if matches!(&response, Ok(answer) if (200..300).contains(&answer.status)) {
            if untold {
                self.met.hears();
            }
            self.met.now();
        }
        match shared::sync_end(self, &wait, response, unsaved, parts) {
            Ok(received) => {
                self.met.now();
                delivered.extend(received);
                Ok(delivered)
            }
            // What a delivery brought is in the state: the next call has it.
            Err(error) => Err(error),
        }
    }

    fn sync_with(&self, wait_s: u64, unsaved: bool, parts: bool) -> Result<Vec<Event>, YoError> {
        if wait_s == 0 {
            return self.sync_round(wait_s, unsaved, parts);
        }
        self.brake.wait();
        let began = Instant::now();
        let received = self.sync_round(wait_s, unsaved, parts);
        // A failure waits as its caller says.
        if let Ok(events) = &received {
            self.brake.answered(began, !events.is_empty());
        }
        received
    }

    fn sync_round(&self, wait_s: u64, unsaved: bool, parts: bool) -> Result<Vec<Event>, YoError> {
        self.note_again();
        // Before the inbox is asked, or it would hand out the same again.
        self.acknowledge_inbox()?;
        // Something is there already: it does not wait for more.
        self.receive_round(if self.owes() { 0 } else { wait_s }, unsaved, parts)
    }

    /// Tells the hub what was received and saved, without the turn: on a slow network that request alone kept the other
    /// process and every step here waiting. Only ids of a save that stands are named (`ack_begin`), so nothing is
    /// written; what the hub's answer does not come for stays named and goes again, and what the hub sends again
    /// meanwhile is known by its bytes. A client whose account was signed out or switched meanwhile (another process
    /// did) is closed before it tells anything. Whether all was told.
    fn acknowledge_inbox(&self) -> Result<bool, YoError> {
        let mut signed_again = false;
        while let Some(ack) = self.current(|c| c.ack_begin())? {
            let answer = ack.send();
            // As the core's other signed requests: a `401` is signed anew once (by the hub's time, if it told it).
            let refused = matches!(&answer, Ok(response) if response.status == 401);
            let taken = self.current(|c| c.ack_end(&ack, answer))??;
            if !taken && !(refused && !std::mem::replace(&mut signed_again, true)) {
                return Ok(false);
            }
        }
        Ok(true)
    }

    /// A step in memory only, on the last committed state, without the turn: nothing of it is saved.
    fn current<T>(&self, f: impl FnOnce(&mut Client) -> T) -> Result<T, YoError> {
        Ok(f(&mut *self.client(true)?))
    }

    /// A step that only reads the last committed state, without the turn.
    #[track_caller]
    fn look<T>(&self, f: impl FnOnce(&Client) -> T) -> Result<T, YoError> {
        Ok(f(&*self.client(true)?))
    }

    /// `look` for what reads contacts or friends on demand: `State` when a read failed (the answer may be short).
    #[track_caller]
    fn read_whole<T>(&self, f: impl FnOnce(&Client) -> T) -> Result<T, YoError> {
        self.look(|c| {
            let answer = f(c);
            (!c.reads_failed()).then_some(answer).ok_or(YoError::State)
        })?
    }

    /// `Bots::keep_bots`, the turn only where one is not kept yet: with nothing to write, a phone slowed down in the
    /// background held it for seconds, and the notification service waited.
    fn keep_bots(&self) -> Result<(), YoError> {
        match self.look(|c| c.bots_to_keep().is_empty())? {
            true => Ok(()),
            false => Ok(self.with(|c| c.keep_bots())??),
        }
    }

    /// Process-local settings: neither the turn nor the database.
    #[track_caller]
    fn configure<T>(&self, f: impl FnOnce(&mut Client) -> T) -> Result<T, YoError> {
        Ok(f(&mut *self.client(false)?))
    }

    /// What a closed client still says (the account key). It waits for the step under way and its request: not for the
    /// main thread (`device`).
    #[track_caller]
    fn read<T>(&self, f: impl FnOnce(&Client) -> T) -> T {
        f(&self.taken(|_| ()))
    }
}

/// The client's steps while it asks whether it still is the account's device (`YoClient::ask_inbox`): what one of them
/// leaves to go waits for the answer, and none asks that question itself.
struct Asking<'a>(&'a YoClient);

impl yo_core::shared::Locked for Asking<'_> {
    type Content = Content;
    type Error = YoError;

    #[track_caller]
    fn step<T>(&self, step: impl FnOnce(&mut Client) -> T) -> Result<T, YoError> {
        Ok(self.0.in_turn(Turn::take_again, false, step)?.0)
    }

    fn forget(&self, deliveries: &yo_core::Deliveries) {
        shared::Locked::forget(self.0, deliveries);
    }

    fn in_memory(&self, change: impl FnOnce(&mut Client)) {
        shared::Locked::in_memory(self.0, change);
    }

    fn current(&self) -> Result<(), YoError> {
        shared::Locked::current(self.0)
    }

    fn front(&self) -> bool {
        shared::Locked::front(self.0)
    }

    fn keep(&self, _: Vec<Event>) {}
}

/// The bindings' steps: the turn, then the client on the database's current state.
impl yo_core::shared::Locked for YoClient {
    type Content = Content;
    type Error = YoError;

    #[track_caller]
    fn step<T>(&self, step: impl FnOnce(&mut Client) -> T) -> Result<T, YoError> {
        self.with_again(step)
    }

    fn forget(&self, deliveries: &yo_core::Deliveries) {
        _ = self.configure(|c| c.forget_deliveries(deliveries));
    }

    fn in_memory(&self, change: impl FnOnce(&mut Client)) {
        _ = self.configure(change);
    }

    fn current(&self) -> Result<(), YoError> {
        YoClient::current(self, |_| ())
    }

    fn front(&self) -> bool {
        self.shared.lock.as_deref().is_none_or(|lock| lock.front())
    }

    /// They are in the state, and `given` knows that no call brought them.
    fn keep(&self, _: Vec<Event>) {}
}

#[uniffi::export]
impl YoClient {
    /// A silent Yo-to-Yo probe. Each step gives the client back; inbox consumers go on receiving meanwhile.
    pub fn round_trip_probe(&self, target: String, timeout_ms: u64) -> Result<Option<u64>, YoError> {
        let _probe = self.probe.try_lock().map_err(|_| YoError::State)?;
        let mut probe = self.with_sent(|c| c.round_trip_probe_begin(&target, timeout_ms))??;
        let began = probe.began;
        loop {
            let Some(mut reply) = probe.receive(timeout_ms) else { return Ok(None) };
            // The listener had the reply and opened it: over now, not once its step has saved and given back the turn
            // (15 to 19 ms on an iPhone). That step saves what it took in before the hub hears of it, as ever.
            if reply.answered() {
                let elapsed = began.elapsed().as_millis() as u64;
                return Ok((elapsed < timeout_ms).then_some(elapsed));
            }
            let done = self.with(|c| c.round_trip_probe_poll(&mut reply))??;
            let elapsed = began.elapsed().as_millis() as u64;
            if done || elapsed >= timeout_ms {
                return Ok((done && elapsed < timeout_ms).then_some(elapsed));
            }
            probe = self.with(|c| c.round_trip_probe_wait(&reply, timeout_ms - elapsed))??;
        }
    }

    /// Whether a connect link's service (its name) is on Yo, asked of the hub before "Connect …?": `false` only when the
    /// hub says it is not ("Not on Yo", nothing asked); offline or any other failure is `true` (asked as before).
    pub fn service_on_yo(&self, service: String) -> bool {
        self.with(|c| c.service_on_yo(&service)).unwrap_or(true)
    }

    /// Connects a service (its name) with another one: the code of its connect link, once the user allowed it.
    pub fn connect_service(&self, service: String, code: String) -> Result<(), YoError> {
        let code = yo_core::unb64(&code).ok().and_then(|c| c.try_into().ok()).ok_or(YoError::State)?;
        self.with(|c| c.connect_service(&service, code))??;
        Ok(())
    }

    /// Declines it instead: the code of its connect link, so whoever waits is told.
    pub fn decline_service(&self, service: String, code: String) -> Result<(), YoError> {
        let code = yo_core::unb64(&code).ok().and_then(|c| c.try_into().ok()).ok_or(YoError::State)?;
        self.with(|c| c.decline_service(&service, code))??;
        Ok(())
    }

    /// The services connected with another one, waiting, refused or ending.
    pub fn connections(&self) -> Vec<ConnectionInfo> {
        self.look(|c| c.connections()).unwrap_or_default()
    }

    /// Since when a service (its user id) is connected, ms since 1970, the same on every device of the account; 0 when
    /// it is not.
    pub fn connected_since_ms(&self, user: String) -> u64 {
        self.look(|c| c.connected_since(&user)).ok().flatten().unwrap_or(0)
    }

    /// Ends a service's connection (its user id).
    pub fn disconnect_service(&self, user: String) -> Result<(), YoError> {
        self.with(|c| c.disconnect_service(&user))??;
        Ok(())
    }

    /// Sign-out's "stop waking this phone": the hub's push registration of this device cleared, before the state
    /// goes. `true`: done (the hub confirmed, or the device is gone or replaced there); `false`: not confirmed now (the
    /// network, the hub away): the app keeps the state aside and asks again (`push_off_parked`).
    pub fn push_off(&self) -> bool {
        match self.set_push(0, String::new()) {
            Ok(()) => true,
            // Closed meanwhile: not asked; the copy of the state asks.
            Err(YoError::Closed) => false,
            Err(error) => !push_off_retried(&error),
        }
    }

    /// Whether the client is closed (`close`, or its state gone or another device's or account's at a step): every
    /// step fails with `Closed`; the app opens the state again rather than taking that for a problem.
    pub fn is_closed(&self) -> bool {
        self.closed.load(Ordering::Relaxed)
    }

    /// Signed out: the client stops after the step under way and every later step fails with `Closed`.
    pub fn close(&self) {
        let mut client = self.taken(|_| ());
        client.stop_persisting();
        self.closed.store(true, Ordering::Relaxed);
    }

    /// Opens the state in `db` without the turn. `lock`: the turn writing steps take (none: one process). `guest`: an
    /// extension that leaves received events for the app. Only when opening changes the state does it take the turn and
    /// open again. `State`: no state, or not with this key. A registration that waited there: `registration`.
    #[uniffi::constructor]
    pub fn open_db(
        transport: Arc<dyn HttpTransport>,
        db: Arc<StateDb>,
        state_key: Vec<u8>,
        guest: bool,
        lock: Option<Arc<dyn StateLock>>,
    ) -> Result<Arc<Self>, YoError> {
        let key = key_of(state_key)?;
        let http: Arc<dyn yo_core::Transport> = wire(transport);
        // On demand: its sessions, contacts and friends each read when used, never the whole state (an extension's
        // memory is small).
        let open = || -> Result<(Client, bool, Shared), YoError> {
            let (Loaded::Newer { word, state, records }, backing) = db.0.load_backed(&key)? else {
                return Err(YoError::State);
            };
            let admitted = state.admit_hash.is_some();
            let (mut client, changed) = Client::from_backed_snapshot_as(http.clone(), *state, records, backing, guest)?;
            // Pinned before anything runs: a registration finished here may take its place in the vault.
            vault::set_up(&mut client);
            Ok((client, changed, Shared { admitted, ..Shared::new(&db, Some(word), lock.clone()) }))
        };
        let (mut client, changed, shared) = open()?;
        if guest && client.is_registering() {
            return Err(YoError::State); // the app's to finish
        }
        if guest || !(changed || client.is_registering()) {
            client.keep_in(shared.store.clone(), key);
            return Ok(Self::on(client, shared));
        }
        let mut turn = first_turn(&lock)?;
        let (mut client, _, shared) = open()?;
        if let Some(turn) = &mut turn {
            turn.store = Some(shared.store.clone());
        }
        client.persist_to(shared.store.clone(), key)?;
        yo_core::registration::finish_at_opening(&mut client, http.as_ref(), &db.0)?;
        drop(turn);
        Ok(Self::on(client, shared))
    }

    /// After `DeviceLimit` (multi-device): finishes the account's registration refused on this `db` (kept in memory) in
    /// place of its device `replace`, the owner's choice. `State` when none of `account_secret` waits. Its own
    /// constructor: one more argument on `register_username_db` breaks the call on Android (JNA, past 13).
    #[uniffi::constructor]
    pub fn register_replacing_db(
        transport: Arc<dyn HttpTransport>,
        db: Arc<StateDb>,
        state_key: Vec<u8>,
        lock: Option<Arc<dyn StateLock>>,
        account_secret: Vec<u8>,
        replace: u8,
    ) -> Result<Arc<Self>, YoError> {
        let key = key_of(state_key)?;
        let secret = key_of(account_secret)?;
        patience::tried(transport, &db.2, |http| {
            let mut turn = first_turn(&lock)?;
            let aside = db.aside().take_if(|refused| refused.account_secret() == secret);
            if let Some(mut refused) = aside.filter(|_| matches!(db.0.word(), Ok(None))) {
                refused.persist_to(Shared::new(&db, None, lock.clone()).store, key)?;
            }
            // Not readable now is not none (`Save`): the choice is asked for again, nothing goes.
            let (Loaded::Newer { word, state, records }, backing) = db.0.load_backed(&key)? else {
                return Err(YoError::State);
            };
            let admitted = state.admit_hash.is_some();
            let (mut client, _) = Client::from_backed_snapshot(http.clone(), *state, records, backing)?;
            vault::set_up(&mut client);
            if !client.is_registering() || client.account_secret() != secret {
                return Err(YoError::State);
            }
            let shared = Shared { admitted, ..Shared::new(&db, Some(word), lock.clone()) };
            if let Some(turn) = &mut turn {
                turn.store = Some(shared.store.clone());
            }
            client.persist_to(shared.store.clone(), key)?;
            client.replace_on_register(replace)?;
            client.finish_registration().map_err(|e| db.answered(&key, http, e))?;
            drop(turn);
            Ok(Self::on(client, shared))
        })
    }

    /// Registers a username into `db` under the turn, replacing what is there; saved before the request leaves. The
    /// same account's registration still unanswered there is finished instead, with the device it made
    /// (`DeviceLimit`: `register_replacing_db`). No more arguments: past 13 the call breaks on Android (JNA).
    #[uniffi::constructor(default(attest = None))]
    #[allow(clippy::too_many_arguments)]
    pub fn register_username_db(
        transport: Arc<dyn HttpTransport>,
        db: Arc<StateDb>,
        state_key: Vec<u8>,
        lock: Option<Arc<dyn StateLock>>,
        username: String,
        account_secret: Option<Vec<u8>>,
        legacy_seed: Option<Vec<u8>>,
        legacy_storage_key: Option<Vec<u8>>,
        name: Option<String>,
        push_platform: u8,
        push_token: String,
        attest: Option<YoAttest>,
    ) -> Result<Arc<Self>, YoError> {
        let key = key_of(state_key)?;
        let attest =
            attest.map(|a| yo_core::Attested { platform: a.platform, payload: a.payload, challenge: a.challenge });
        let account = account_secret.map(key_of).transpose()?;
        let seed = legacy_seed.map(key_of).transpose()?;
        let legacy = legacy_storage_key.map(key_of).transpose()?.or(seed.map(|seed| yo_core::storage::key(&seed)));
        let push = yo_core::Push { platform: push_platform, token: push_token.into_bytes().into() };
        // Without a key of the app's nothing tells that a registration kept here is this one's: tried once.
        patience::tried_if(account.is_some(), transport, &db.2, |http| {
            let mut turn = first_turn(&lock)?;
            if let Some(secret) = account {
                if let Some(resumed) = Self::resumed(http, &db, &key, &lock, &mut turn, secret)? {
                    return Ok(resumed);
                }
            }
            let shared = Shared::new(&db, db.0.word()?, lock.clone());
            if let Some(turn) = &mut turn {
                turn.store = Some(shared.store.clone());
            }
            let store = shared.store.clone();
            let mut client = Client::register_username_saved(
                http.clone(),
                store,
                key,
                &username,
                account,
                legacy,
                name.clone(),
                push.clone(),
                attest.clone(),
            )
            .map_err(|e| db.answered(&key, http, e))?;
            shared.keep(&mut client, &db, key)?;
            drop(turn);
            Ok(Self::on(client, shared))
        })
    }

    /// Sends again what the hub did not take yet (`waiting`), without holding the client.
    pub fn deliver(&self) -> Result<Vec<YoEvent>, YoError> {
        if let Err(YoError::Replaced) = self.still_here() {
            return Err(YoError::Replaced);
        }
        let deliveries = shared::deliver_begin(self)?;
        self.hand_own(shared::deliver(self, deliveries)?)
    }

    /// A Yo, with a photo or video or not. Its way to the hub does not hold the client where a session is in place.
    pub fn send(&self, target: SendTarget, kind: MessageKind) -> Result<Vec<YoEvent>, YoError> {
        self.send_as(target, kind, None)
    }

    /// `send` for a Yo that another process may send too (`OneSend`): none when this one was not to. The sessions it
    /// needs are opened before it is taken, so no request of the hub's lies between `take` and `queued`. Past the
    /// hub's limit (`429`) it is taken without: the core's saved outbox has it and opens them later.
    pub fn send_once(
        &self,
        target: SendTarget,
        kind: MessageKind,
        once: Arc<dyn OneSend>,
    ) -> Result<Option<Vec<YoEvent>>, YoError> {
        self.brake.pass();
        self.ask_first()?;
        let content = Content::try_from(kind)?;
        let target = match target.into() {
            shared::Target::User(to) => shared::Target::User(shared::user_for(self, &to)?),
            group => group,
        };
        let begin = |c: &mut Client| {
            if !once.take() {
                return Once::NotOurs;
            }
            let begun = match &target {
                shared::Target::User(user) => c.send_begin(user, content.clone()),
                shared::Target::Group(id) => c.send_group_begin(id, content.clone()),
            };
            match begun {
                Some(deliveries) => {
                    once.queued();
                    Once::Queued(deliveries)
                }
                None => {
                    once.put_back();
                    Once::NoSession
                }
            }
        };
        let mut received = Vec::new();
        let mut begun = self.with(begin)?;
        if let Once::NoSession = begun {
            received = match shared::open(self, &target) {
                Err(YoError::Refused { status: 429 }) => Vec::new(),
                opened => opened?.1,
            };
            begun = self.with(begin)?;
        }
        // What opening received is in the state, and comes with what the send brings or with the next call.
        let Some(sent) = self.send_begun(begun, &target, &content, &once)? else { return Ok(None) };
        let mut all = self.hand_after(received);
        all.extend(sent);
        Ok(Some(all))
    }

    /// "Send as Request" (spec 3.3): what waits for `user` (id) goes signed, so the hub learns who writes to them. Only
    /// after the person chose it: `YoUndelivered::queue_again` first, then this.
    pub fn send_as_request(&self, user: String) -> Result<Vec<YoEvent>, YoError> {
        Ok(self.hand_after(self.with(|c| c.send_as_request(&user))??))
    }

    /// Uploads a sealed photo or video for its Yo to `target`: the chat or the group's sessions opened first if
    /// needed, the upload without the client. What opening received.
    pub fn upload_media_to(
        &self,
        target: SendTarget,
        media: YoMedia,
        ciphertext: Vec<u8>,
    ) -> Result<Vec<YoEvent>, YoError> {
        self.ask_first()?;
        let media = media.try_into()?;
        // As `shared::upload`, but what opening received needs no save when the upload fails (`given`).
        let (fetches, received) = shared::open(self, &target.into())?;
        let uploaded = self.with(|c| c.upload(&media, fetches)).and_then(|upload| Ok(upload?.send(&ciphertext)?));
        uploaded?;
        Ok(self.hand_after(received))
    }

    /// `upload_media_to` for what is picked once and sent to several chats, `share` naming it (another one for each pick):
    /// the first chat's is uploaded and goes at once, the others' Yos name the same file at the hub, which keeps it until
    /// all of them have it (Oy spec 4.3). With a hub from before, or twice to one chat: an upload of its own.
    pub fn upload_media_shared(
        &self,
        target: SendTarget,
        share: String,
        media: YoMedia,
        ciphertext: Vec<u8>,
    ) -> Result<SharedUpload, YoError> {
        self.ask_first()?;
        let media = media.try_into()?;
        let (media, received) =
            shared::upload_shared(self, &self.sharing, &target.into(), &share, &media, &ciphertext)?;
        Ok(SharedUpload { media: media.into(), events: self.hand_after(received) })
    }

    /// Whether an extension's last `sync` left Yos at the hub (it takes in up to a hundred a call): `sync` again for
    /// the rest, as long as there is time. The same after a part (`sync_part`): the next are more of the same, and make
    /// no sound of their own.
    pub fn inbox_more(&self) -> bool {
        self.read(|c| c.inbox_more())
    }

    /// In how many ms a Yo taken from the hub but not shown yet (its sender's new device is still to be looked up) is
    /// worth another `sync`. None: there is none.
    pub fn deferred_due_ms(&self) -> Option<u64> {
        self.look(|c| c.deferred_due()).ok().flatten()
    }

    /// An extension's `sync` begins no more requests after `ms` from now: what is left then waits (`inbox_more`).
    pub fn read_inbox_for(&self, ms: u64) {
        _ = self.configure(|c| c.read_inbox_for(std::time::Duration::from_millis(ms)));
    }

    /// Envelopes the hub has not taken yet: `deliver` them again in a while.
    pub fn waiting(&self) -> u32 {
        self.look(|c| c.waiting()).map_or(0, |n| n.try_into().unwrap_or(u32::MAX))
    }

    /// The "Waiting to Send" banner's count: what the user sent and the hub should have taken by now (not on its way,
    /// no receipts or keys, nothing one recipient's own state holds).
    pub fn waiting_unheld(&self) -> u32 {
        self.look(|c| c.waiting_unheld()).map_or(0, |n| n.try_into().unwrap_or(u32::MAX))
    }

    /// Whether something of the outbox goes by itself: what `waiting_unheld` counts, and what is on its way to the hub
    /// right now, which that leaves out until the hub answered. In one look: between two, one could be in neither.
    /// Not what a `send` that has not returned still asks the hub about: the caller counts its own. Also when the outbox
    /// cannot be read: nobody knows then.
    pub fn outbox_goes(&self) -> bool {
        let sending = |c: &Client| c.outbox_view().iter().any(|e| e.reason == yo_core::OutboxReason::Sending);
        self.look(|c| c.waiting_unheld() > 0 || sending(c)).unwrap_or(true)
    }

    /// The Yos, photos and videos sent from here that nobody has: for the word on a device that was replaced, whose outbox
    /// goes no more. One to a group counts once, and not if any member has it; nor one on its way right now, nor what
    /// waits for its receiver (`waiting_unheld`). For the main thread: as the last step left it, and none if one that runs
    /// does not end within a second.
    pub fn unsent_yos(&self) -> u32 {
        let count = |c: &Client| {
            let mut to: BTreeMap<String, Vec<usize>> = BTreeMap::new();
            for entry in c.outbox_view().into_iter().filter(|e| e.user != c.user_id()) {
                if let Some(group) = entry.group {
                    to.entry(group).or_default().push(entry.count);
                }
            }
            let envelopes: usize = to.values().flatten().sum();
            let nobody = |group: &String| all_waits(c, &shared::Target::Group(group.clone()));
            let groups: usize = to.iter().filter(|(g, _)| nobody(g)).filter_map(|(_, waits)| waits.iter().min()).sum();
            c.waiting_unheld().saturating_sub(envelopes) + groups
        };
        let until = Instant::now() + std::time::Duration::from_secs(1);
        let unsent = loop {
            match self.client.try_lock() {
                Ok(client) => break count(&client),
                Err(TryLockError::Poisoned(client)) => break count(&client.into_inner()),
                Err(TryLockError::WouldBlock) if Instant::now() < until => {
                    std::thread::sleep(std::time::Duration::from_millis(10));
                }
                Err(TryLockError::WouldBlock) => break 0,
            }
        };
        unsent.try_into().unwrap_or(u32::MAX)
    }

    /// What waits for `user` (id) waits for them alone: a request past its bucket (spec 3.3: at the hub's time, or at
    /// once with their yes), a full inbox, no session to be had. The bar says "Waiting to Send", no banner. A group
    /// (`group:ID`): whether a Yo to it waits so for any member, its bar says the same.
    pub fn request_held(&self, user: String) -> bool {
        self.look(|c| c.request_held(user.strip_prefix("group:").unwrap_or(&user))).unwrap_or(false)
    }

    /// After a `send` that succeeded: what it waits for in the outbox (no network, a limit, their key), none once the
    /// hub has it. The bar, the watch, the widget and Siri then say "Waiting to Send", never "Sent". A group's waits
    /// while no other member's went. Also when the outbox cannot be read (iOS took the turn back): nobody knows then.
    pub fn send_waits(&self, target: SendTarget) -> Option<product::ProductWait> {
        let target = target.into();
        // Queued behind what is on its way to them already (the key of an "Accept and Yo"): that way takes it along, and
        // the hub's answer is there in a moment.
        let until = std::time::Instant::now() + UNDER_WAY;
        loop {
            let (waits, under_way) =
                self.look(|c| (all_waits(c, &target), under_way(c, &target))).unwrap_or((true, false));
            if !waits || !under_way || std::time::Instant::now() >= until {
                return waits.then(product::product_wait_to_send);
            }
            std::thread::sleep(std::time::Duration::from_millis(20));
        }
    }

    /// Yos received since the app last showed them, by the app or the notification service: the badge.
    pub fn unread(&self) -> u32 {
        self.look(|c| c.unread()).unwrap_or(0)
    }

    /// Whether something came to this client since it was opened that it could not show or say of what it was: dropped,
    /// put aside for later, a group not to be had. Then nobody can say that there is no new Yo. From a sender the
    /// account does not accept nothing counts. Also when the state cannot be read.
    pub fn unsure(&self) -> bool {
        self.look(|c| c.deferred() > 0 || !c.drop_reasons().is_empty()).unwrap_or(true)
    }

    /// The app showed every Yo received: the badge is empty.
    pub fn mark_read(&self) {
        _ = self.with(|c| c.mark_read());
    }

    /// These events are shown or stored: they will not come again after a crash.
    pub fn acknowledge(&self, events: Vec<YoEvent>) {
        self.noted(events);
    }

    pub fn user_id(&self) -> String {
        self.device().user.clone()
    }

    /// This device's number in its account: the one `own_devices` lists as this device.
    pub fn device_number(&self) -> u8 {
        self.read(|c| c.device_number())
    }

    /// This device's key (64 hex digits), another one at each registration.
    pub fn device_key(&self) -> String {
        yo_core::own_device::device_key_hex(&self.device().key)
    }

    /// Whether this device is gone (`Replaced`) because the hub removed it as dormant beside another device in use,
    /// not replaced or removed by the account.
    pub fn removed_as_inactive(&self) -> bool {
        self.device().inactive
    }

    /// The username as its owner writes it ("José").
    pub fn username(&self) -> Option<String> {
        self.device().name.clone()
    }

    /// The account key's 32-byte secret: what the backup seals, for registering on a new phone.
    pub fn account_secret(&self) -> Vec<u8> {
        self.read(|c| c.account_secret().to_vec())
    }

    /// Stores the backup record, replacing the one before: `sealed` (the app's JSON) under K, K wrapped by the recovery
    /// key and as `passkey` says. K is the core's: the kept record's with `Keep` (under the same recovery key, else
    /// `State`), a new one with `New` or `None`, so a door changed (a new recovery key, a passkey added or removed)
    /// never leaves an old door able to open what is sealed from then on (spec 2.4). A rotation with a passkey asks it
    /// again (`New`).
    pub fn put_backup(&self, sealed: Vec<u8>, recovery_key: String, passkey: YoPasskeyDoor) -> Result<(), YoError> {
        let record = backup_record(&sealed, &recovery_key, &passkey)?;
        Ok(self.with(|c| c.put_backup(&record))??)
    }

    /// `put_backup` that replaces none: the hub stores it only while the account has no backup and no vault (one under
    /// this same key stays as it is: done). `Refused` 409: there is another, made meanwhile; 405: the hub does not know
    /// the request. Nothing is written then.
    pub fn put_first_backup(
        &self,
        sealed: Vec<u8>,
        recovery_key: String,
        passkey: YoPasskeyDoor,
    ) -> Result<(), YoError> {
        let record = backup_record(&sealed, &recovery_key, &passkey)?;
        Ok(self.with(|c| c.put_first_backup(&record))??)
    }

    /// What the notification service (or the share extension) received and saved for the app, without the hub.
    pub fn saved_events(&self) -> Result<Vec<YoEvent>, YoError> {
        let saved = self.with(|c| c.saved_for_app())??;
        self.hand(saved)
    }

    /// Waits up to `wait_s` seconds for mail without holding the client and processes it; the hub's ack and the work
    /// after it go first in the next `sync`.
    pub fn sync(&self, wait_s: u64) -> Result<Vec<YoEvent>, YoError> {
        self.hand(self.sync_with(wait_s, false, false)?)
    }

    /// `sync` for the listener of an app in front: of an inbox with very many Yos one full answer (100) at a time, to
    /// be shown before the next (`inbox_more`). Everyone else, a push's pass above all, has one call and takes `sync`.
    pub fn sync_part(&self, wait_s: u64) -> Result<Vec<YoEvent>, YoError> {
        self.hand(self.sync_with(wait_s, false, true)?)
    }

    /// `sync_unsaved`, as `sync_part`.
    pub fn sync_part_unsaved(&self, wait_s: u64) -> Result<Vec<YoEvent>, YoError> {
        self.hand(self.sync_with(wait_s, true, true)?)
    }

    /// True once after this device was off so long that some Yos are missing here: the app says so
    /// (`ProductText::YosMissing`). Asks the hub only then, no lock held meanwhile; an error: asked again later, also after a
    /// restart.
    pub fn take_missed(&self) -> Result<bool, YoError> {
        if !self.look(|c| c.missed())? {
            return Ok(false);
        }
        let Some(word) = self.with(|c| c.take_missed_begin())?? else { return Ok(false) };
        let answer = word.send();
        Ok(self.with(|c| c.take_missed_end(answer))??)
    }

    /// `sync`, its events handed out before they are saved, so the app shows them first; `save_received` saves them
    /// right after. Nothing is acknowledged at the hub before that save: an app that dies first fetches them again.
    /// Only for an app whose database no other process writes (Android; never with iOS's notification service).
    pub fn sync_unsaved(&self, wait_s: u64) -> Result<Vec<YoEvent>, YoError> {
        self.hand(self.sync_with(wait_s, true, false)?)
    }

    /// Saves what `sync_unsaved` handed out.
    pub fn save_received(&self) -> Result<(), YoError> {
        Ok(self.with(|c| c.save_handed())??)
    }

    /// A push came: a long poll held up by the brake goes now, not in a moment.
    pub fn hurry(&self) {
        self.brake.pass();
    }

    /// Writes a change of the friends, blocks or settings to the hub now, not with the inbox's next answer.
    pub fn write_storage(&self) -> Result<(), YoError> {
        self.keep_bots()?;
        shared::write_storage(self).map(drop)
    }

    /// When the app comes to the foreground. The outbox goes before and after as `deliver` does, without the turn: under
    /// it, a slow network kept the notification service waiting past its 10 s (SharedAccess 35, the push shown
    /// unread) and the app's own steps with it.
    pub fn maintenance(&self) -> Result<Vec<YoEvent>, YoError> {
        self.maintenance_with(false)
    }

    /// `maintenance` beside a listener (`sync_part`), which goes on with what one full answer leaves.
    pub fn maintenance_part(&self) -> Result<Vec<YoEvent>, YoError> {
        self.maintenance_with(true)
    }

    fn maintenance_with(&self, parts: bool) -> Result<Vec<YoEvent>, YoError> {
        self.brake.pass();
        self.note_again();
        let mut told = self.acknowledge_inbox()?;
        let mut received = self.deliver_waiting();
        // A delivery may have read the inbox (a friend's new device): told here too, or the core would under the turn.
        if told {
            told = self.acknowledge_inbox()?;
        }
        let rest = match told {
            true => self.keep_bots().and_then(|()| shared::maintenance(self, parts)),
            // The core's maintenance would tell the hub again, under the turn. A look at the inbox does not, and what is
            // due after it comes with the next one: the Yos show all the same.
            false => self.keep_bots().and_then(|()| self.receive_round(0, false, parts)),
        };
        received.extend(rest?);
        // What the maintenance queued (receipts, a profile key for contacts).
        received.extend(self.deliver_waiting());
        // Signed out or switched while the hub was asked without the turn: an error, nothing of that account shows.
        self.hand(received)
    }

    pub fn attest_due(&self, now_ms: u64) -> bool {
        self.look(|c| c.attest_due(now_ms)).unwrap_or(false)
    }

    pub fn attest_challenge(&self) -> Result<Option<Vec<u8>>, YoError> {
        let challenge = self.with(|c| c.attest_challenge_begin())??.attest_challenge()?;
        if challenge.is_none() {
            self.with(|c| c.attest_off())??;
        }
        Ok(challenge)
    }

    pub fn attest_send(&self, platform: u8, payload: Vec<u8>) -> Result<u8, YoError> {
        let verdict =
            self.with(|c| c.attest_send_begin(platform, payload)).and_then(|request| Ok(request?.attest_send()?));
        self.with(|c| c.attest_outcome(verdict.as_ref().ok().copied()))??;
        verdict
    }

    pub fn attest_failed(&self, now_ms: u64) -> Result<(), YoError> {
        Ok(self.with(|c| c.attest_failed(now_ms))??)
    }

    pub fn set_push(&self, platform: u8, token: String) -> Result<(), YoError> {
        let push = yo_core::Push { platform, token: token.into_bytes().into() };
        Ok(self.with(|c| c.set_push(push))??)
    }

    pub fn contacts(&self) -> Vec<ContactInfo> {
        self.look(|c| services_marked(c, c.contacts())).unwrap_or_default()
    }

    /// A page of the contacts (by user, after `after`): the contacts screen asks page by page, read on demand.
    /// `State` when the database could not be read now (the page may be short): shown nothing of, asked again later.
    pub fn contacts_page(&self, after: Option<String>, limit: u32) -> Result<YoContactPage, YoError> {
        let (contacts, next) = self.read_whole(|c| {
            let (contacts, next) = c.contacts_page(after.as_deref(), limit as usize);
            (services_marked(c, contacts), next)
        })?;
        Ok(YoContactPage { contacts, next })
    }

    /// The users whose contact is a request (listed, not said yes to), from the core's index: an extension marks them
    /// without the whole list. `State` as `contacts_page`.
    pub fn request_users(&self) -> Result<Vec<String>, YoError> {
        self.read_whole(|c| c.request_users())
    }

    /// The users with an open request, answered neither with yes nor no: what a list that lost them shows again.
    /// `request_users` also has those declined or removed. `State` as `contacts_page`.
    pub fn open_request_users(&self) -> Result<Vec<String>, YoError> {
        self.read_whole(|c| c.open_request_users())
    }

    /// One contact (by user id), read on demand; none if not a contact. `State` as `contacts_page`.
    pub fn contact(&self, user: String) -> Result<Option<ContactInfo>, YoError> {
        self.read_whole(|c| c.contact_info(&user).map(|contact| ContactInfo { bot: c.knows_bot(&user), ..contact }))
    }

    /// The groups the account's storage holds that this device has not fetched (after a link): fetched when used, or
    /// a few at a time for the list (`fetch_stored_groups`).
    pub fn stored_groups(&self) -> Vec<String> {
        self.look(|c| c.stored_groups()).unwrap_or_default()
    }

    /// Fetches up to `limit` of the `stored_groups` (the app's list after a link, a few at a time).
    pub fn fetch_stored_groups(&self, limit: u32) -> Result<Vec<YoEvent>, YoError> {
        Ok(self.hand_after(self.with(|c| c.fetch_stored_groups(limit as usize))??))
    }

    /// Who a name is, as the hub says, without holding the client; `None`: nobody by that name.
    pub fn whois(&self, name: String) -> Result<Option<YoWhois>, YoError> {
        // A name no one can own (an invite link's malformed name) is nobody, not a failed lookup to retry.
        let whois = match self.with(|c| c.whois_begin(&name))? {
            Err(yo_core::Error::Protocol("format")) => return Ok(None),
            begun => begun?,
        };
        match whois.ask() {
            Ok(yo_core::Found { user, username, bot, account_key }) => {
                self.with(|c| c.note_bot(&user, bot))??;
                Ok(Some(YoWhois { user, username, bot, account_key: account_key.to_vec() }))
            }
            Err(yo_core::Error::NoSuchAccount) => Ok(None),
            Err(error) => Err(error.into()),
        }
    }

    /// A signed read-only hub check, without holding the client during the request.
    pub fn status_probe(&self) -> Result<u16, YoError> {
        let probe = self.with(|c| c.status_probe_begin())??;
        Ok(probe.status()?)
    }

    /// Pins the sender-certificate trust roots (spec 4.1); without one every delivery goes identified.
    pub fn set_trust_roots(&self, keys: Vec<Vec<u8>>) -> Result<(), YoError> {
        let keys = keys_of(keys)?;
        self.configure(|c| c.set_trust_roots(keys))
    }

    /// Pins the hub's zkgroup public params (spec 3.4). Without them no group is made, changed or fetched.
    pub fn set_zk_params(&self, params: Vec<u8>) -> Result<(), YoError> {
        Ok(self.configure(|c| c.set_zk_params(&params))??)
    }

    /// This device's security now: keys at the hub, sessions, verified contacts.
    pub fn security_status(&self) -> SecurityStatus {
        self.look(|c| c.security_status()).unwrap_or_default()
    }

    /// The session with a contact's device (user id), if any.
    pub fn sessions_with(&self, user: String) -> Result<Vec<SessionInfo>, YoError> {
        self.look(|c| c.sessions_with(&user))
    }

    /// The account key a contact is pinned to (hex), as it was first seen or last confirmed.
    pub fn account_key_of(&self, user: String) -> Option<String> {
        self.look(|c| c.account_key_of(&user)).ok().flatten()
    }

    pub fn safety_number(&self, who: String) -> Result<String, YoError> {
        // The contact's identity looked up again first, as its side does (Oy spec 2.3, 2.6): both show the same
        // number, v3 once both have an identity. Offline: the number as pinned here.
        let _ = shared::refresh_contact_identity(self, &who);
        Ok(self.look(|c| c.safety_number(&who))??)
    }

    /// The safety number's QR code payload (spec 2.3), shown for the contact to scan.
    pub fn safety_code(&self, who: String) -> Result<Vec<u8>, YoError> {
        Ok(self.look(|c| c.safety_code(&who))??)
    }

    /// Whether a code scanned off the contact's screen (the QR code's own bytes) matches.
    pub fn safety_code_matches(&self, who: String, scanned: Vec<u8>) -> Result<bool, YoError> {
        Ok(self.look(|c| c.safety_code_matches(&who, &scanned))??)
    }

    /// What this account's own code says of its key (Oy spec 2.3), for its QR code beside the name.
    pub fn code_mark(&self) -> Result<String, YoError> {
        self.look(|c| c.code_mark())
    }

    /// A contact whose own code was scanned and matched the key the hub named (`code_matches`): noted, unless verified.
    pub fn match_code(&self, user: String, account_key: Vec<u8>) -> Result<(), YoError> {
        let key = account_key.try_into().map_err(|_| yo_core::Error::Protocol("account key"))?;
        Ok(self.with(|c| c.match_code(&user, &key))??)
    }

    pub fn set_verified(&self, who: String, verified: bool) -> Result<(), YoError> {
        Ok(self.with(|c| c.set_verified(&who, verified))??)
    }

    /// Accepts a verified contact's new key, so sending goes on.
    pub fn confirm_identity(&self, who: String) -> Result<(), YoError> {
        Ok(self.with(|c| c.confirm_identity(&who))??)
    }

    /// Blocks (or unblocks) a user by user id or handle: nothing from them is shown, nothing is sent to them.
    pub fn set_blocked(&self, who: String, blocked: bool) -> Result<(), YoError> {
        self.ask_first()?;
        shared::set_blocked(self, &who, blocked)
    }

    /// The threads shown here (user or group ids, hex): this account's other devices let their notifications of them
    /// go, through the newest message received here (spec 3.2).
    pub fn mark_seen(&self, threads: Vec<String>) -> Result<(), YoError> {
        let taken = self.in_hand();
        if let Some(deliveries) = self.with(|c| c.mark_seen_begin(&threads))?? {
            // Without the turn, as a sync's outbox. It is saved: what does not go now waits for the next sync, in the
            // next process too. What the delivery received is in the state: the next look has it.
            if let Ok(Some(deliveries)) = self.still_to_go(deliveries, taken) {
                _ = shared::deliver(self, deliveries);
            }
        }
        Ok(())
    }

    /// Threads (user or group id, hex) another device of this account showed, through the message sent then (ms):
    /// their notifications of messages sent up to then go here too. Each is handed out once.
    pub fn take_seen(&self) -> Result<Vec<SeenThread>, YoError> {
        let due = self.with(|c| c.take_seen())??;
        Ok(due.into_iter().map(|(thread, through_ms)| SeenThread { thread, through_ms }).collect())
    }

    /// Says yes to a request (spec 3.3).
    pub fn accept(&self, who: String) -> Result<Vec<YoEvent>, YoError> {
        Ok(self.hand_after(self.with(|c| c.accept(&who))??))
    }

    /// Says no to a request: gone from the list; a later Yo from them is a request again.
    pub fn decline(&self, who: String) -> Result<(), YoError> {
        Ok(self.with(|c| c.decline(&who))??)
    }

    /// Says yes to a group someone not yet a contact added this account to.
    pub fn accept_group(&self, group: String) -> Result<Vec<YoEvent>, YoError> {
        Ok(self.hand_after(self.with(|c| c.accept_group(&group))??))
    }

    /// Whether strangers may send requests at all: off, the hub refuses them.
    pub fn set_requests_open(&self, open: bool) -> Result<(), YoError> {
        Ok(self.with(|c| c.set_requests_open(open))??)
    }

    pub fn requests_open(&self) -> bool {
        self.look(|c| c.requests_open()).unwrap_or(true)
    }

    /// The friends the account's storage keeps (spec 4.3): after a restore, the list to show.
    pub fn friends(&self) -> Vec<FriendInfo> {
        self.look(|c| c.with_bots(c.friends())).unwrap_or_default()
    }

    /// A page of the friends (by user, after `after`): the list asks page by page. `State` as `contacts_page`.
    pub fn friends_page(&self, after: Option<String>, limit: u32) -> Result<YoFriendPage, YoError> {
        let (friends, next) = self.read_whole(|c| {
            let (friends, next) = c.friends_page(after.as_deref(), limit as usize);
            (c.with_bots(friends), next)
        })?;
        Ok(YoFriendPage { friends, next })
    }

    /// Adds a friend (by user id) to the stored list, or changes its name or colour; to the hub with `write_storage`.
    pub fn set_friend(&self, user: String, name: Option<String>, color: Option<u8>) -> Result<(), YoError> {
        Ok(self.with(|c| c.set_friend(&user, name, color))??)
    }

    pub fn remove_friend(&self, user: String) -> Result<(), YoError> {
        Ok(self.with(|c| c.remove_friend(&user))??)
    }

    /// When the hub last held all of the storage (ms since 1970); none while a change waits to go up.
    pub fn storage_saved_at(&self) -> Result<Option<u64>, YoError> {
        self.look(|c| c.storage_saved_at())
    }

    /// This device waits until the account's other device lets it into the vault (with the old path off): how many friends
    /// added or changed here are on this device alone meanwhile, lost if it is signed out before. None: it does not wait.
    pub fn waits_for_device(&self) -> Option<u32> {
        self.look(|c| c.waits_for_vault()).ok().flatten().map(|friends| friends as u32)
    }

    /// The app's icon as stored ("Negative", "Original"); none for the default.
    pub fn app_icon(&self) -> Option<String> {
        self.look(|c| c.app_icon()).ok().flatten()
    }

    // The two setters keep a change that did not save in memory: it goes with the next save.

    pub fn set_app_icon(&self, icon: Option<String>) {
        _ = self.with(|c| c.set_app_icon(icon));
    }

    /// Left-handed mode as stored; none until chosen.
    pub fn left_handed(&self) -> Option<bool> {
        self.look(|c| c.left_handed()).ok().flatten()
    }

    pub fn set_left_handed(&self, left_handed: bool) {
        _ = self.with(|c| c.set_left_handed(left_handed));
    }

    /// Reports a user to the operator by the install id (`new_install_id`), not by this account. `NotOnYo`: no such
    /// user.
    pub fn report(&self, who: String, reason: ReportReason, install: String) -> Result<(), YoError> {
        let reason = match reason {
            ReportReason::Spam => yo_core::REPORT_SPAM,
            ReportReason::Abuse => yo_core::REPORT_ABUSE,
            ReportReason::Other => yo_core::REPORT_OTHER,
        };
        Ok(self.with(|c| c.report(&who, reason, &install))??)
    }

    /// Deletes the account at the hub with everything it holds about it; then forget this client and its state.
    pub fn delete_account(&self) -> Result<(), YoError> {
        Ok(self.with(|c| c.delete_account())??)
    }

    /// Old device, before another one is taken out for the new one's place: whether the code still takes an answer.
    /// `Refused` 404: it is over (expired, taken, or a v1 code, which a vault's account cannot answer); 409: answered.
    /// The code names no time of its own: the hub says. Only for a code about to be approved.
    pub fn link_check(&self, offer: YoLinkOffer) -> Result<(), YoError> {
        if !offer.pq && self.has_vault() && self.vault_enforced() {
            return Err(YoError::Refused { status: 404 });
        }
        let path = format!("{}?wait=0", oyip::net::api::link_path(&offer.id));
        let answer = self.transport.request("GET", &path, &[], &[]).map_err(yo_core::Error::Network)?;
        match answer.status {
            204 => Ok(()),
            200 => Err(YoError::Refused { status: 409 }),
            status => Err(YoError::Refused { status }),
        }
    }

    /// Old device, after the owner's tap (spec 2.5): seals this account to the new device and leaves it at the link.
    /// The new device is no device of the account yet: it may still be refused (`device_joined`).
    pub fn link_approve(&self, offer: YoLinkOffer) -> Result<(), YoError> {
        let offer = yo_core::link::Offer { id: offer.id, key: key_of(offer.key)?, pq: offer.pq };
        let before = self.own_devices()?;
        self.with(|c| c.link_approve(&offer))??;
        self.known_devices().get_or_insert_with(|| before.iter().map(device_id).collect());
        Ok(())
    }

    /// Whether a device joined the account that the person was not told of yet, as the hub lists them now: asked for a
    /// while after `link_approve`, and once `DeviceAdded` came. True once a device, whichever way finds it first.
    pub fn device_joined(&self) -> Result<bool, YoError> {
        let now: Vec<_> = self.own_devices()?.iter().map(device_id).collect();
        let mut known = self.known_devices();
        // None approved here since the start: only `DeviceAdded` asks then, and it is right.
        let before = known.as_ref().map(HashSet::len);
        let known = known.get_or_insert_default();
        known.extend(now);
        Ok(before.is_none_or(|before| known.len() > before))
    }

    /// Whether the account has a backup at the hub, whichever phone made it. None: the hub does not say, or it has none
    /// while the account has other devices, one of which may be about to save its key.
    pub fn has_backup(&self) -> Result<Option<bool>, YoError> {
        BACKUP.set(None);
        let devices = self.with(|c| c.own_devices())??;
        Ok(BACKUP.take().filter(|has| *has || devices.len() == 1))
    }

    /// This account's devices as the hub lists them, for the owner to choose one to remove (multi-device).
    pub fn own_devices(&self) -> Result<Vec<YoDevice>, YoError> {
        let devices = self.with(|c| {
            c.own_devices().map(|devices| {
                let named = |d: yo_core::OwnDevice| {
                    let name = c.device_name(d.number);
                    YoDevice { name, ..YoDevice::from(d) }
                };
                devices.into_iter().map(named).collect::<Vec<_>>()
            })
        })??;
        Ok(devices)
    }

    /// Removes another device of this account: it gets `Replaced` from then on and forgets what it held.
    pub fn remove_device(&self, number: u8) -> Result<(), YoError> {
        Ok(self.with(|c| c.remove_device(number))??)
    }

    /// Removes the account's device with this key (`device_key`), if it still has it: by its key, since a number is
    /// given again to another device. Whether one went.
    pub fn remove_device_by_key(&self, key: String) -> Result<bool, YoError> {
        let Some(key) = yo_core::own_device::device_key_of(&key) else { return Ok(false) };
        Ok(self.with(|c| c.remove_device_by_key(&key))??)
    }

    /// Fetches, verifies and opens media without the client. The app stores it, then acknowledges it (`ack_media`).
    pub fn fetch_media(&self, media: YoMedia) -> Result<Option<Vec<u8>>, YoError> {
        Ok(yo_core::media::fetch_open(self.transport.as_ref(), &media.try_into()?)?)
    }

    /// Acknowledges a blob only after its decrypted file is durably stored. Again after a lost answer: counted once.
    pub fn ack_media(&self, id: Vec<u8>) -> Result<(), YoError> {
        let id = id.try_into().map_err(|_| protocol("blob id"))?;
        Ok(yo_core::media::ack_once(self.transport.as_ref(), &self.ack_key, &id)?)
    }

    pub fn groups(&self) -> Result<Vec<GroupView>, YoError> {
        self.look(|c| c.groups())
    }

    /// The most members a group may have here, this account among them (Oy spec 3.4): 20 until `set_group_size`.
    pub fn group_size(&self) -> Result<u32, YoError> {
        self.look(|c| c.group_size() as u32)
    }

    /// The hub's limit as the app read it (`hub_group_size`), before a group is made or grows.
    pub fn set_group_size(&self, size: u32) -> Result<(), YoError> {
        self.with(|c| c.set_group_size(size as usize))
    }

    /// Whether a group's messages go once for several accounts (`set_group_send`, Oy spec 3.4).
    pub fn group_send(&self) -> Result<bool, YoError> {
        self.look(|c| c.group_send())
    }

    /// Whether the hub takes one message for several accounts of a group (`hub_group_send`), saved in the state so an
    /// extension or an offline start has it too.
    pub fn set_group_send(&self, on: bool) -> Result<(), YoError> {
        Ok(self.with(|c| c.set_group_send(on))??)
    }

    /// Whether a group of `members` reaches some only later: more of them than the hub lets a stranger write to at once
    /// (Oy spec 4.1, 20, then one more about every hour) never answered this account. For the sheet that makes it.
    pub fn group_waits(&self, members: Vec<String>) -> Result<bool, YoError> {
        self.look(|c| c.strangers(&members) > yo_core::group_size::NEW_RECIPIENTS)
    }

    /// Makes a group of this account and `members` (with it at most `group_size`) and tells them: its id and what the
    /// inbox brought.
    pub fn create_group(&self, name: String, members: Vec<String>) -> Result<CreatedGroup, YoError> {
        self.ask_first()?;
        let (id, received) = shared::create_group(self, &name, &members)?;
        Ok(CreatedGroup { id, events: self.hand_after(received) })
    }

    pub fn rename_group(&self, group: String, name: String) -> Result<Vec<YoEvent>, YoError> {
        Ok(self.hand_after(self.with(|c| c.rename_group(&group, &name))??))
    }

    pub fn add_to_group(&self, group: String, users: Vec<String>) -> Result<Vec<YoEvent>, YoError> {
        Ok(self.hand_after(self.with(|c| c.add_to_group(&group, &users))??))
    }

    pub fn remove_from_group(&self, group: String, users: Vec<String>) -> Result<Vec<YoEvent>, YoError> {
        Ok(self.hand_after(self.with(|c| c.remove_from_group(&group, &users))??))
    }

    /// Whether someone else is in `group`, asked right before leaving it. One that looks empty here is read again
    /// first (the inbox: whoever joined meanwhile said so to its members); no answer is an error, never "empty". The
    /// hub decides in the end: it ends a group only as its last member knew it, one someone joined goes on without
    /// this account.
    pub fn leaving_group(&self, group: String) -> Result<LeavingGroup, YoError> {
        let how = || -> Result<GroupLeaving, YoError> {
            let me = self.user_id();
            Ok(match self.groups()?.into_iter().find(|g| g.id == group) {
                Some(g) if g.left => GroupLeaving::Gone,
                Some(g) if g.members.iter().all(|m| *m == me) => GroupLeaving::Alone,
                Some(_) => GroupLeaving::Others,
                None => GroupLeaving::Gone,
            })
        };
        match how()? {
            GroupLeaving::Alone => {
                let came = self.sync_with(0, false, false)?;
                let how = how()?;
                Ok(LeavingGroup { how, events: self.hand_after(came) })
            }
            how => Ok(LeavingGroup { how, events: Vec::new() }),
        }
    }

    pub fn leave_group(&self, group: String) -> Result<Vec<YoEvent>, YoError> {
        Ok(self.hand_after(self.with(|c| c.leave_group(&group))??))
    }
}

#[cfg(feature = "test-support")]
pub use patience::{patience_for_tests, patience_of_the_apps};

#[cfg(feature = "test-support")]
impl YoClient {
    /// For tests: the core client itself, as a step that may write (the turn taken, the state caught up).
    pub fn core_for_tests<T>(&self, f: impl FnOnce(&mut Client) -> T) -> T {
        self.with(f).expect("the client is open")
    }
}

/// Why a user is reported.
#[derive(uniffi::Enum)]
pub enum ReportReason {
    Spam,
    Abuse,
    Other,
}
