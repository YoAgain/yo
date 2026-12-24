//! What this device sent to a contact and nobody got: it waited in the outbox until its end (`Event::NotSent`). The bar
//! says "Not Delivered" until the person decides, a later Yo reached the hub, or the contact goes. Never with a reason:
//! the app has none to give, and it may be a block.
//!
//! Kept by the app, sealed as its other state. A photo or video is kept as what its Yo carried, the reference and key of
//! the sealed file at the hub, never the file: a few hundred bytes each, only as long as the hub has the file.

use crate::Content;
use oy_client::AppContent;
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;

/// Most photos and videos kept for a contact, the newest.
pub const MOST_MEDIA: usize = 20;
/// Most contacts with something kept, the newest.
pub const MOST_USERS: usize = 200;
/// The hub keeps a file 30 days at most (`blob_ttl_days`); what goes again needs a while there to be fetched.
pub const KEPT_MS: u64 = 28 * 24 * 60 * 60 * 1000;

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
struct Kept {
    /// Plain Yos go again as one: when the newest was sent.
    yo: Option<u64>,
    /// When that one ended, up to 30 days after: its line is kept from then.
    #[serde(default)]
    yo_ended: u64,
    /// Photos and videos, each with when it was sent, oldest first.
    media: Vec<(u64, Content)>,
    /// A later Yo to them is on its way: once the hub has it, this is over.
    #[serde(default)]
    later: bool,
}

/// One thing to send again.
#[derive(Debug, Clone, PartialEq)]
pub struct Again {
    /// Its number in the client's state (`Client::for_command`), saved with the message in the outbox: the same however
    /// often it is read or heard of again, another once it was sent again and that ended too.
    pub id: String,
    /// When the newest it goes for was sent.
    pub at: u64,
    pub content: Content,
}

impl Again {
    pub fn new(user: &str, at: u64, content: Content) -> Self {
        let media = content.media().map(|m| m.id.iter().map(|b| format!("{b:02x}")).collect::<String>());
        Self { id: format!("undelivered {user} {at} {}", media.unwrap_or_default()), at, content }
    }
}

impl Kept {
    /// When the newest was sent.
    fn at(&self) -> u64 {
        self.yo.max(self.media.last().map(|(at, _)| *at)).unwrap_or_default()
    }

    fn put(&mut self, at: u64, content: Content, now: u64) {
        if content.media().is_none() {
            if self.yo < Some(at) {
                (self.yo, self.yo_ended) = (Some(at), now);
            }
            return;
        }
        match self.media.iter_mut().find(|(_, media)| *media == content) {
            Some(kept) => kept.0 = kept.0.max(at),
            None => self.media.push((at, content)),
        }
        self.media.sort_by_key(|(at, _)| *at);
        let over = self.media.len().saturating_sub(MOST_MEDIA);
        self.media.drain(..over);
    }

    fn again<'a>(&'a self, user: &'a str) -> impl Iterator<Item = Again> + 'a {
        let media = self.media.iter().map(|(at, content)| (*at, content.clone()));
        media.chain(self.yo.map(|at| (at, Content::Yo))).map(move |(at, content)| Again::new(user, at, content))
    }

    fn is_empty(&self) -> bool {
        self.yo.is_none() && self.media.is_empty()
    }
}

/// By user id.
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct Undelivered(BTreeMap<String, Kept>);

/// The file: whose it is with it, so one left behind (Yo ended in the middle of a sign-out) is never the next account's.
#[derive(Serialize, Deserialize)]
struct File<User, Kept> {
    of: User,
    kept: Kept,
}

impl Undelivered {
    /// As `save` left it for the account `of`; nothing from another one's, one that does not say whose, or what it cannot
    /// read.
    pub fn read(saved: &[u8], of: &str) -> Self {
        let file = serde_json::from_slice::<File<String, Self>>(saved).ok();
        file.filter(|file| file.of == of).map(|file| file.kept).unwrap_or_default()
    }

    pub fn save(&self, of: &str) -> Vec<u8> {
        serde_json::to_vec(&File { of, kept: self }).unwrap_or_default()
    }

    /// `content` to `user` did not get there.
    pub fn add(&mut self, user: &str, sent_at_ms: u64, content: Content, now: u64) {
        let kept = self.0.entry(user.to_owned()).or_default();
        kept.later = false;
        kept.put(sent_at_ms, content, now);
        self.expire(now);
        while self.0.len() > MOST_USERS {
            let Some(oldest) = self.0.iter().min_by_key(|(_, kept)| kept.at()).map(|(user, _)| user.clone()) else {
                break;
            };
            self.0.remove(&oldest);
        }
    }

