//! The commands, on a client that is either this process's or a listener's (`Context::listening`).

use crate::{jpeg, Failure};
use serde_json::{json, Value};
use std::sync::{Mutex, MutexGuard, PoisonError};
use yo_core::adding::{self, NotAdded};
use yo_core::connect::ConnectRequest;
use yo_core::content::{CONNECT, CONNECTED, CONNECT_DECLINED, CONNECT_ENDED, CONNECT_REFUSED};
use yo_core::media::{self, Media};
use yo_core::once::Became;
use yo_core::shared::{self, Locked, Target, GROUP_PREFIX as GROUP};
use yo_core::{Client, Connections, Content, Event, OutboxEntry, OutboxReason};

/// The largest photo read for `send --photo`, as a reply picture may be.
const MAX_PHOTO: usize = 512 * 1024;

// What a command says when things are as asked already (`once::already_so`).
pub const NO_FRIEND: &str = "no such friend";
pub const NOT_CONNECTED: &str = "not connected";
pub const LINK_GONE: &str = "this link expired or was used: start again on the new device";
pub const LINK_USED: &str = "this link was already used: start again on the new device";

/// A hub that keeps vaults only takes a device out with a new vault key, which a device outside the vault cannot make.
const OUTSIDE_VAULT: &str = "this device isn't in your account's vault yet: open Yo on your other device, then try \
    again. No other device left: yo signout, then yo signin --recovery-key";

pub fn no_device(number: u8) -> String {
    format!("no device {number}; see yo devices")
}

pub struct Context<'a> {
    pub client: &'a Mutex<Client>,
    pub config: &'a crate::Config,
    pub listening: bool,
    /// The command's id (`once`).
    pub id: Option<&'a str>,
    /// Events a command received on the way: a listener prints them as it prints its own.
    pub emit: &'a (dyn Fn(Vec<Event>) + Sync),
}

impl Context<'_> {
    pub fn client(&self) -> MutexGuard<'_, Client> {
        self.client.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
    }
}

/// The core's steps that give the client back while a request travels: a listener goes on receiving.
impl Locked for Context<'_> {
    type Content = yo_core::Content;
    type Error = Failure;

    fn step<T>(&self, step: impl FnOnce(&mut Client) -> T) -> Result<T, Failure> {
        Ok(step(&mut self.client()))
    }
}

/// The same, keeping the core's own error: a send tells by it what waits from what failed.
struct Sending<'a>(&'a Context<'a>);

impl Locked for Sending<'_> {
    type Content = yo_core::Content;
    type Error = yo_core::Error;

    fn step<T>(&self, step: impl FnOnce(&mut Client) -> T) -> yo_core::Result<T> {
        let mut client = self.0.client();
        if self.0.id.is_some_and(|id| client.command(id).is_some()) {
            crate::once::die_at("the hub has it");
        }
        Ok(client.for_command(self.0.id, step))
    }
}

type Outcome = Result<Value, Failure>;

/// A command on the account, here or in the listener. A storage change it made (a friend through a Yo or a yes, the
/// requests switch, a group, a service) goes to the hub right after it, quietly (one that cannot go now goes with the
/// next command or sync): else the account's other and new devices never saw it (found with a watch: "No friends
/// yet" in an account the CLI made).
pub fn run(context: &Context, command: &[String]) -> Outcome {
    let outcome = match takes_along(command) {
        true => known(context, NOTHING_SENT).and_then(|()| run_command(context, command)),
        false => run_command(context, command),
    };
    if outcome.as_ref().is_err_and(|failure| failure.code == crate::GONE) {
        note_replaced(context.config);
    }
    match &outcome {
        Ok(_) => {
            let mut client = context.client();
            if client.storage_saved_at().is_none() {
                name_friends(&mut client);
                let _ = client.write_storage();
            }
            drop(client);
            stateless_hint(context);
        }
        Err(failure) if failure.code == crate::GONE && context.client().removed_as_inactive() => {
            return Err(Failure {
                code: failure.code,
                error: crate::REMOVED_INACTIVE.into(),
                retryable: failure.retryable,
            });
        }
        Err(_) => {}
    }
    outcome
}

/// Whoever the core made a friend by itself (a request said yes to, someone written to) is in the account's storage
/// without a name, and the account's other devices show an id: they get the name known here, as one added has it. The
/// apps do the same from their lists. Whether any got one.
fn name_friends(client: &mut Client) -> bool {
    let nameless: Vec<_> = client.friends().into_iter().filter(|f| f.name.is_none()).collect();
    let mut any = false;
    for friend in nameless {
        let handles = client.contact_info(&friend.user).map(|c| c.handles).unwrap_or_default();
        let name = handles.into_iter().rev().find(|name| oyip::net::handle::check_username_form(name).is_ok());
        if name.is_some() {
            // One the storage does not take stops nothing: the command is done.
            any |= client.set_friend(&friend.user, name, friend.color).is_ok();
        }
    }
    any
}

/// There once the hub said that this device was replaced, to a command or a listener: a Yo sent sealed is taken all the
/// same, and dropped by who gets it. The hub is asked before the next one (`known`).
pub const REPLACED: &str = "replaced";

const MAYBE_ARRIVED: &str = "this device was replaced: this may not have arrived";

/// The hub does not know who sent what it took for them: their app may still show this one.
fn maybe_arrived(failure: Failure) -> Failure {
    Failure { error: MAYBE_ARRIVED.into(), ..failure }
}

pub fn note_replaced(config: &crate::Config) {
    let _ = crate::account::write_file(config, REPLACED, b"1");
}

const NOTHING_SENT: &str =
    "this device may have been replaced, and the hub gave no clear answer: nothing was sent, try again later";

/// For one that is in the outbox already: sent anew, it would arrive twice.
const NOT_SENT_YET: &str = "this device may have been replaced, and the hub gave no clear answer: not sent yet. \
     It waits here and goes once the hub knows this device; do not send it again";

/// Whether a command sends something, or takes along what waits.
fn takes_along(command: &[String]) -> bool {
    let words: Vec<&str> = command.iter().map(String::as_str).collect();
    match words.as_slice() {
        ["groups", "list"] => false,
        ["groups", _, ..] | ["requests", "accept", ..] | ["add" | "sync" | "disconnect" | "unblock", ..] => true,
        _ => crate::once::needs_id(command),
    }
}

/// With `REPLACED` noted, whether the hub says that this device is the account's: only that ends the note. Without the
/// note nothing is asked.
pub fn noted_asked(client: &Mutex<Client>, config: &crate::Config) -> yo_core::Result<()> {
    if crate::account::read_file(config, REPLACED).is_none() {
        return Ok(());
    }
    client.lock().unwrap_or_else(PoisonError::into_inner).own_devices()?;
    let _ = std::fs::remove_file(config.state.join(REPLACED));
    Ok(())
}

/// Before anything goes: no clear answer holds it back too, and says `unclear`.
fn known(context: &Context, unclear: &str) -> Result<(), Failure> {
    noted_asked(context.client, context.config).map_err(|error| match crate::gone(&error) {
        true => error.into(),
        false => Failure { error: unclear.into(), retryable: unclear == NOTHING_SENT, ..Failure::from(error) },
    })
}

