//! Several friends into a group at once (`yo_core::adding`), for the sheet of its members.

use super::{YoClient, YoError, YoEvent};
use yo_core::adding;

/// Why someone was not added.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum NotAdded {
    /// The group has as many members as the hub lets it have.
    Full,
    /// Blocked by this account.
    Blocked,
    /// Their app is too old.
    Outdated,
    /// Anything else.
    Failed,
}

impl From<adding::NotAdded> for NotAdded {
    fn from(why: adding::NotAdded) -> Self {
        match why {
            adding::NotAdded::Full => NotAdded::Full,
            adding::NotAdded::Blocked => NotAdded::Blocked,
            adding::NotAdded::Outdated => NotAdded::Outdated,
            adding::NotAdded::Failed => NotAdded::Failed,
        }
    }
}

#[derive(uniffi::Record)]
pub struct LeftOut {
    pub user: String,
    pub why: NotAdded,
}

/// Who came in, who did not and why (in neither: who was in already, as far as was known here), and what the inbox brought.
#[derive(uniffi::Record)]
pub struct GroupAdded {
    pub added: Vec<String>,
    pub left_out: Vec<LeftOut>,
    pub events: Vec<YoEvent>,
}

#[uniffi::export]
impl YoClient {
    /// Adds whoever of `users` can go in, in one change. An error: nobody was added; `Refused(400)`: perhaps the hub's
    /// limit is lower by now (`hub_group_size`, `set_group_size`, then once more). The client is given back while the hub
    /// is asked about them: Yos go out and come in meanwhile.
    pub fn add_each_to_group(&self, group: String, users: Vec<String>) -> Result<GroupAdded, YoError> {
        self.ask_first()?;
        let done = adding::add_each(self, &group, &users)?;
        Ok(GroupAdded {
            added: done.added,
            left_out: done.left_out.into_iter().map(|(user, why)| LeftOut { user, why: why.into() }).collect(),
            events: self.hand_after(done.events),
        })
    }
}
