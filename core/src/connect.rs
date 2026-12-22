//! A service's connections with another one (YoIP §3.5, §4.3): Yo's, not Oy's. The account's storage field `s` keeps
//! them (by the service's user id: `[connection, ms]`, merged as every field, the later winning), and content type 14
//! carries them between a user and a service: the user's connect (the code of its link), end or decline; the
//! service's connected, refused or ended, each with the code it answers. Oy only carries the field and hands the
//! content to Yo (`AppContent::app_only`).

use crate::{Client, Content, Event, Result};
use oy_client::app_only::{AppHost, AppSend, AppStorage};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::BTreeMap;

/// To the service: the code of a connect link the user allowed; and a connection to end, with a fresh code.
pub const CONNECT: u8 = 0;
pub const CONNECT_END: u8 = 1;
/// From the service, with the code it answers: connected, refused, ended.
pub const CONNECTED: u8 = 2;
pub const CONNECT_REFUSED: u8 = 3;
pub const CONNECT_ENDED: u8 = 4;
/// To the service: the code of a connect link the user declined. No answer.
pub const CONNECT_DECLINED: u8 = 5;

/// The storage field.
pub const FIELD: &str = "s";
/// How long a connect link's code is good (the service's own time for it).
const WAIT_MS: u64 = 10 * 60 * 1000;

/// A service connected with another one, or on the way there.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ConnectionInfo {
    /// The service's user id (hex).
    pub user: String,
    pub name: String,
    pub connected: bool,
    /// Allowed, not connected yet.
    pub waiting: bool,
    /// The last one was refused.
    pub refused: bool,
    /// Asked to end, not confirmed yet.
    pub ending: bool,
}

/// A connection as it came to a service: the user, `CONNECT`, `CONNECT_END` or `CONNECT_DECLINED`, the code.
pub type ConnectRequest = (String, u8, [u8; 32]);

/// A connection as the field keeps it: the codes (base64url) are of what the service has not answered yet.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
struct Connection {
    // n name, c connected, w waiting link code, x refused, e ending code, s since.
    #[serde(rename = "n")]
    name: String,
    #[serde(default, rename = "c")]
    connected: bool,
    #[serde(default, rename = "w", skip_serializing_if = "Option::is_none")]
    waiting: Option<String>,
    #[serde(default, rename = "x")]
    refused: bool,
    #[serde(default, rename = "e", skip_serializing_if = "Option::is_none")]
    ending: Option<String>,
    /// Connected since (ms since 1970, the clock of the device that took the service's yes); none when not connected,
    /// or connected before it was kept.
    #[serde(default, rename = "s", skip_serializing_if = "Option::is_none")]
    since: Option<u64>,
}

/// Every connection the field has, each with its time; one that does not read is left out.
fn all(field: Option<&Value>) -> BTreeMap<String, (Connection, u64)> {
    let Some(Value::Object(users)) = field else { return BTreeMap::new() };
    users
        .iter()
        .filter_map(|(user, pair)| {
            let (connection, at): (Connection, u64) = serde_json::from_value(pair.clone()).ok()?;
            Some((user.clone(), (connection, at)))
        })
        .collect()
}

/// Every service a connection is kept of (user id), with its name where one is.
pub(crate) fn names(client: &Client) -> impl Iterator<Item = (String, Option<String>)> {
    all(client.app_storage(FIELD))
        .into_iter()
        .map(|(user, (c, _))| (user, Some(c.name).filter(|name| !name.is_empty())))
}

/// `user`'s connection changed, timed after the one there whatever the clock says (so it wins the merge).
fn set(storage: &mut AppStorage, user: &str, change: impl FnOnce(&mut Connection)) {
    let mut users = match storage.get(FIELD) {
        Some(Value::Object(users)) => users.clone(),
        _ => serde_json::Map::new(),
    };
    let (mut connection, at) = users
        .get(user)
        .and_then(|pair| serde_json::from_value::<(Connection, u64)>(pair.clone()).ok())
        .unwrap_or_default();
    change(&mut connection);
    let at = oy_client::wall_ms().max(at + 1);
    users.insert(user.to_owned(), serde_json::json!([connection, at]));
    storage.set(FIELD, Some(Value::Object(users)));
}