/// Asks the hub whether this device is still the account's: an error only if it says no. Never asked with every send.
fn still_here(context: &Context) -> Result<(), Failure> {
    let asked = context.client().own_devices();
    match asked {
        Err(error) if crate::gone(&error) => Err(error.into()),
        _ => Ok(()),
    }
}

/// Friends past which a normal account is told, once, of `--stateless`.
pub const STATELESS_HINT_FRIENDS: usize = 1_000;

/// Once a normal account has about a thousand friends: a hint, once (a file of the directory remembers it).
fn stateless_hint(context: &Context) {
    const SHOWN: &str = "stateless-hint";
    let client = context.client();
    let shown = || crate::account::read_file(context.config, SHOWN).is_some();
    if !hint_due(client.is_stateless(), || client.friend_count(), shown) {
        return;
    }
    drop(client);
    eprintln!("{STATELESS_HINT}");
    let _ = crate::account::write_file(context.config, SHOWN, b"1");
}

const STATELESS_HINT: &str = "yo: this account has 1,000+ friends. A bot that answers many people runs better \
                              stateless (no friend list): yo stateless on";

/// Whether the hint is due: a normal account past the mark, not told yet. Cheapest question first.
fn hint_due(stateless: bool, friends: impl FnOnce() -> usize, shown: impl FnOnce() -> bool) -> bool {
    !stateless && friends() >= STATELESS_HINT_FRIENDS && !shown()
}

#[cfg(test)]
mod hint {
    #[test]
    fn the_hint_is_due_past_a_thousand_friends_once_and_never_stateless() {
        let due = |stateless, friends, shown| super::hint_due(stateless, || friends, || shown);
        assert!(due(false, 1_000, false));
        assert!(!due(false, 999, false));
        assert!(!due(false, 5_000, true), "once");
        assert!(!due(true, 5_000, false), "stateless");
    }
}

