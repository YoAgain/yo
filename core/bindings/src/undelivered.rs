//! What nobody got (`yo_core::undelivered`), for the app, which gives it a file. Every change is written under the lock it
//! was made under, so the file never has less than what is kept, and nothing goes that the file does not say is going.

use super::{Client, MessageKind, OneTry, SendTarget, YoClient, YoError, YoEvent};
use std::collections::HashSet;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use yo_core::undelivered::Undelivered;
use yo_core::{Content, Event};

/// The app's file, sealed as its other state.
#[uniffi::export(with_foreign)]
pub trait UndeliveredFile: Send + Sync {
    /// The whole file anew. False: not written (no room, signed out); asked again with the next change or `took`. Called
    /// with the client held: it asks nothing of it.
    fn write(&self, kept: Vec<u8>) -> bool;
}

struct Kept {
    now: Undelivered,
    /// What the file has.
    written: Vec<u8>,
}

#[derive(uniffi::Object)]
pub struct YoUndelivered {
    kept: Mutex<Kept>,
    file: Arc<dyn UndeliveredFile>,
    /// One `queue_again` at a time.
    again: Mutex<()>,
}

/// What `queue_again` did: save, then `deliver` or `send_as_request`. The `error` is of the first that did not go, or of
/// one that waits for their key or update (`product_wait_of`).
#[derive(uniffi::Record)]
pub struct QueuedAgain {
    pub queued: bool,
    pub events: Vec<YoEvent>,
    pub error: Option<YoError>,
}

/// One thing kept, on its way into the outbox: written as going before it is queued, off after. Not written: it does
/// not go.
struct Again<'a> {
    kept: &'a YoUndelivered,
    user: &'a str,
    content: &'a Content,
    unwritten: AtomicBool,
}

impl OneTry for Again<'_> {
    fn take(&self, waiting: usize) -> bool {
        let mut taken = false;
        let written = self.kept.change(|kept| taken = kept.take(self.user, self.content, waiting));
        if taken && !written {
            self.put_back();
            self.unwritten.store(true, Ordering::Relaxed);
        }
        taken && written
    }
    fn put_back(&self) {
        self.kept.change(|kept| kept.put_back(self.user));
    }
    fn queued(&self) {
        self.kept.change(|kept| kept.went(self.user));
    }
}

impl YoUndelivered {
    fn kept(&self) -> MutexGuard<'_, Kept> {
        self.kept.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// The one way anything changes: with its file. True: the file has it all, also what an earlier write did not take.
    fn change(&self, change: impl FnOnce(&mut Undelivered)) -> bool {
        let mut kept = self.kept();
        change(&mut kept.now);
        let now = kept.now.save();
        if now == kept.written {
            return true;
        }
        let written = self.file.write(now.clone());
        if written {
            kept.written = now;
        }
        written
    }

    /// What was on its way as Yo ended: the outbox says whether it got there. An outbox that cannot be read now is asked
    /// the next time.
    fn resolve(&self, client: &YoClient) {
        let cut = self.kept().now.cut_off();
        for user in cut {
            let target = super::shared::Target::User(user.clone());
            if let Ok(waiting) = client.look(|c| super::waits_for(c, &target)) {
                self.change(|kept| kept.resolve(&user, waiting));
            }
        }
    }

    /// Of `users`, those whose later Yo the hub has: none waits, and none ended whose event the app did not take yet.
    fn reached(client: &YoClient, users: Vec<String>) -> Vec<String> {
        let gone = |user: &String| client.send_waits(SendTarget::Contact { id: user.clone() }).is_none();
        let gone: Vec<String> = users.into_iter().filter(gone).collect();
        if gone.is_empty() {
            return gone;
        }
        let Ok(Some(ended)) = client.with(ended_unheard) else { return Vec::new() };
        gone.into_iter().filter(|user| !ended.contains(user)).collect()
    }
}