/// Content type 14 as it came (`AppContent::take`): a user's request for the service, or the service's answer, which
/// counts only with the code it was asked by.
pub(crate) fn taken(user: &str, kind: u8, code: [u8; 32], content: &Content, host: &mut dyn AppHost<Content>) {
    if matches!(kind, CONNECT | CONNECT_END | CONNECT_DECLINED) {
        host.request(user, content.clone());
        return;
    }
    let mut storage = host.storage();
    let Some((connection, _)) = all(storage.get(FIELD)).remove(user) else { return };
    let code = Some(oyip::b64(&code));
    let answers = match kind {
        CONNECTED | CONNECT_REFUSED => connection.waiting == code,
        CONNECT_ENDED => connection.ending == code,
        _ => false,
    };
    if !answers {
        return;
    }
    set(&mut storage, user, |connection| match kind {
        CONNECTED => {
            if !connection.connected {
                connection.since = Some(oy_client::wall_ms());
            }
            connection.connected = true;
            connection.waiting = None;
        }
        CONNECT_REFUSED => {
            connection.refused = true;
            connection.waiting = None;
        }
        _ => connection.ending = None,
    });
    host.changed(FIELD, user);
}

/// What only Yo calls a client to do with services' connections.
pub trait Connections {
    /// The services connected, waiting, refused or ending, by name; kept in the storage.
    fn connections(&self) -> Vec<ConnectionInfo>;
    /// Since when a service (user id) is connected (ms since 1970): when its first yes came, on whichever device of the
    /// account; a connect again while connected keeps it. None when it is not, or was connected before it was kept.
    fn connected_since(&self, user: &str) -> Option<u64>;
    /// Whether a connect link's `service` is on Yo, asked of the hub before the app asks "Connect …?": `false` only
    /// when the hub says it is not (no such account, or one that is no service). Offline or any other failure is
    /// `true`: the app asks as before, and Allow then says what is wrong.
    fn service_on_yo(&mut self, service: &str) -> bool;
    /// Connects `service`, a bot, with another one: a contact from now on, told the code of its connect link.
    fn connect_service(&mut self, service: &str, code: [u8; 32]) -> Result<Vec<Event>>;
    /// Declines to connect `service`: it is told the code of its connect link, so whoever waits for it is told. Who was
    /// no contact is none after it, and gets no key or name of this account.
    fn decline_service(&mut self, service: &str, code: [u8; 32]) -> Result<Vec<Event>>;
    /// Ends the connection of a service (user id): it forgets this user. Gone at once when the account is.
    fn disconnect_service(&mut self, user: &str) -> Result<Vec<Event>>;
    /// A service's answer to `user`: `CONNECTED`, `CONNECT_REFUSED` or `CONNECT_ENDED`, with the code it was asked by.
    fn answer_connection(&mut self, user: &str, kind: u8, code: [u8; 32]) -> Result<Vec<Event>>;
    /// What users asked of this service's connections, in order; never app events or synced content.
    fn take_connect_requests(&mut self) -> Vec<ConnectRequest>;
}

impl Connections for Client {
    fn connections(&self) -> Vec<ConnectionInfo> {
        let now = oy_client::wall_ms();
        let mut list: Vec<ConnectionInfo> = all(self.app_storage(FIELD))
            .into_iter()
            .map(|(user, (c, at))| ConnectionInfo {
                user,
                name: c.name,
                connected: c.connected,
                waiting: c.waiting.is_some() && now < at.saturating_add(WAIT_MS),
                refused: c.refused,
                ending: c.ending.is_some(),
            })
            .filter(|c| c.connected || c.waiting || c.refused || c.ending)
            .collect();
        list.sort_by(|a, b| (&a.name, &a.user).cmp(&(&b.name, &b.user)));
        list
    }

    fn connected_since(&self, user: &str) -> Option<u64> {
        let (connection, _) = all(self.app_storage(FIELD)).remove(user)?;
        connection.connected.then_some(connection.since).flatten()
    }

    fn service_on_yo(&mut self, service: &str) -> bool {
        !matches!(self.bot(service), Err(crate::Error::NoSuchAccount | crate::Error::Protocol("not a service")))
    }

