//! Which friends are bots (services), kept in the account's storage: Yo's own field `b`, by user id `[true, ms]`, merged
//! as every field. What a device learned from a lookup is only its own; a device linked later has the friends without
//! it, and showed a service without its "/". Never taken back: an account does not turn from a bot into a person.

use crate::{Client, Result};
use serde_json::Value;
use std::collections::BTreeMap;

/// The storage field.
pub const FIELD: &str = "b";

/// The account's services by user id, each with its name where one is kept.
pub type Services = BTreeMap<String, Option<String>>;

/// A friend as the storage keeps it, and what the account knows of it as a bot.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Friend {
    pub user: String,
    pub name: Option<String>,
    pub color: Option<u8>,
    pub blocked: bool,
    pub bot: bool,
}

pub trait Bots {
    /// The services the storage names: its bots, and every service connected with another one (`connect`).
    fn services(&self) -> Services;
    /// Whether `user` is a bot, as this device found or another one of the account kept.
    fn knows_bot(&self, user: &str) -> bool;
    /// The friends this device knows as bots that the storage does not name yet.
    fn bots_to_keep(&self) -> Vec<String>;
    /// Puts them into the storage, for the account's other devices.
    fn keep_bots(&mut self) -> Result<()>;
    /// `friends` with what `services` adds: the "/", and a service's name where the list has none.
    fn with_bots(&self, friends: Vec<oy_client::storage::FriendInfo>) -> Vec<Friend>;
}

fn kept(client: &Client) -> impl Iterator<Item = &String> {
    let users = match client.app_storage(FIELD) {
        Some(Value::Object(users)) => Some(users),
        _ => None,
    };
    users.into_iter().flatten().filter(|(_, pair)| pair[0] == true).map(|(user, _)| user)
}

impl Bots for Client {
    fn services(&self) -> Services {
        let mut services: Services = kept(self).map(|user| (user.clone(), None)).collect();
        // Connected once, whatever came of it: only a service is.
        services.extend(crate::connect::names(self));
        services
    }

    fn knows_bot(&self, user: &str) -> bool {
        self.known_bot(user) || self.services().contains_key(user)
    }

    fn bots_to_keep(&self) -> Vec<String> {
        let services = self.services();
        self.friends()
            .into_iter()
            .map(|friend| friend.user)
            .filter(|user| self.known_bot(user) && !services.contains_key(user))
            .collect()
    }

    fn keep_bots(&mut self) -> Result<()> {
        let new = self.bots_to_keep();
        if new.is_empty() {
            return Ok(());
        }
        let mut users = match self.app_storage(FIELD) {
            Some(Value::Object(users)) => users.clone(),
            _ => serde_json::Map::new(),
        };
        users.extend(new.into_iter().map(|user| (user, serde_json::json!([true, oy_client::wall_ms()]))));
        let events = self.update_app_storage(|storage| _ = storage.set(FIELD, Some(Value::Object(users))))?;
        // Handed out with the next call: nothing here shows them.
        self.hand_back(&events);
        Ok(())
    }

    fn with_bots(&self, friends: Vec<oy_client::storage::FriendInfo>) -> Vec<Friend> {
        let services = self.services();
        friends
            .into_iter()
            .map(|f| {
                let service = services.get(&f.user);
                Friend {
                    bot: service.is_some() || self.known_bot(&f.user),
                    name: f.name.or_else(|| service.cloned().flatten()),
                    user: f.user,
                    color: f.color,
                    blocked: f.blocked,
                }
            })
            .collect()
    }
}