fn run_command(context: &Context, command: &[String]) -> Outcome {
    let mut args: Vec<&str> = command.iter().map(String::as_str).collect();
    // A group's id as `yo groups` shows it ("group:ab12"), or alone.
    if let ["groups", "rename" | "add" | "remove" | "leave" | "accept", id, ..] = args.as_mut_slice() {
        *id = id.strip_prefix(GROUP).unwrap_or(id);
    }
    // A recovery key saved here before the vault goes with any command once the vault holds (issue #20; at opening
    // too, `account::open`): a vault made while the listener runs.
    if context.client().has_vault() {
        crate::account::forget_recovery(context.config)?;
    }
    match args.as_slice() {
        ["recovery"] | ["recovery", "show"] => {
            let key =
                crate::account::read_file(context.config, "recovery").map(|k| String::from_utf8_lossy(&k).into_owned());
            key.map(|k| json!({ "recovery_key": k })).ok_or_else(|| {
                Failure::new(
                    "no Recovery Key saved here (with a vault it is shown only once): \
                     yo recovery rotate makes a new one",
                )
            })
        }
        ["whoami"] => whoami(context, false),
        ["status"] => whoami(context, true),
        ["friends"] => Ok(friends(&context.client())),
        ["contacts"] => Ok(contacts(&context.client())),
        ["whois", name] if own(context, name) => {
            let me = whoami(context, false)?;
            Ok(json!({ "user": me["user"], "username": me["username"], "bot": me["bot"] }))
        }
        ["whois", name] => {
            whois(context, name).map(|(user, username, bot)| json!({ "user": user, "username": username, "bot": bot }))
        }
        ["add", name] => add(context, name),
        ["send", to, rest @ ..] => send(context, to, rest),
        ["requests"] => Ok(json!({ "requests_open": context.client().requests_open() })),
        ["requests", switch @ ("on" | "off")] => {
            let open = *switch == "on";
            context.client().set_requests_open(open)?;
            Ok(json!({ "requests_open": open }))
        }
        ["groups"] | ["groups", "list"] => {
            fetch_stored_groups(context);
            Ok(groups(&context.client()))
        }
        ["groups", "create", name, members @ ..] if !members.is_empty() => {
            let members = users(context, members)?;
            let waits = context.client().strangers(&members) > yo_core::group_size::NEW_RECIPIENTS;
            let (id, events) = growing(context, || {
                let mut client = context.client();
                client.for_command(context.id, |c| c.create_group(name, &members))
            })?;
            (context.emit)(events);
            let mut made = json!({ "group": id });
            if waits {
                made["note"] =
                    json!("Some members never answered you: 20 get the group now, the others about one an hour.");
            }
            Ok(made)
        }
        ["groups", "leave", id] => done(context, |c| c.leave_group(id)),
        ["groups", "accept", id] => done(context, |c| c.accept_group(id)),
        ["groups", "rename", id, name] => done(context, |c| c.rename_group(id, name)),
        ["groups", "add", id, members @ ..] if !members.is_empty() => {
            let asked: Vec<&str> = members.iter().map(|name| name.trim_start_matches('@')).collect();
            add_members(context, id, &asked, &users(context, members)?)
        }
        ["groups", "remove", id, members @ ..] if !members.is_empty() => {
            let members = users(context, members)?;
            done(context, |c| c.remove_from_group(id, &members))
        }
        ["sync", rest @ ..] if !context.listening => sync(context, rest),
        ["sync", ..] => Err(Failure::new("yo listen is running: read its events instead")),
        // By `yo sync` itself, after it printed that Yos are missing.
        ["missed-said"] => {
            say_missed(context.client, || true);
            Ok(json!({ "done": true }))
        }
        ["ack"] => {
            context.client().acknowledge_only(|_| true);
            Ok(json!({ "acked": true }))
        }
        ["echo-probe", user, token] => {
            let token = oyip::unb64(token).ok().and_then(|t| t.try_into().ok());
            let token = token.ok_or_else(|| Failure::usage("usage: yo echo-probe USER TOKEN (32 bytes)"))?;
            done(context, |c| c.echo_probe(user, token))
        }
        [word @ ("connect" | "decline"), service, code] => {
            let code = oyip::unb64(code).ok().and_then(|c| c.try_into().ok());
            let code = code.ok_or_else(|| {
                Failure::usage("usage: yo services connect|decline SERVICE CODE (the code from its link)")
            })?;
            done(context, |c| match *word {
                "connect" => c.connect_service(service, code),
                _ => c.decline_service(service, code),
            })
        }
        ["connections"] => Ok(connections(&context.client())),
        ["disconnect", service] => {
            let user = context
                .client()
                .connections()
                .into_iter()
                .find(|c| c.user == *service || c.name.eq_ignore_ascii_case(service));
            let user = user.ok_or_else(|| Failure::new(NOT_CONNECTED))?.user;
            done(context, |c| c.disconnect_service(&user))
        }
        ["service-answer", user, kind, code] => {
            let kind = match *kind {
                "connected" => CONNECTED,
                "refused" => CONNECT_REFUSED,
                "ended" => CONNECT_ENDED,
                _ => return Err(Failure::usage("usage: yo services answer USER connected|refused|ended CODE")),
            };
            let code = oyip::unb64(code).ok().and_then(|c| c.try_into().ok());
            let code = code.ok_or_else(|| Failure::usage("services answer: CODE must be 32 bytes"))?;
            done(context, |c| c.answer_connection(user, kind, code))
        }
        ["stateless"] => Ok(json!({ "stateless": context.client().is_stateless() })),
        ["stateless", "on"] => {
            context.client().set_stateless()?;
            Ok(json!({ "stateless": true }))
        }
        ["bot", switch @ ("on" | "off")] => {
            context.client().set_bot(*switch == "on").map_err(|e| match e {
                yo_core::Error::Refused(409) => Failure::new("a bot can't become a person"),
                other => other.into(),
            })?;
            Ok(json!({ "bot": *switch == "on" }))
        }
        ["friends-view"] => {
            fetch_stored_groups(context);
            Ok(view(&context.client()))
        }
        ["remove", name] => {
            let user = friend_user(&context.client(), name).ok_or_else(|| Failure::new(NO_FRIEND))?;
            let mut client = context.client();
            client.remove_friend(&user)?;
            client.write_storage()?;
            removed(context.config, &user, true);
            Ok(json!({ "removed": true, "user": user }))
        }
        ["requests", "list"] => Ok(requests(&context.client(), &removed_users(context.config))),
        ["requests", "accept", name] => {
            let events = context.client().accept(name.trim_start_matches('@'))?;
            (context.emit)(events);
            Ok(json!({ "accepted": true }))
        }
        ["requests", "decline", name] => {
            context.client().decline(name.trim_start_matches('@'))?;
            Ok(json!({ "declined": true }))
        }
        [word @ ("block" | "unblock"), name] | ["requests", word @ "block", name] => {
            let blocked = *word == "block";
            let mut client = context.client();
            client.set_blocked(name.trim_start_matches('@'), blocked)?;
            let _ = client.write_storage();
            Ok(json!({ "blocked": blocked }))
        }
        ["devices"] | ["devices", "list"] => {
            let mut client = context.client();
            let this = client.device_number();
            let devices = client.own_devices()?;
            let list: Vec<Value> = devices
                .into_iter()
                .map(|d| {
                    json!({
                        "number": d.number, "this": d.number == this, "created_at": d.created_at, "last_seen_at": d.last_seen_at,
                        "app": String::from_utf8_lossy(d.app.as_slice()), "name": client.device_name(d.number),
                    })
                })
                .collect();
            Ok(json!(list))
        }
        ["devices", "remove", number] => {
            let number: u8 = number.parse().map_err(|_| Failure::usage("usage: yo devices remove N"))?;
            let mut client = context.client();
            let mut removed = client.remove_device(number);
            let outside = |client: &Client, removed: &Result<(), yo_core::Error>| {
                matches!(removed, Err(yo_core::Error::Refused(409))) && !client.has_vault()
            };
            if outside(&client, &removed) {
                // Let in by the other device since, or asks it to now.
                client.vault_sync()?;
                if client.has_vault() {
                    removed = client.remove_device(number);
                }
            }
            removed.map_err(|e| match e {
                yo_core::Error::Refused(404) => Failure::new(no_device(number)),
                yo_core::Error::Refused(409) if !client.has_vault() => Failure::new(OUTSIDE_VAULT),
                other => other.into(),
            })?;
            Ok(json!({ "removed": number }))
        }
        ["recovery", "rotate"] => rotate_recovery(context),
        ["vault"] => {
            if context.client().has_vault() {
                crate::account::forget_recovery(context.config)?;
            }
            Ok(vault_status(&context.client()))
        }
        ["vault", "migrate"] => {
            let recovery =
                crate::account::read_file(context.config, "recovery").map(|k| String::from_utf8_lossy(&k).into_owned());
            // A computer keeps no synced keychain: the keychain door's secret has no home here, so without the recovery
            // key's door the vault would open on this device alone (and the backup of before goes with the migration).
            if recovery.is_none() && !context.client().has_vault() {
                return Err(Failure::usage(
                    "no Recovery Key saved here: yo recovery rotate first (yo vault sync if another device made the vault)",
                ));
            }
            // The hub's mode (issue #20): the dry run keeps the backup of before, the old path off lets it go.
            if let Some(enforce) = crate::account::vault_mode(context.config) {
                context.client().set_vault_enforced(enforce)?;
            }
            let migrated = context.client().migrate_to_vault(recovery.as_deref())?;
            // Nothing to save the keychain door's secret into here: done with it at once.
            if matches!(migrated, yo_core::vault::Migrated::Made { .. }) {
                context.client().keychain_door_saved()?;
            }
            if context.client().has_vault() {
                crate::account::forget_recovery(context.config)?;
            }
            let mut out = vault_status(&context.client());
            out["migrated"] = json!(format!("{migrated:?}").split(' ').next().unwrap_or("").to_owned());
            Ok(out)
        }
        ["vault", "sync"] => {
            context.client().vault_sync()?;
            if context.client().has_vault() {
                crate::account::forget_recovery(context.config)?;
            }
            Ok(vault_status(&context.client()))
        }
        ["safety", name] => {
            let user = whois(context, name)?.0;
            let mut client = context.client();
            // Its identity looked up again first, as the other side does: both show the same number (Oy spec 2.3).
            client.refresh_contact_identity(&user)?;
            Ok(json!({ "user": user, "safety_number": client.safety_number(&user)? }))
        }
        ["link-approve", text] => {
            let offer = yo_core::link::offer(text).map_err(|_| Failure::usage("not a Yo link"))?;
            // The new device reads the friends as it signs in: those of before get their names first.
            let mut client = context.client();
            if name_friends(&mut client) {
                let _ = client.write_storage();
            }
            client.link_approve(&offer).map_err(|e| match e {
                yo_core::Error::Refused(404) => Failure::new(LINK_GONE),
                yo_core::Error::Refused(409) => Failure::new(LINK_USED),
                other => other.into(),
            })?;
            Ok(json!({ "linked": true }))
        }
        ["probe", rest @ ..] => {
            let timeout_ms = match rest {
                [] => 10_000,
                ["--timeout-ms", ms] => ms.parse().map_err(|_| Failure::usage("--timeout-ms: not a number"))?,
                _ => return Err(Failure::usage("usage: yo probe [--timeout-ms N]")),
            };
            let ms = context.client().round_trip_probe("PING", timeout_ms)?;
            Ok(json!({ "ms": ms }))
        }
        _ => Err(Failure::usage(crate::wrong_usage(args.first().copied().unwrap_or("")))),
    }
}

/// An operation that gives events and nothing else.
fn done(context: &Context, f: impl FnOnce(&mut Client) -> yo_core::Result<Vec<Event>>) -> Outcome {
    let events = context.client().for_command(context.id, f)?;
    (context.emit)(events);
    Ok(json!({ "done": true }))
}

pub fn whoami(context: &Context, status: bool) -> Outcome {
    let client = context.client();
    let mut out = json!({
        "user": client.user_id(),
        "username": client.username(),
        "device": client.device_id(),
        "device_number": client.device_number(),
        "device_id": yo_core::state::hex(&client.device_id()),
        "bot": client.is_bot(),
        "stateless": client.is_stateless(),
        "hub": context.config.hub,
    });
    if status {
        out["listening"] = json!(context.listening);
        // Counted, not listed: svc-host asks every minute, and a bot has thousands.
        out["contacts"] = json!(client.contact_count());
        out["friends"] = json!(client.friend_count());
        // The storage's groups not fetched yet count too (Oy 0.7.0 fetches a group when it is used).
        out["groups"] = json!(client.groups().iter().filter(|g| !g.left).count() + client.stored_groups().len());
        out["waiting"] = json!(client.waiting());
        out["dropped"] = json!(client.dropped());
    }
    Ok(out)
}