    fn connect_service(&mut self, service: &str, code: [u8; 32]) -> Result<Vec<Event>> {
        let (user, name) = self.bot(service)?;
        let content = Content::Connect { kind: CONNECT, code };
        self.send_app(&user.clone(), content, AppSend::Keep, |storage| {
            set(storage, &user, |connection| {
                connection.name = name;
                connection.waiting = Some(oyip::b64(&code));
                connection.refused = false;
                connection.ending = None;
            })
        })
    }

    fn decline_service(&mut self, service: &str, code: [u8; 32]) -> Result<Vec<Event>> {
        let (user, _) = self.bot(service)?;
        self.send_app(&user, Content::Connect { kind: CONNECT_DECLINED, code }, AppSend::Decline, |_| {})
    }

    fn disconnect_service(&mut self, user: &str) -> Result<Vec<Event>> {
        if !all(self.app_storage(FIELD)).contains_key(user) {
            return Err(oy_client::Error::Protocol("not connected"));
        }
        let code: [u8; 32] = oy_client::identity::random();
        let end = |connection: &mut Connection, ending: Option<String>| {
            connection.connected = false;
            connection.waiting = None;
            connection.refused = false;
            connection.ending = ending;
            connection.since = None;
        };
        let ending = Some(oyip::b64(&code));
        match self.send_app(user, Content::Connect { kind: CONNECT_END, code }, AppSend::Plain, |storage| {
            set(storage, user, |connection| end(connection, ending))
        }) {
            // The account is gone: so is the connection, at once.
            Err(oy_client::Error::NoSuchAccount) => {
                self.update_app_storage(|storage| set(storage, user, |connection| end(connection, None)))
            }
            other => other,
        }
    }

    fn answer_connection(&mut self, user: &str, kind: u8, code: [u8; 32]) -> Result<Vec<Event>> {
        self.send_app(user, Content::Connect { kind, code }, AppSend::Answer, |_| {})
    }

    fn take_connect_requests(&mut self) -> Vec<ConnectRequest> {
        self.take_app_requests()
            .into_iter()
            .filter_map(|(user, content)| match content {
                Content::Connect { kind, code } => Some((user, kind, code)),
                _ => None,
            })
            .collect()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Oy's connection as Oy kept it before it moved here (oyip `seal::storage::Connection`, frozen).
    #[derive(Debug, PartialEq, Serialize, Deserialize)]
    struct Before {
        #[serde(rename = "n")]
        name: String,
        #[serde(default, rename = "c")]
        connected: bool,
        #[serde(default, rename = "w", skip_serializing_if = "Option::is_none")]
        waiting: Option<String>,
        #[serde(default, rename = "x")]
        refused: bool,
        #[serde(default, rename = "e", skip_serializing_if = "Option::is_none")]
        ending: Option<String>,
        #[serde(default, rename = "s", skip_serializing_if = "Option::is_none")]
        since: Option<u64>,
    }

    #[test]
    fn a_connection_written_before_the_move_reads_the_same_and_back() {
        // As Oy's storage wrote the field `s`, by user: [connection, ms].
        let field: Value = serde_json::from_str(
            r#"{"ab":[{"n":"IFTTT","c":true,"x":false,"s":1765000000000},1765000000123],
                "cd":[{"n":"PING","c":false,"w":"code","x":false},7],"ef":"not a connection"}"#,
        )
        .unwrap();
        let read = all(Some(&field));
        assert_eq!(read.len(), 2, "one that does not read is left out, the others stay");
        let (ifttt, at) = &read["ab"];
        assert_eq!(*at, 1765000000123);
        assert!(ifttt.connected && ifttt.since == Some(1765000000000) && ifttt.waiting.is_none());
        assert_eq!(read["cd"].0.waiting.as_deref(), Some("code"));
        // Written by Yo now: the very bytes Oy wrote, so either side reads the other's.
        for (user, (connection, _)) in &read {
            let before: Before = serde_json::from_value(field[user][0].clone()).unwrap();
            assert_eq!(serde_json::to_string(connection).unwrap(), serde_json::to_string(&before).unwrap(), "{user}");
            let back: Before = serde_json::from_str(&serde_json::to_string(connection).unwrap()).unwrap();
            assert_eq!(back, before);
        }
    }
}
