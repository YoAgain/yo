//! What this device sent to a contact and nobody got: it waited in the outbox until its end (`Event::NotSent`). The bar
//! says "Not Delivered" until the person decides, a later Yo reached the hub, or the contact goes. Never with a reason:
//! the app has none to give, and it may be a block.
//!
//! Kept by the app, sealed as its other state. A photo or video is kept as what its Yo carried, the reference and key of
//! the sealed file at the hub, never the file: a few hundred bytes each, only as long as the hub has the file.

use crate::Content;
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
    /// When the newest was sent.
    at: u64,
    /// Plain Yos go again as one.
    yo: bool,
    /// Photos and videos, each with when it was sent, oldest first.
    media: Vec<(u64, Content)>,
    /// A later Yo to them is on its way: once the hub has it, this is over.
    #[serde(default)]
    later: bool,
}

/// By user id.
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct Undelivered(BTreeMap<String, Kept>);

impl Undelivered {
    /// As `save` left it; nothing from what it cannot read.
    pub fn read(saved: &[u8]) -> Self {
        serde_json::from_slice(saved).unwrap_or_default()
    }

    pub fn save(&self) -> Vec<u8> {
        serde_json::to_vec(self).unwrap_or_default()
    }

    /// `content` to `user` did not get there.
    pub fn add(&mut self, user: &str, sent_at_ms: u64, content: Content, now: u64) {
        let kept = self.0.entry(user.to_owned()).or_default();
        kept.at = kept.at.max(sent_at_ms);
        kept.later = false;
        if matches!(content, Content::Photo(_) | Content::Video { .. }) {
            if !kept.media.iter().any(|(_, media)| *media == content) {
                kept.media.push((sent_at_ms, content));
                kept.media.sort_by_key(|(at, _)| *at);
                let over = kept.media.len().saturating_sub(MOST_MEDIA);
                kept.media.drain(..over);
            }
        } else {
            kept.yo = true;
        }
        self.expire(now);
        while self.0.len() > MOST_USERS {
            let Some(oldest) = self.0.iter().min_by_key(|(_, kept)| kept.at).map(|(user, _)| user.clone()) else {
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
            !old(kept.at)
        });
    }

    /// A later Yo to `user` was sent; it may still wait.
    pub fn sent(&mut self, user: &str) {
        if let Some(kept) = self.0.get_mut(user) {
            kept.later = true;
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

    /// `content` is about to go to `user` again: out of what is kept, once. When it was sent (`add` puts it back); none:
    /// it is not kept, so it does not go.
    pub fn take(&mut self, user: &str, content: &Content) -> Option<u64> {
        let kept = self.0.get_mut(user)?;
        let at = if let Some(n) = kept.media.iter().position(|(_, media)| media == content) {
            kept.media.remove(n).0
        } else if *content == Content::Yo && (kept.yo || kept.media.is_empty()) {
            kept.yo = false;
            kept.at
        } else {
            return None;
        };
        if !kept.yo && kept.media.is_empty() {
            self.0.remove(user);
        }
        Some(at)
    }

    /// Removed or blocked.
    pub fn forget(&mut self, user: &str) {
        self.0.remove(user);
    }

    pub fn users(&self) -> Vec<String> {
        self.0.keys().cloned().collect()
    }

    /// What to send again: the photos and videos, each its own Yo, then one Yo for all plain ones.
    pub fn contents(&self, user: &str) -> Vec<Content> {
        let Some(kept) = self.0.get(user) else { return Vec::new() };
        let media = kept.media.iter().map(|(_, content)| content.clone());
        // Its photos too old by now: still something to say Yo with.
        let yo = (kept.yo || kept.media.is_empty()).then_some(Content::Yo);
        media.chain(yo).collect()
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

    #[test]
    fn one_line_a_contact_plain_yos_again_as_one_and_each_photo() {
        let mut kept = Undelivered::default();
        kept.add("a", T, Content::Yo, T);
        kept.add("a", T + 2, photo(2), T + 2);
        kept.add("a", T + 1, photo(1), T + 2);
        kept.add("a", T + 3, Content::Yo, T + 3);
        kept.add("a", T + 2, photo(2), T + 3);
        assert_eq!(kept.users(), ["a"]);
        assert_eq!(kept.contents("a"), [photo(1), photo(2), Content::Yo]);
        let again = Undelivered::read(&kept.save());
        assert_eq!(again.contents("a"), kept.contents("a"), "over a restart");
        assert!(kept.contents("b").is_empty() && Undelivered::read(b"?").users().is_empty());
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
    fn each_goes_again_once_and_comes_back_if_it_did_not() {
        let mut kept = Undelivered::default();
        kept.add("a", T, photo(1), T);
        kept.add("a", T + 1, Content::Yo, T + 1);
        assert_eq!(kept.take("a", &photo(1)), Some(T));
        assert_eq!(kept.take("a", &photo(1)), None, "not twice");
        assert_eq!(kept.contents("a"), [Content::Yo]);
        assert_eq!(kept.take("a", &Content::Yo), Some(T + 1));
        assert!(kept.users().is_empty() && kept.take("a", &Content::Yo).is_none());
        kept.add("a", T, photo(1), T);
        assert_eq!(kept.contents("a"), [photo(1)], "put back");
        assert_eq!(kept.take("a", &Content::Yo), None, "only a photo is there");
    }

    #[test]
    fn bounded_in_number_and_time() {
        let mut kept = Undelivered::default();
        for n in 0..30 {
            kept.add("a", T + u64::from(n), photo(n), T);
        }
        assert_eq!(kept.contents("a").len(), MOST_MEDIA);
        assert_eq!(kept.contents("a")[0], photo(10), "the newest stay");
        for n in 0..300u64 {
            kept.add(&format!("u{n}"), T + 100 + n, Content::Yo, T);
        }
        assert_eq!(kept.users().len(), MOST_USERS);
        kept.add("z", T + 1000 + KEPT_MS, Content::Yo, T + 1000 + KEPT_MS);
        assert_eq!(kept.users(), ["z"]);

        let mut kept = Undelivered::default();
        kept.add("a", T, photo(1), T);
        kept.add("a", T + KEPT_MS, Content::Yo, T + KEPT_MS + 1);
        assert_eq!(kept.contents("a"), [Content::Yo], "the hub's file is as good as gone");
    }
}