fn friends(client: &Client) -> Value {
    let contacts = client.contacts();
    let handles = |user: &str| contacts.iter().find(|c| c.user == user).map(|c| c.handles.clone()).unwrap_or_default();
    let list: Vec<Value> = client
        .friends()
        .into_iter()
        .map(|f| json!({ "user": f.user, "name": f.name, "handles": handles(&f.user), "blocked": f.blocked }))
        .collect();
    json!(list)
}

/// The friend for a name, handle or user id.
fn friend_user(client: &Client, name: &str) -> Option<String> {
    let name = name.trim_start_matches('@');
    let contacts = client.contacts();
    client.friends().into_iter().map(|f| f.user).find(|user| {
        user == name
            || contacts.iter().any(|c| {
                c.user == *user
                    && (c.handles.iter().any(|h| h.eq_ignore_ascii_case(name))
                        || c.name.as_deref().is_some_and(|n| n.eq_ignore_ascii_case(name)))
            })
            || client
                .friends()
                .iter()
                .any(|f| f.user == *user && f.name.as_deref().is_some_and(|n| n.eq_ignore_ascii_case(name)))
    })
}

/// What a person sees of a contact: its handle, else its name, else a short id.
fn shown(contact: Option<&yo_core::ContactInfo>, name: Option<&str>, user: &str) -> String {
    contact
        .and_then(|c| c.handles.first().cloned().or_else(|| c.name.clone()))
        .or_else(|| name.map(str::to_owned))
        .unwrap_or_else(|| user.chars().take(8).collect())
}

/// Friends and groups for a person (the TUI's bars, `yo friends` on a terminal): target, name, kind, flags.
fn view(client: &Client) -> Value {
    let contacts = client.contacts();
    let mut list: Vec<Value> = client
        .friends()
        .into_iter()
        .map(|f| {
            let contact = contacts.iter().find(|c| c.user == f.user);
            let username = contact
                .into_iter()
                .flat_map(|c| &c.handles)
                .chain(f.name.iter())
                .find(|name| oyip::net::handle::check_username_form(name).is_ok());
            json!({
                "kind": "friend", "target": f.user, "user": f.user,
                "color": f.color, "username": username,
                "name": shown(contact, f.name.as_deref(), &f.user),
                "bot": client.known_bot(&f.user), "blocked": f.blocked || contact.is_some_and(|c| c.blocked),
                "gone": contact.is_some_and(|c| c.gone),
            })
        })
        .collect();
    list.extend(client.groups().into_iter().filter(|g| !g.left).map(|g| {
        json!({
            "kind": "group", "target": format!("{GROUP}{}", g.id), "name": g.name, "members": g.members.len(),
            "accepted": g.accepted, "color": null, "bot": false, "blocked": false, "gone": false,
        })
    }));
    json!(list)
}

/// Friends removed here (`removed`, one user id a line), as the app keeps them: no request row for them.
fn removed_users(config: &crate::Config) -> Vec<String> {
    let text = crate::account::read_file(config, "removed").unwrap_or_default();
    String::from_utf8_lossy(&text).lines().map(str::to_owned).collect()
}

fn removed(config: &crate::Config, user: &str, on: bool) {
    let mut users = removed_users(config);
    users.retain(|u| u != user);
    if on {
        users.push(user.to_owned());
    }
    let _ = crate::account::write_file(config, "removed", users.join("\n").as_bytes());
}

/// Requests from strangers (spec 3.3): chats not said yes to, from someone not on the friend list.
fn requests(client: &Client, removed: &[String]) -> Value {
    let friends: Vec<String> = client.friends().into_iter().map(|f| f.user).collect();
    let list: Vec<Value> = client
        .contacts()
        .into_iter()
        .filter(|c| {
            client.has_direct_chat(&c.user)
                && !c.accepted
                && !c.blocked
                && !c.gone
                && !removed.contains(&c.user)
                && !friends.contains(&c.user)
        })
        .map(|c| json!({ "user": c.user, "name": shown(Some(&c), None, &c.user), "bot": c.bot }))
        .collect();
    json!({ "requests_open": client.requests_open(), "requests": list })
}

/// A new recovery key. With the vault (Oy spec 2.6): its door replaces the one before, and the key is shown this once
/// and kept nowhere, not here either (issue #20). Before the vault (spec 2.4): the backup made anew under it (the
/// account's key in it, as the apps seal it), the key kept in the directory (`recovery`, 0600) for the vault's
/// migration and `yo recovery show`. The key before stops working.
pub fn rotate_recovery(context: &Context) -> Outcome {
    use base64::prelude::{Engine, BASE64_STANDARD};
    if context.client().has_vault() {
        let code = context.client().new_recovery_key()?;
        crate::account::forget_recovery(context.config)?;
        return Ok(json!({ "recovery_key": code, "shown_once": true }));
    }
    let code = yo_core::backup::new_recovery_key();
    let mut client = context.client();
    let user_id = yo_core::state::unhex(client.user_id()).unwrap_or_default();
    let sealed = json!({
        "account": {
            "username": client.username(), "userID": BASE64_STANDARD.encode(user_id),
            "accountKey": BASE64_STANDARD.encode(client.account_secret()), "byPasskey": false, "byCode": true,
            "codeAuth": true, "passkeyAuth": false, "backupVersion": 3,
        },
        "code": code.to_string(),
    });
    let k = yo_core::backup::new_k();
    let record = yo_core::backup::make(&k, sealed.to_string().as_bytes(), &code, yo_core::backup::PasskeyDoor::None)?;
    client.put_backup(&record)?;
    drop(client);
    crate::account::write_file(context.config, "recovery", code.to_string().as_bytes())?;
    Ok(json!({ "recovery_key": code.to_string() }))
}

/// The account's vault as this device holds it (Oy spec 2.6): its doors and the backup status.
fn vault_status(client: &Client) -> Value {
    let doors: Vec<Value> = client
        .vault_doors()
        .iter()
        .map(|d| json!({ "kind": d.kind, "created_ms": d.created_ms, "confirmed": d.confirmed }))
        .collect();
    json!({ "vault": client.has_vault(), "doors": doors, "status": format!("{:?}", client.backup_status(false)) })
}

fn connections(client: &Client) -> Value {
    let list: Vec<Value> = client
        .connections()
        .into_iter()
        .map(|c| {
            json!({
                "user": c.user, "name": c.name, "connected": c.connected, "waiting": c.waiting, "refused": c.refused,
                "ending": c.ending,
            })
        })
        .collect();
    json!(list)
}

fn contacts(client: &Client) -> Value {
    let list: Vec<Value> = client
        .contacts()
        .into_iter()
        .map(|c| json!({ "user": c.user, "handles": c.handles, "name": c.name, "blocked": c.blocked, "gone": c.gone, "bot": c.bot }))
        .collect();
    json!(list)
}

/// The groups the account's storage has and this device has not fetched yet (a new device: Oy 0.7.0 fetches a group
/// when it is used, spec 4.3), fetched before a list shows them; one that cannot be fetched now stays for the next.
fn fetch_stored_groups(context: &Context) {
    let ids = context.client().stored_groups();
    for id in ids {
        let fetched = context.client().fetch_stored_group(&id);
        match fetched {
            Ok(events) => (context.emit)(events),
            // No hub now: the list as this device has it, not a wait per group.
            Err(yo_core::Error::Network(_) | yo_core::Error::Limited(_)) => return,
            Err(_) => {}
        }
    }
}

