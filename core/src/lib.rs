//! Yo's client core: Yo over Oy. The engine (identities, sessions, delivery, groups, storage, media) is Oy's client
//! core, `oy_client`, the same for every app on Oy; what a Yo is (YoIP – Yo over OyIP, core/SPEC.md) is `content`.
//! One implementation for iOS, Android, the CLI and the services.
//!
//! The names of before stay: `Client`, `Event`, `Message`, `state::State`, … are oy-client's with Yo's content.

pub mod adding;
pub mod bots;
pub mod brake;
pub mod connect;
pub mod content;
pub mod own_device;
pub mod registration;
pub mod undelivered;

pub use bots::Bots;
pub use connect::Connections;
pub use content::{Content, Media};
pub use oy_client::*;

/// Oy's client with Yo's content.
pub type Client = oy_client::Client<Content>;
/// What happened, for the app to show.
pub type Event = oy_client::Event<Content>;
/// A message between Yo devices.
pub type Message = oy_client::Message<Content>;
/// The outcome of a delivery step (`Client::send_end`).
pub type Sent = oy_client::Sent<Content>;
#[cfg(feature = "test-support")]
pub type Saved = oy_client::Saved<Content>;
#[cfg(feature = "test-support")]
pub type Memory = oy_client::Memory<Content>;

/// The state of a Yo client (oy-client's, with Yo's content in its events).
pub mod state {
    pub use oy_client::state::*;
    pub type State = oy_client::state::State<crate::Content>;
}

/// The state shared by an app and its extensions.
pub mod statedb {
    pub use oy_client::statedb::*;
    pub type Loaded = oy_client::statedb::Loaded<crate::Content>;
}

/// A device answers a group's messages with a receipt only on a session it sent nothing on for this long (Oy spec
/// 3.2): enough for the session's healing, without every member answering every Yo.
const GROUP_RECEIPTS: std::time::Duration = std::time::Duration::from_secs(6 * 3600);

/// Yo's receipts: between two people for every message, in groups rare. Set on every client as it is made or restored.
pub fn set_receipts(client: &mut Client) {
    let rare = receipts::Receipts::Rare { after: GROUP_RECEIPTS };
    client.set_receipts(receipts::Receipts::Every, rare).expect("GROUP_RECEIPTS is within Oy's bounds");
}

/// What only Yo calls a client to do.
pub trait SendYo {
    /// A Yo (with nothing) to a contact.
    fn send_yo(&mut self, to: &str) -> Result<Vec<Event>>;
    /// Answers a Yo just received by sync, before its deferred maintenance. No inbox fetch.
    fn echo_yo(&mut self, user: &str) -> Result<Vec<Event>>;
}

impl SendYo for Client {
    fn send_yo(&mut self, to: &str) -> Result<Vec<Event>> {
        self.send_ping(to)
    }

    fn echo_yo(&mut self, user: &str) -> Result<Vec<Event>> {
        self.echo_ping(user)
    }
}