    /// What is too old goes: the line with its Yo, a photo or video with its file at the hub.
    pub fn expire(&mut self, now: u64) {
        let old = |at: u64| now.saturating_sub(at) > KEPT_MS;
        self.0.retain(|_, kept| {
            kept.media.retain(|(at, _)| !old(*at));
            kept.yo = kept.yo.filter(|at| !old(kept.yo_ended.max(*at)));
            !kept.is_empty()
        });
    }

    /// A later Yo to `user` was sent; it may still wait.
    pub fn sent(&mut self, user: &str) {
        if let Some(kept) = self.0.get_mut(user) {
            kept.later = true;
        }
    }

    /// `sent` from another device at `at`, heard of only now: a later one only if it is.
    pub fn sent_at(&mut self, user: &str, at: u64) {
        if self.0.get(user).is_some_and(|kept| at > kept.at()) {
            self.sent(user);
        }
    }

    /// The contacts a later Yo was sent to.
    pub fn later(&self) -> Vec<String> {
        self.0.iter().filter(|(_, kept)| kept.later).map(|(user, _)| user.clone()).collect()
    }

    /// Over for each whose later Yo waits no more, so the hub has it (one that ended came through `add` before).
    pub fn settle(&mut self, waits: impl Fn(&str) -> bool) {
        self.0.retain(|user, kept| !kept.later || waits(user));
    }

    /// What is in the outbox, or was, by its number, is kept no more. The outbox is the one that knows: also after Yo ended
    /// in between, or a file that could not be written.
    pub fn queued(&mut self, there: impl Fn(&str) -> bool) {
        self.0.retain(|user, kept| {
            for again in kept.again(user).collect::<Vec<_>>().iter().filter(|again| there(&again.id)) {
                match again.content.media() {
                    Some(_) => kept.media.retain(|(_, media)| *media != again.content),
                    None => kept.yo = None,
                }
            }
            !kept.is_empty()
        });
    }

    /// Removed or blocked.
    pub fn forget(&mut self, user: &str) {
        self.0.remove(user);
    }

    pub fn users(&self) -> Vec<String> {
        self.0.keys().cloned().collect()
    }

    /// What to send again: the photos and videos, each its own Yo, then one Yo for all plain ones.
    pub fn again(&self, user: &str) -> Vec<Again> {
        self.0.get(user).map(|kept| kept.again(user).collect()).unwrap_or_default()
    }

    /// All of it, each with its user.
    pub fn all(&self) -> Vec<(String, Again)> {
        self.0.iter().flat_map(|(user, kept)| kept.again(user).map(|again| (user.clone(), again))).collect()
    }