/// A group made or grown: past the limit known here, or refused by the hub (its limit may be the lower one), the hub is
/// asked for its own (Oy spec 3.4), then once more by it.
fn growing<T>(context: &Context, change: impl Fn() -> yo_core::Result<T>) -> Result<T, Failure> {
    let first = change();
    if !matches!(first, Err(yo_core::Error::GroupFull(_) | yo_core::Error::Refused(400))) {
        return Ok(first?);
    }
    let known = context.client().group_size();
    match crate::account::group_size(context.config) {
        Some(size) if size != known => {
            context.client().set_group_size(size);
            Ok(change()?)
        }
        _ => Ok(first?),
    }
}

/// `users`, named `names`, into a group: whoever can go in, and of the others why not. Nobody at all: an error.
fn add_members(context: &Context, id: &str, names: &[&str], users: &[String]) -> Outcome {
    if context.client().stored_groups().iter().any(|stored| stored == id) {
        let events = shared::fetch_stored_group(context, id)?;
        (context.emit)(events);
    }
    // More than fit by the limit known here: the hub's own first, so they go in one change.
    let (now, known) = {
        let client = context.client();
        (client.groups().iter().find(|g| g.id == id).map_or(0, |g| g.members.len()), client.group_size())
    };
    if now + users.len() > known {
        if let Some(size) = crate::account::group_size(context.config) {
            context.client().set_group_size(size);
        }
    }
    let done = growing(context, || adding::add_each(&Sending(context), id, users))?;
    (context.emit)(done.events);
    // As it was typed; a user id (the TUI's) by its name, if that is known.
    let name = |user: &String| {
        let at = users.iter().position(|u| u.eq_ignore_ascii_case(user));
        let typed = at.and_then(|at| names.get(at)).filter(|name| !name.eq_ignore_ascii_case(user));
        let known = || context.client().contact_info(user).and_then(|c| c.handles.into_iter().next());
        typed.map(|name| (*name).to_owned()).or_else(known).unwrap_or_else(|| user.clone())
    };
    let left_out: Vec<(String, String, NotAdded)> =
        done.left_out.iter().map(|(user, why)| (user.clone(), name(user), *why)).collect();
    let note = not_added(&left_out, context.client().group_size());
    if done.added.is_empty() && !left_out.is_empty() {
        return Err(Failure::new(format!("not added: {note}")));
    }
    let mut out = json!({ "done": true, "added": done.added });
    if !left_out.is_empty() {
        out["not_added"] = left_out
            .iter()
            .map(|(user, name, why)| json!({ "user": user, "name": name, "reason": not_added_word(*why) }))
            .collect();
        out["note"] = json!(format!("Not added: {note}"));
    }
    Ok(out)
}

fn not_added_word(why: NotAdded) -> &'static str {
    match why {
        NotAdded::Full => "group_full",
        NotAdded::Blocked => "blocked",
        NotAdded::Outdated => "outdated",
        NotAdded::Failed => "failed",
    }
}

/// Who was not added, by reason: "MIA (blocked), LEO, ZOE (a group has 20 members at most)".
fn not_added(left_out: &[(String, String, NotAdded)], size: usize) -> String {
    [NotAdded::Full, NotAdded::Blocked, NotAdded::Outdated, NotAdded::Failed]
        .into_iter()
        .filter_map(|why| {
            let names: Vec<&str> = left_out.iter().filter(|l| l.2 == why).map(|l| l.1.as_str()).collect();
            let said = match why {
                NotAdded::Full => format!("a group has {size} members at most"),
                NotAdded::Blocked => "blocked".into(),
                NotAdded::Outdated => "must update Yo".into(),
                NotAdded::Failed => "try again".into(),
            };
            (!names.is_empty()).then(|| format!("{} ({said})", names.join(", ")))
        })
        .collect::<Vec<_>>()
        .join(", ")
}

fn groups(client: &Client) -> Value {
    let list: Vec<Value> = client
        .groups()
        .into_iter()
        .map(|g| json!({ "id": g.id, "name": g.name, "members": g.members, "left": g.left, "accepted": g.accepted }))
        .collect();
    json!(list)
}

/// Who a name is: signed under the client, asked without it.
/// Whether a name is this account's own.
fn own(context: &Context, name: &str) -> bool {
    let name = name.trim_start_matches('@');
    context.client().username().is_some_and(|me| oyip::net::handle::same_name(me, name))
}

fn whois(context: &Context, name: &str) -> Result<(String, Option<String>, bool), Failure> {
    let lookup = context.client().whois_begin(name)?;
    let (user, username, bot) = lookup.send()?;
    context.client().note_bot(&user, bot)?;
    Ok((user, username, bot))
}

/// Members by user id: as they are, usernames looked up.
fn users(context: &Context, names: &[&str]) -> Result<Vec<String>, Failure> {
    names.iter().map(|name| shared::user_for(context, name.trim_start_matches('@'))).collect()
}

fn add(context: &Context, name: &str) -> Outcome {
    let name = name.trim_start_matches('@');
    if own(context, name) {
        return Err(Failure::usage("that's you"));
    }
    let (user, username, _) = whois(context, name)?;
    let mut client = context.client();
    client.whois_end(name, &user, username.clone())?;
    client.set_friend(&user, username.clone(), None)?;
    client.write_storage()?;
    // The chat opened and this account's key sent now (spec 3.3), as the apps' add does with its Yo: what they send
    // reads it and goes as a friend's, never as requests against the hub's limit (4.1). Not now (offline): it goes
    // with the first send.
    let mut events = client.open_chat(&user).map(|(_, events)| events).unwrap_or_default();
    events.extend(client.maintenance().unwrap_or_default());
    drop(client);
    (context.emit)(events);
    removed(context.config, &user, false);
    Ok(json!({ "user": user, "username": username }))
}

fn sync(context: &Context, args: &[&str]) -> Outcome {
    let (mut wait, mut drain_media) = (0, false);
    let mut args = args.iter();
    while let Some(arg) = args.next() {
        match *arg {
            "--wait" => {
                wait = args
                    .next()
                    .and_then(|s| s.parse().ok())
                    .ok_or_else(|| Failure::usage("--wait: seconds, e.g. --wait 30"))?
            }
            "--drain-media" => drain_media = true,
            _ => return Err(Failure::usage("usage: yo sync [--wait S] [--drain-media]")),
        }
    }
    let mut client = context.client();
    // As `listen --drain-media`: no media key kept, every received blob fetched into nothing, never opened.
    if drain_media {
        client.forget_media_keys();
    }
    let events = client.sync(wait)?;
    crate::account::mark_own_device_fetched(context.config, &client);
    crate::fetch::note(context.config);
    let mut out: Vec<Value> = events.iter().map(|e| event(e, !drain_media)).collect();
    out.extend(crate::fetch::take_requests(context.config, false));
    out.extend(client.take_probes().iter().map(|request| probe(request, None)));
    out.extend(client.take_connect_requests().into_iter().map(|request| connect(&request)));
    let _ = client.after_sync();
    client.acknowledge_only(|e| events.contains(e));
    // Noted as not said yet; `missed-said` ends that once it is out.
    if let Ok(Some(_)) = client.take_missed_begin() {
        out.push(missed());
    }
    if drain_media {
        let transport = client.transport();
        drop(client);
        for event in &events {
            if let Event::Message { content, .. } | Event::GroupMessage { content, .. } = event {
                if let Content::Photo(blob) | Content::Video { media: blob, .. } = content {
                    crate::listen::drain(transport.as_ref(), blob);
                }
            }
        }
    }
    Ok(json!(out))
}