/// Whose Yos ended (`Event::NotSent`) as the app is still to hear: handed out and not acknowledged, or kept for it by
/// another process. Nothing changes. None: not known now.
fn ended_unheard(c: &mut Client) -> Option<HashSet<String>> {
    let new = c.saved_for_app().ok()?;
    let mut ended = HashSet::new();
    c.acknowledge_only(|event| {
        if let Event::NotSent { user, group: None, .. } = event {
            ended.insert(user.clone());
        }
        false
    });
    c.hand_back(&new);
    Some(ended)
}

#[uniffi::export]
impl YoUndelivered {
    /// `saved`: the file as it is.
    #[uniffi::constructor]
    pub fn new(saved: Option<Vec<u8>>, file: Arc<dyn UndeliveredFile>, now_ms: u64) -> Arc<Self> {
        let mut now = saved.map(|saved| Undelivered::read(&saved)).unwrap_or_default();
        let written = now.save();
        now.expire(now_ms);
        Arc::new(Self { kept: Mutex::new(Kept { now, written }), file, again: Mutex::new(()) })
    }

    /// Whether a round without events has anything to do here (`took`): something is kept, or not written yet.
    pub fn due(&self) -> bool {
        let kept = self.kept();
        !kept.now.users().is_empty() || kept.now.save() != kept.written
    }

    /// Every batch of events, before they are acknowledged; then what is over or too old goes, by the outbox of `client`.
    /// Also once as the account opens, before anything of the outbox goes. An own Yo from another device counts as a
    /// later one; a group's member who did not get one is not told (SPEC). False: not written, a `NotSent` is to come
    /// again.
    pub fn took(&self, events: Vec<YoEvent>, client: Arc<YoClient>, now_ms: u64) -> bool {
        self.resolve(&client);
        self.change(|kept| {
            for event in events {
                match event {
                    YoEvent::NotSent { user, group: None, sent_at_ms, kind } => {
                        if let Ok(content) = Content::try_from(kind) {
                            kept.add(&user, sent_at_ms, content, now_ms);
                        }
                    }
                    YoEvent::Sent { user, sent_at_ms, .. } => kept.sent_at(&user, sent_at_ms),
                    _ => {}
                }
            }
            kept.expire(now_ms);
        });
        // Asked without the lock: `queue_again` takes it within the client's.
        let later = self.kept().now.later();
        let over = Self::reached(&client, later);
        self.change(|kept| kept.settle(|user| !over.iter().any(|gone| gone == user)))
    }

    /// The user sent something else to `user` (the core took it).
    pub fn sent(&self, user: String) {
        self.change(|kept| kept.sent(&user));
    }

    /// "Not Delivered", decided: each photo and video kept for `user`, and one Yo for the plain ones, goes into the outbox
    /// of `client`, and is kept no more from that moment: a second tap or try never sends it twice, nor does Yo ending
    /// in between. What did not get there stays, and nothing goes that could not be written first (`YoError::Save`).
    /// None: nothing is kept (sent meanwhile, or by the tap before), so nothing goes, nor is it signed.
    pub fn queue_again(&self, user: String, client: Arc<YoClient>) -> Option<QueuedAgain> {
        let _one = self.again.lock().unwrap_or_else(PoisonError::into_inner);
        self.resolve(&client);
        let mut again = QueuedAgain { queued: false, events: Vec::new(), error: None };
        let contents = self.kept().now.contents(&user);
        for content in contents {
            let one = Again { kept: self, user: &user, content: &content, unwritten: AtomicBool::new(false) };
            let error = match client.once(SendTarget::Contact { id: user.clone() }, content.clone(), &one, false) {
                Ok(None) if one.unwritten.load(Ordering::Relaxed) => {
                    again.error.get_or_insert(YoError::Save { message: "undelivered".into() });
                    break;
                }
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

    /// Removed or blocked.
    pub fn forget(&self, user: String) {
        self.change(|kept| kept.forget(&user));
    }

    /// The contacts whose bar says "Not Delivered".
    pub fn users(&self) -> Vec<String> {
        self.kept().now.users()
    }

    /// What goes to `user` again (`queue_again`): each photo and video, and one Yo for the plain ones.
    pub fn contents(&self, user: String) -> Vec<MessageKind> {
        self.kept().now.contents(&user).into_iter().map(MessageKind::from).collect()
    }
}
