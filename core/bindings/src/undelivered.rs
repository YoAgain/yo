//! What nobody got (`yo_core::undelivered`), for the app: it keeps `save`, sealed as its other state, and gives it back.

use super::{MessageKind, OneSend, SendTarget, YoClient, YoError, YoEvent};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use yo_core::undelivered::Undelivered;
use yo_core::Content;

/// `stored`: what the app's file has.
#[derive(uniffi::Object)]
pub struct YoUndelivered {
    kept: Mutex<Undelivered>,
    stored: Mutex<Vec<u8>>,
}

/// What `queue_again` did: save, then `deliver` or `send_as_request`. The `error` is of the first that did not go, or of
/// one that waits for their key or update (`product_wait_of`).
#[derive(uniffi::Record)]
pub struct QueuedAgain {
    pub queued: bool,
    pub events: Vec<YoEvent>,
    pub error: Option<YoError>,
}

/// One thing kept, on its way into the outbox: out of what is kept in the same step, back if it did not get there.
struct Again<'a> {
    kept: &'a YoUndelivered,
    user: &'a str,
    content: &'a Content,
    taken: Mutex<Option<u64>>,
}

impl Again<'_> {
    fn taken(&self) -> MutexGuard<'_, Option<u64>> {
        self.taken.lock().unwrap_or_else(PoisonError::into_inner)
    }
}

impl OneSend for Again<'_> {
    fn take(&self) -> bool {
        let at = self.kept.kept().take(self.user, self.content);
        *self.taken() = at;
        at.is_some()
    }
    fn put_back(&self) {
        if let Some(at) = self.taken().take() {
            self.kept.kept().add(self.user, at, self.content.clone(), at);
        }
    }
    fn queued(&self) {
        *self.taken() = None;
    }
}

impl YoUndelivered {
    fn kept(&self) -> MutexGuard<'_, Undelivered> {
        self.kept.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn stored(&self) -> MutexGuard<'_, Vec<u8>> {
        self.stored.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Whether there is something to save: this change, or one before it whose write failed.
    fn change(&self, change: impl FnOnce(&mut Undelivered)) -> bool {
        let mut kept = self.kept();
        change(&mut kept);
        kept.save() != *self.stored()
    }
}

#[uniffi::export]
impl YoUndelivered {
    #[uniffi::constructor]
    pub fn new(saved: Option<Vec<u8>>, now_ms: u64) -> Arc<Self> {
        let mut kept = saved.map(|saved| Undelivered::read(&saved)).unwrap_or_default();
        let stored = kept.save();
        kept.expire(now_ms);
        Arc::new(Self { kept: Mutex::new(kept), stored: Mutex::new(stored) })
    }

    pub fn save(&self) -> Vec<u8> {
        self.kept().save()
    }

    /// The app wrote `saved` (`save`). Until then every change says "save it" again.
    pub fn saved(&self, saved: Vec<u8>) {
        *self.stored() = saved;
    }

    /// Every batch of events, before they are acknowledged; then what is over goes, by the outbox of `client`. True:
    /// save it, and show the bars anew. An own Yo from another device counts as a later one; a group's member who did
    /// not get one is not told (SPEC).
    pub fn took(&self, events: Vec<YoEvent>, client: Arc<YoClient>, now_ms: u64) -> bool {
        self.change(|kept| {
            for event in events {
                match event {
                    YoEvent::NotSent { user, group: None, sent_at_ms, kind } => {
                        if let Ok(content) = Content::try_from(kind) {
                            kept.add(&user, sent_at_ms, content, now_ms);
                        }
                    }
                    YoEvent::Sent { user, .. } => kept.sent(&user),
                    _ => {}
                }
            }
        });
        // Asked without the lock: `queue_again` takes it within the client's.
        let later = self.kept().later();
        let gone = |user: &String| client.send_waits(SendTarget::Contact { id: user.clone() }).is_none();
        let over: Vec<String> = later.into_iter().filter(gone).collect();
        self.change(|kept| kept.settle(|user| !over.iter().any(|gone| gone == user)))
    }

    /// The user sent something else to `user` (the core took it). True: save.
    pub fn sent(&self, user: String) -> bool {
        self.change(|kept| kept.sent(&user))
    }

    /// "Not Delivered", decided: each photo and video kept for `user`, and one Yo for the plain ones, goes into the outbox
    /// of `client`, and is kept no more from that moment: a second tap or try never sends it twice. What did not get
    /// there stays. None: nothing is kept (sent meanwhile, or by the tap before), so nothing goes, nor is it signed.
    pub fn queue_again(&self, user: String, client: Arc<YoClient>) -> Option<QueuedAgain> {
        let mut again = QueuedAgain { queued: false, events: Vec::new(), error: None };
        let contents = self.kept().contents(&user);
        for content in contents {
            let one = Again { kept: self, user: &user, content: &content, taken: Mutex::new(None) };
            let error = match client.once(SendTarget::Contact { id: user.clone() }, content.clone(), &one, false) {
                Ok(None) => continue,
                Ok(Some(events)) => {
                    again.queued = true;
                    again.events.extend(events);
                    continue;
                }
                Err(error) => error,
            };
            // In the outbox, for their key or their update: the others go there too.
            let queued = super::product::product_wait_of(&error).is_some_and(|wait| wait.queued);
            again.queued |= queued;
            again.error.get_or_insert(error);
            if !queued {
                one.put_back();
                break;
            }
        }
        (again.queued || again.error.is_some()).then_some(again)
    }

    /// Removed or blocked. True: save.
    pub fn forget(&self, user: String) -> bool {
        self.change(|kept| kept.forget(&user))
    }

    /// The contacts whose bar says "Not Delivered".
    pub fn users(&self) -> Vec<String> {
        self.kept().users()
    }

    /// What goes to `user` again (`queue_again`): each photo and video, and one Yo for the plain ones.
    pub fn contents(&self, user: String) -> Vec<MessageKind> {
        self.kept().contents(&user).into_iter().map(MessageKind::from).collect()
    }
}