    /// The numbers of all of it.
    pub fn ids(&self) -> Vec<String> {
        self.all().into_iter().map(|(_, again)| again.id).collect()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::Media;

    const T: u64 = 100 * KEPT_MS;

    fn photo(n: u8) -> Content {
        Content::Photo(Media { id: [n; 16], key: [n; 32], sha256: [n; 32], size: 9, width: 1, height: 1 })
    }

    fn contents(kept: &Undelivered, user: &str) -> Vec<Content> {
        kept.again(user).into_iter().map(|again| again.content).collect()
    }

    #[test]
    fn one_line_a_contact_plain_yos_again_as_one_and_each_photo() {
        let mut kept = Undelivered::default();
        kept.add("a", T, Content::Yo, T);
        kept.add("a", T + 2, photo(2), T + 2);
        kept.add("a", T + 1, photo(1), T + 2);
        kept.add("a", T + 3, Content::Yo, T + 3);
        kept.add("a", T + 2, photo(2), T + 3);
        assert_eq!(kept.users(), ["a"]);
        assert_eq!(contents(&kept, "a"), [photo(1), photo(2), Content::Yo]);
        let again = Undelivered::read(&kept.save("me"), "me");
        assert_eq!(contents(&again, "a"), contents(&kept, "a"), "over a restart");
        assert!(contents(&kept, "b").is_empty() && Undelivered::read(b"?", "me").users().is_empty());
        assert!(Undelivered::read(&kept.save("me"), "other").users().is_empty(), "another account's");
        let nobodys = serde_json::to_vec(&kept).unwrap();
        assert!(Undelivered::read(&nobodys, "me").users().is_empty(), "it does not say whose");
    }

    #[test]
    fn it_goes_only_when_a_later_yo_reached_the_hub_or_the_person_decided() {
        let mut kept = Undelivered::default();
        kept.add("a", T, Content::Yo, T);
        kept.settle(|_| false);
        assert_eq!(kept.users(), ["a"], "nothing later sent");
        kept.sent("a");
        kept.settle(|_| true);
        assert_eq!(kept.users(), ["a"], "the later one waits too");
        kept.add("a", T + 5, Content::Yo, T + 5);
        kept.settle(|_| false);
        assert_eq!(kept.users(), ["a"], "it ended as well");
        kept.sent("a");
        kept.settle(|_| false);
        assert!(kept.users().is_empty());
        kept.add("a", T, Content::Yo, T);
        kept.forget("a");
        assert!(kept.users().is_empty());
    }

    #[test]
    fn each_has_its_number_until_it_ends_again() {
        let mut kept = Undelivered::default();
        kept.add("a", T, photo(1), T);
        kept.add("a", T, Content::Yo, T);
        kept.add("b", T, Content::Yo, T);
        let ids = kept.ids();
        assert_eq!(ids.iter().collect::<std::collections::BTreeSet<_>>().len(), 3, "one each");
        kept.add("a", T, photo(1), T);
        assert_eq!(
            (kept.ids(), Undelivered::read(&kept.save("me"), "me").ids()),
            (ids.clone(), ids.clone()),
            "heard of again"
        );
        // Only what is there by its number goes; a number of before does not hide what ended since.
        kept.add("a", T + 1, photo(1), T + 1);
        kept.queued(|id| ids.contains(&id.to_owned()));
        assert_eq!((kept.users(), contents(&kept, "a")), (vec!["a".to_owned()], vec![photo(1)]));
        let id = kept.again("a")[0].id.clone();
        kept.queued(|there| there == id);
        assert!(kept.users().is_empty());
    }

    #[test]
    fn only_a_later_yo_of_another_device_ends_it() {
        let mut kept = Undelivered::default();
        kept.add("a", T, photo(1), T);
        kept.sent_at("a", T - 1);
        kept.sent_at("a", T);
        assert!(kept.later().is_empty());
        kept.sent_at("a", T + 1);
        assert_eq!(kept.later(), ["a"]);
    }

    /// The outbox gives up after 30 days, longer than something sent is kept: the line went as it came.
    #[test]
    fn a_yo_that_waited_30_days_is_still_told() {
        let day = KEPT_MS / 28;
        let (mut kept, end) = (Undelivered::default(), T + 30 * day);
        kept.add("a", T, Content::Yo, end);
        let ids = kept.ids();
        assert_eq!((kept.users(), ids.len()), (vec!["a".to_owned()], 1));
        let mut kept = Undelivered::read(&kept.save("me"), "me");
        // Heard of again: the same one, kept no longer.
        kept.add("a", T, Content::Yo, end + day);
        kept.expire(end + KEPT_MS);
        assert_eq!(kept.ids(), ids);
        kept.expire(end + KEPT_MS + 1);
        assert!(kept.users().is_empty());
        // Its file is gone at the hub: nothing there to send again.
        kept.add("a", T, photo(1), end);
        assert!(kept.users().is_empty());
        // As a version before kept it.
        let old = br#"{"of":"me","kept":{"a":{"yo":5,"media":[]}}}"#;
        let mut kept = Undelivered::read(old, "me");
        kept.expire(5 + KEPT_MS);
        assert_eq!(kept.users(), ["a"]);
        kept.expire(6 + KEPT_MS);
        assert!(kept.users().is_empty());
    }

    #[test]
    fn bounded_in_number_and_time() {
        let mut kept = Undelivered::default();
        for n in 0..30 {
            kept.add("a", T + u64::from(n), photo(n), T);
        }
        assert_eq!(contents(&kept, "a").len(), MOST_MEDIA);
        assert_eq!(contents(&kept, "a")[0], photo(10), "the newest stay");
        for n in 0..300u64 {
            kept.add(&format!("u{n}"), T + 100 + n, Content::Yo, T);
        }
        assert_eq!(kept.users().len(), MOST_USERS);
        kept.add("z", T + 1000 + KEPT_MS, Content::Yo, T + 1000 + KEPT_MS);
        assert_eq!(kept.users(), ["z"]);

        let mut kept = Undelivered::default();
        kept.add("a", T, photo(1), T);
        kept.add("a", T + KEPT_MS, Content::Yo, T + KEPT_MS + 1);
        assert_eq!(contents(&kept, "a"), [Content::Yo], "the hub's file is as good as gone");
    }
}