/// Some Yos are missing at this device: the hub kept no more for it while it was off, or there was no more room here for
/// those of senders it did not name (Oy spec 3.2). Nobody knows whose.
pub fn missed() -> Value {
    json!({ "type": "missed" })
}

/// If Yos are missing, said once by `say` (whether it went out), and only then known as said, at the hub and here: a
/// process that ends before says it with the next. Not reached, the hub is told later, and nothing is said until then.
pub fn say_missed(client: &Mutex<Client>, say: impl FnOnce() -> bool) -> bool {
    let locked = || client.lock().unwrap_or_else(PoisonError::into_inner);
    let begun = locked().take_missed_begin();
    let Ok(Some(word)) = begun else { return true };
    // Without the lock: a command waits for no answer of this.
    let answer = word.send();
    if answer.as_ref().is_ok_and(|a| a.status == oyip::net::api::status::NO_CONTENT) && !say() {
        return false;
    }
    let _ = locked().take_missed_end(answer);
    true
}

/// A user connects this service with another one, or ends that.
pub fn connect((user, kind, code): &ConnectRequest) -> Value {
    let kind = match *kind {
        CONNECT => "connect",
        CONNECT_DECLINED => "decline",
        _ => "disconnect",
    };
    json!({ "type": kind, "from": user, "code": oyip::b64(code) })
}

/// A probe request for an echo service: answered with `echo-probe`. For an instance on a mesh (`claims`, the account's
/// secret) with its claim and where it came in, as a message has them: the instance there answers it, no other.
pub fn probe(request: &yo_core::ProbeRequest, claims: Option<&[u8; 32]>) -> Value {
    let mut value = json!({ "type": "probe", "from": request.user, "token": oyip::b64(&request.token) });
    if let Some(secret) = claims {
        // The prober's token is its own, as a message's time is.
        let own = u64::from_be_bytes(std::array::from_fn(|i| request.token[i]));
        value["claim"] = json!(crate::svc::claim_id(secret, &request.user, own));
        value["inbox"] = json!(request.inbox);
    }
    value
}

/// An event as JSON. A photo's or video's `media.ref` (with `refs`) is what `send --media` takes: its blob's id and
/// key, so whoever holds it can open the photo.
pub fn event(event: &Event, refs: bool) -> Value {
    let message = |user: &str, group: Option<&str>, sent_at_ms: u64, content: &Content| {
        let reply_to = group.map_or_else(|| user.to_owned(), |g| format!("{GROUP}{g}"));
        let (kind, media) = match content {
            Content::Yo => ("yo", None),
            Content::Photo(m) => ("photo", Some(media_json(content, m, refs))),
            Content::Video { media: m, .. } => ("video", Some(media_json(content, m, refs))),
            _ => ("other", None),
        };
        json!({
            "type": "message", "from": user, "group": group, "reply_to": reply_to, "sent_at_ms": sent_at_ms,
            "content": kind, "media": media,
        })
    };
    match event {
        Event::Message { user, sent_at_ms, content } => message(user, None, *sent_at_ms, content),
        Event::GroupMessage { group, user, sent_at_ms, content } => message(user, Some(group), *sent_at_ms, content),
        Event::NewChat { user } => json!({ "type": "new_chat", "user": user }),
        Event::Profile { user, name } => json!({ "type": "profile", "user": user, "name": name }),
        Event::IdentityChanged { user } => json!({ "type": "identity_changed", "user": user }),
        Event::GroupChanged { group } => json!({ "type": "group_changed", "group": group }),
        Event::DeviceAdded { user } => json!({ "type": "device_added", "user": user }),
        Event::AppChanged { user, .. } => json!({ "type": "connection_changed", "user": user }),
        Event::NotSent { user, group, sent_at_ms, content } => {
            let mut out = message(user, group.as_deref(), *sent_at_ms, content);
            let fields = out.as_object_mut().expect("an object");
            fields.remove("from");
            fields.remove("reply_to");
            fields.insert("type".into(), json!("not_sent"));
            fields.insert("user".into(), json!(user));
            out
        }
        Event::Sent { user, sent_at_ms, content } => {
            let kind = match content {
                Content::Yo => "yo",
                Content::Photo(_) => "photo",
                Content::Video { .. } => "video",
                _ => "other",
            };
            json!({ "type": "sent", "user": user, "sent_at_ms": sent_at_ms, "content": kind })
        }
    }
}

fn media_json(content: &Content, m: &Media, refs: bool) -> Value {
    let mut out = json!({ "size": m.size, "width": m.width, "height": m.height });
    if let Content::Video { duration_ms, .. } = content {
        out["duration_ms"] = json!(duration_ms);
    }
    if refs && m.key != [0; 32] {
        out["ref"] = json!(media_ref(content));
    }
    out
}

/// A photo or video as a reference: kind, length, id, key, hash, size, width, height.
fn media_ref(content: &Content) -> String {
    let (kind, duration, m) = match content {
        Content::Photo(m) => (1u8, 0u32, m),
        Content::Video { media, duration_ms } => (2, *duration_ms, media),
        _ => unreachable!("media only"),
    };
    let mut bytes = vec![kind];
    bytes.extend_from_slice(&duration.to_le_bytes());
    bytes.extend_from_slice(&m.id);
    bytes.extend_from_slice(&m.key);
    bytes.extend_from_slice(&m.sha256);
    bytes.extend_from_slice(&m.size.to_le_bytes());
    bytes.extend_from_slice(&m.width.to_le_bytes());
    bytes.extend_from_slice(&m.height.to_le_bytes());
    oyip::b64(&bytes)
}

fn content_of_ref(text: &str) -> Option<Content> {
    let b = oyip::unb64(text).ok()?;
    if b.len() != 93 {
        return None;
    }
    let media = Media {
        id: b[5..21].try_into().ok()?,
        key: b[21..53].try_into().ok()?,
        sha256: b[53..85].try_into().ok()?,
        size: u32::from_le_bytes(b[85..89].try_into().ok()?),
        width: u16::from_le_bytes(b[89..91].try_into().ok()?),
        height: u16::from_le_bytes(b[91..93].try_into().ok()?),
    };
    let duration_ms = u32::from_le_bytes(b[1..5].try_into().ok()?);
    match b[0] {
        1 => Some(Content::Photo(media)),
        2 => Some(Content::Video { media, duration_ms }),
        _ => None,
    }
}

fn read(path: &str, max: usize) -> Result<Vec<u8>, Failure> {
    use std::io::Read;
    let mut bytes = Vec::new();
    let file = std::fs::File::open(path).map_err(|e| Failure::new(format!("{path}: {e}")))?;
    file.take(max as u64 + 1).read_to_end(&mut bytes).map_err(|e| Failure::new(format!("{path}: {e}")))?;
    if bytes.is_empty() || bytes.len() > max {
        return Err(Failure::new(format!("{path}: empty or larger than {max} bytes")));
    }
    Ok(bytes)
}

/// A Yo, with a photo from a file or a received photo or video sealed anew. No video from a file: the CLI could check
/// neither its length nor take out its metadata (spec 3.2).
///
/// `AS_REQUEST`: what then waits for their key goes as a request, which names this account to the server (the person's
/// choice after `not_sent`). With a key that works it goes sealed all the same.
fn send(context: &Context, to: &str, args: &[&str]) -> Outcome {
    let (as_request, args) = as_request(args);
    let target = Target::parse(to);
    if as_request && matches!(target, Target::Group(_)) {
        return Err(Failure::usage(format!("{AS_REQUEST} is for one person: a group's Yo cannot go as a request")));
    }
    if !context.listening && matches!(target, Target::Group(_)) {
        crate::account::refresh_group_send_if_due(context.config, context.client);
    }
    let content = match args {
        [] => Content::Yo,
        ["--photo", path] => {
            let (bytes, width, height) = jpeg::clean(&read(path, MAX_PHOTO)?)
                .ok_or_else(|| Failure::new(format!("{path}: needs a JPEG, at most 1600 px a side")))?;
            Content::Photo(upload(context, to, &bytes, width, height)?)
        }
        ["--media", reference] => {
            let content = content_of_ref(reference)
                .ok_or_else(|| Failure::usage("--media: not a media reference from an event"))?;
            resend(context, to, content)?
        }
        _ => return Err(Failure::usage("usage: yo send TO [--photo JPEG | --media -] [--as-request]")),
    };
    let count = |target: &Target| waits(&context.client(), target).iter().map(|e| e.count).sum::<usize>();
    let failed = |error: yo_core::Error| match crate::gone(&error) {
        true => maybe_arrived(error.into()),
        false => error.into(),
    };
    // By user id from here on: what waits is known by it alone, and somebody new has no name here yet.
    let named = target;
    let pinned = context.client().pinned_contact(to);
    let mut target = person(context, &named).map_err(failed)?;
    let mut before = count(&target);
    let mut went = shared::send(&Sending(context), &target, content.clone());
    // A pinned contact's name whose account is gone: it may be someone else's now, asked once (as `shared::send`).
    if went.is_err() && context.client().name_left(to, pinned.as_deref()) {
        target = person(context, &named).map_err(failed)?;
        before = count(&target);
        went = shared::send(&Sending(context), &target, content);
    }
    let count = || count(&target);
    match went {
        Ok(events) => (context.emit)(events),
        // Queued, then held for their new key or their update: it waits, `sent` says for what. As an error it would be
        // sent again. Any other error stays one (`410` stops a bot).
        Err(yo_core::Error::Unconfirmed | yo_core::Error::Outdated) if count() > before => {}
        // Told in the send itself that this device is gone: what no longer waits here, the hub may have taken.
        Err(error) if crate::gone(&error) && count() <= before => return Err(maybe_arrived(error.into())),
        Err(error) => return Err(error.into()),
    }
    if as_request {
        request_waiting(context, &target)?;
        return sent_after_its_round(context, &target);
    }
    sent(context, &target)
}

/// A target with whom it names by user id: a name no contact here has is asked of the hub.
fn person(context: &Context, target: &Target) -> yo_core::Result<Target> {
    match target {
        Target::User(to) => shared::user_for(&Sending(context), to).map(Target::User),
        Target::Group(_) => Ok(target.clone()),
    }
}

/// `sent`, not while the listener's round has it: a round may take it only after `while_under_way` looked, so that is
/// asked again, for 10 s at most.
fn sent_after_its_round(context: &Context, target: &Target) -> Outcome {
    let started = std::time::Instant::now();
    loop {
        while_under_way(context, target, || started.elapsed().as_secs() < 10);
        let said = sent(context, target)?;
        if said["waiting"] != waiting_reason(OutboxReason::Sending) || started.elapsed().as_secs() >= 10 {
            return Ok(said);
        }
    }
}

/// The option that lets a Yo go as a request.
pub const AS_REQUEST: &str = "--as-request";

/// Whether the option is there, and the others.
fn as_request<'a, 'b>(args: &'b [&'a str]) -> (bool, &'b [&'a str]) {
    match args {
        [rest @ .., last] if *last == AS_REQUEST => (true, rest),
        _ => (false, args),
    }
}

/// What waits for one person goes as a request, now or with the next delivery: only a device gone for good is an error.
fn request_waiting(context: &Context, target: &Target) -> Result<(), Failure> {
    let mut client = context.client();
    let Some(user) = waits(&client, target).first().map(|e| e.user.clone()) else { return Ok(()) };
    let sent = client.send_as_request(&user);
    drop(client);
    match sent.map_err(Failure::from) {
        Ok(events) => (context.emit)(events),
        Err(failure) if failure.code == crate::GONE => {
            return Err(if waits(&context.client(), target).is_empty() { maybe_arrived(failure) } else { failure })
        }
        Err(_) => {}
    }
    Ok(())
}

/// A command whose id was saved by a run before, which gave no answer: never carried out again. What waits goes now, and
/// the answer is how it stands.
pub fn done_before(context: &Context, command: &[String], became: Became) -> Outcome {
    let mut target = Target::parse(command.get(1).map_or("", |to| to));
    let mut unnamed = None;
    let mut became = Some(became);
    if !matches!(became, Some(Became::Taken | Became::Dropped)) {
        // The listener that had it may have ended with that word.
        known(context, NOT_SENT_YET)?;
        if command[0] == "send" {
            match person(context, &target) {
                Ok(person) => target = person,
                Err(error) if crate::gone(&error) => return Err(error.into()),
                Err(error) => unnamed = Some(error),
            }
        }
        // Queued, but its process may have ended before it was let go as a request.
        let words: Vec<&str> = command.iter().map(String::as_str).collect();
        if words[0] == "send" && as_request(&words).0 {
            request_waiting(context, &target)?;
        }
        deliver_waiting(context)?;
        while_under_way(context, &target, || {
            became = context.id.and_then(|id| context.client().command(id));
            became == Some(Became::Waits)
        });
    }
    match became {
        Some(Became::Group(id)) => Ok(json!({ "group": id })),
        Some(Became::Dropped) => Err(Failure::new("refused")),
        Some(Became::Waits) if command[0] == "send" => match unnamed {
            Some(error) => Ok(waits_unnamed(&error)),
            None => sent(context, &target),
        },
        // Not known any more what became of it.
        None => Err(crate::once::unknown()),
        _ if command[0] == "send" => Ok(json!({ "sent": true })),
        _ => Ok(json!({ "done": true })),
    }
}

/// While what waits for the target is on its way with the listener's own round, and `more`: 10 s at most.
fn while_under_way(context: &Context, target: &Target, mut more: impl FnMut() -> bool) {
    let under_way = |e: &OutboxEntry| matches!(e.reason, OutboxReason::Sending | OutboxReason::Next);
    let started = std::time::Instant::now();
    while more() && waits(&context.client(), target).iter().any(under_way) && started.elapsed().as_secs() < 10 {
        std::thread::sleep(std::time::Duration::from_millis(20));
    }
}

/// The outbox once. What the hub does not take now waits on: only a device gone for good is an error.
fn deliver_waiting(context: &Context) -> Result<(), Failure> {
    let begun = context.client().deliver_begin();
    match begun.map_err(Failure::from).and_then(|deliveries| shared::deliver(context, deliveries)) {
        Ok(events) => (context.emit)(events),
        Err(failure) if failure.code == crate::GONE => return Err(failure),
        Err(_) => {}
    }
    Ok(())
}

/// What a send says: `sent` once the hub took it. What still waits for its target says `sent: false`, why, and until
/// when if the hub said (a request past the hub's limit, `429`, spec 4.1; no answer; their inbox full): it goes by
/// itself later, with the next command, a sync or the listener, and once only, so a script need not send it again. A
/// request held while its target may have added this account reads the inbox once first: their key waits there (sent
/// when they added or answered, spec 3.3), and with it what waits goes at once, as a friend's.
fn sent(context: &Context, target: &Target) -> Outcome {
    let mut waiting = waits(&context.client(), target);
    // Tried, and the hub took it neither for them nor for this account's other devices, for no reason of theirs: a
    // device removed from its account hears it only there.
    let untaken = |client: &Client| {
        let mine = client.outbox_view().into_iter().filter(|e| e.user.eq_ignore_ascii_case(client.user_id()));
        waiting.iter().cloned().chain(mine).any(|e| e.reason == OutboxReason::Next)
    };
    let ask = untaken(&context.client());
    if ask {
        still_here(context).map_err(|failure| if waiting.is_empty() { maybe_arrived(failure) } else { failure })?;
    }
    let held = |e: &OutboxEntry| e.reason == OutboxReason::RateLimited && e.request;
    if !context.listening && waiting.iter().any(held) {
        let events = context.client().maintenance();
        crate::fetch::keep_requests(context.config, &mut context.client());
        if let Ok(events) = events {
            (context.emit)(events);
        }
        waiting = waits(&context.client(), target);
    }
    // Of a group's members first one who has something to do: confirm a key, update.
    let person = |e: &&OutboxEntry| matches!(e.reason, OutboxReason::Unconfirmed | OutboxReason::Outdated);
    let Some(entry) = waiting.iter().find(person).or(waiting.first()) else {
        // Nothing found is not yet taken: what became of the command itself says so.
        return match context.id.and_then(|id| context.client().command(id)) {
            Some(Became::Waits) => Ok(not_yet(OutboxReason::Next, None)),
            Some(Became::Dropped) => Err(Failure::new("refused")),
            _ => Ok(json!({ "sent": true })),
        };
    };
    Ok(not_yet(entry.reason, entry.retry_at_ms))
}

fn not_yet(reason: OutboxReason, retry_at_ms: Option<u64>) -> Value {
    let mut out = json!({ "sent": false, "waiting": waiting_reason(reason) });
    if let Some(at) = retry_at_ms {
        out["retry_at_ms"] = json!(at);
    }
    out
}

/// It waits, for somebody whose name could not be asked now: why not.
fn waits_unnamed(error: &yo_core::Error) -> Value {
    let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map_or(0, |t| t.as_millis() as u64);
    match error {
        yo_core::Error::Limited(wait) => not_yet(OutboxReason::RateLimited, Some(now + wait)),
        yo_core::Error::Refused(429) => not_yet(OutboxReason::RateLimited, None),
        yo_core::Error::Network(_) => not_yet(OutboxReason::Offline, None),
        _ => not_yet(OutboxReason::Next, None),
    }
}

/// What waits in the outbox for a send's target (`person`): a group has an entry for each member.
fn waits(client: &Client, target: &Target) -> Vec<OutboxEntry> {
    let mut view = client.outbox_view();
    match target {
        Target::Group(id) => view.retain(|e| e.group.as_deref() == Some(id.as_str())),
        Target::User(user) => view.retain(|e| e.group.is_none() && e.user.eq_ignore_ascii_case(user)),
    }
    view
}

/// Why something waits in the outbox, as `send` says it.
fn waiting_reason(reason: OutboxReason) -> &'static str {
    match reason {
        OutboxReason::Sending => "sending",
        OutboxReason::Next => "next",
        OutboxReason::RateLimited => "rate_limited",
        OutboxReason::TheirKey => "their_key",
        OutboxReason::Roster => "roster",
        OutboxReason::InboxFull => "inbox_full",
        OutboxReason::Offline => "offline",
        OutboxReason::Blocked => "blocked",
        OutboxReason::Unconfirmed => "unconfirmed",
        OutboxReason::Outdated => "outdated",
    }
}

/// A photo or video received, fetched and opened in memory, sealed anew under a key of its own and uploaded for `to`:
/// the same bytes, never stored. Its fetch is acknowledged, so the hub may let it go.
fn resend(context: &Context, to: &str, content: Content) -> Result<Content, Failure> {
    let (Content::Photo(m) | Content::Video { media: m, .. }) = &content else { unreachable!("media only") };
    if m.size as usize > oyip::net::limits::MAX_BLOB_LEN {
        return Err(Failure::new("too large to send"));
    }
    let transport = context.client().transport();
    let plain = media::fetch_open(transport.as_ref(), m)?.ok_or_else(|| Failure::new("the photo or video is gone"))?;
    let _ = media::ack(transport.as_ref(), &m.id);
    let fresh = upload(context, to, &plain, m.width, m.height)?;
    Ok(match content {
        Content::Video { duration_ms, .. } => Content::Video { media: fresh, duration_ms },
        _ => Content::Photo(fresh),
    })
}

/// Seals and uploads for `to`, the client held only to open the chat and sign.
fn upload(context: &Context, to: &str, plain: &[u8], width: u16, height: u16) -> Result<Media, Failure> {
    let (media, sealed) = media::seal(plain, width, height)?;
    let received = shared::upload(context, &Target::parse(to), &media, &sealed)?;
    (context.emit)(received);
    Ok(media)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn declining_the_only_chat_empties_requests() {
        use yo_core::state::{Contact, State};
        struct Offline;
        impl yo_core::Transport for Offline {
            fn request(&self, _: &str, _: &str, _: &[(String, String)], _: &[u8]) -> Result<yo_core::Response, String> {
                panic!("local operations only")
            }
        }

        let pending = "aa".repeat(16);
        let mut state = State::default();
        state.contacts.insert(pending.clone(), Contact { chat: true, ..Default::default() });
        state.contacts.insert("bb".repeat(16), Contact::default());
        let (mut client, _) =
            Client::from_snapshot(std::sync::Arc::new(Offline), state, Default::default(), false).unwrap();
        let list = requests(&client, &[]);
        assert_eq!(list["requests"].as_array().unwrap().len(), 1);
        assert_eq!(list["requests"][0]["user"], pending);
        client.decline(&pending).unwrap();
        assert_eq!(requests(&client, &[])["requests"], json!([]));
    }

    #[test]
    fn a_media_reference_carries_the_photo_or_video_whole() {
        let media = Media { id: [1; 16], key: [2; 32], sha256: [3; 32], size: 70_000, width: 720, height: 1280 };
        for content in [Content::Photo(media.clone()), Content::Video { media, duration_ms: 4321 }] {
            assert_eq!(content_of_ref(&media_ref(&content)), Some(content));
        }
        assert_eq!(content_of_ref("AAAA"), None);
    }
}
