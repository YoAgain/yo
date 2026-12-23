//! What nobody got (`yo_core::undelivered`), for the app, which gives it a file. Each thing kept has a number, which goes
//! into the client's state in the very save that has it in the outbox again (`Client::for_command`): that state alone says
//! what went, whatever the file has. The file is written with every change, under the lock it was made under.

use super::{events, Client, MessageKind, SendTarget, YoClient, YoError, YoEvent};
use oy_client::AppContent;
use std::collections::HashSet;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use yo_core::undelivered::{Again, Undelivered};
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
    /// The user id of the account it is of.
    of: String,
    kept: Mutex<Kept>,
    file: Arc<dyn UndeliveredFile>,
}

/// What `queue_again` did: then `deliver` or `send_as_request`. The `error` is of the first that did not go, or of
/// one that waits for their key or update (`product_wait_of`).
#[derive(uniffi::Record)]
pub struct QueuedAgain {
    pub queued: bool,
    pub events: Vec<YoEvent>,
    pub error: Option<YoError>,
}

impl YoUndelivered {
    fn kept(&self) -> MutexGuard<'_, Kept> {
        self.kept.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// The one way anything changes: with its file. True: the file has it all, also what an earlier write did not take.
    fn change(&self, change: impl FnOnce(&mut Undelivered)) -> bool {
        let mut kept = self.kept();
        change(&mut kept.now);
        let now = kept.now.save(&self.of);
        if now == kept.written {
            return true;
        }
        let written = self.file.write(now.clone());
        if written {
            kept.written = now;
        }
        written
    }

    /// What the outbox has by its number is off here, and off the file.
    fn settle_queued(&self, client: &YoClient) -> Result<(), YoError> {
        let all = self.kept().now.all();
        let there: Vec<_> =
            client.look(|c| all.into_iter().filter(|(_, one)| c.command(&one.id).is_some()).collect::<Vec<_>>())?;
        self.went(client, &there)?.then_some(()).ok_or_else(|| YoError::Save { message: "undelivered".into() })
    }

    /// `there` are in the outbox. What each went for is acknowledged first: were it off the file before, the event of an
    /// older one would bring it back under another number, to go a second time. Whether the file has it all.
    fn went(&self, client: &YoClient, there: &[(String, Again)]) -> Result<bool, YoError> {
        if !there.is_empty() {
            ended_unheard(client, there)?;
        }
        Ok(self.change(|kept| kept.queued(|id| there.iter().any(|(_, one)| one.id == id))))
    }

    /// The core forgets a number after an hour, but only as it takes a new one (`the_core_keeps_a_number_until_the_next`),
    /// and the apps' only ones are taken here: whatever is there already is off the file first, and its event
    /// acknowledged, or no new one is taken.
    fn ready(&self, client: &YoClient) -> Result<(), YoError> {
        self.settle_queued(client)?;
        ended_unheard(client, &[]).map(drop)
    }

    /// `again` into the outbox under its number, for the next `deliver` where a session is in place. None: it is not kept
    /// any more or there already (another tap), nothing goes.
    fn queue(&self, client: &YoClient, user: &str, again: &Again) -> Result<Option<Vec<YoEvent>>, YoError> {
        let due = |c: &Client| self.kept().now.ids().contains(&again.id) && c.command(&again.id).is_none();
        let begin = |c: &mut Client| {
            due(c).then(|| c.for_command(Some(&again.id), |c| c.send_begin(user, again.content.clone())))
        };
        let mut received = Vec::new();
        let mut begun = client.with(begin)?;
        if let Some(None) = begun {
            received = client.with(|c| c.open_chat(user))??.1;
            begun = match client.with(begin) {
                Ok(begun) => begun,
                Err(error) => return client.failed_after(received, error),
            };
        }
        match begun {
            None => {
                client.keep(received);
                return Ok(None);
            }
            Some(Some(deliveries)) => yo_core::shared::Locked::forget(client, &deliveries),
            Some(None) => {
                let sent = client
                    .with(|c| due(c).then(|| c.for_command(Some(&again.id), |c| c.send(user, again.content.clone()))));
                match sent.and_then(|sent| Ok(sent.transpose()?)) {
                    Ok(Some(sent)) => received.extend(sent),
                    Ok(None) => {
                        client.keep(received);
                        return Ok(None);
                    }
                    Err(error) => return client.failed_after(received, error),
                }
            }
        }
        Ok(Some(events(Ok(received))?))
    }

    /// Of `users`, those whose later Yo the hub has: none waits, and none ended whose event the app did not take yet.
    fn reached(client: &YoClient, users: Vec<String>) -> Vec<String> {
        let gone = |user: &String| client.send_waits(SendTarget::Contact { id: user.clone() }).is_none();
        let gone: Vec<String> = users.into_iter().filter(gone).collect();
        if gone.is_empty() {
            return gone;
        }
        let Ok(ended) = ended_unheard(client, &[]) else { return Vec::new() };
        gone.into_iter().filter(|user| !ended.contains(user)).collect()
    }
}

/// The core's number for a widget's tap, apart from those of `queue_again`.
fn tap(number: &str) -> String {
    format!("tap {number}")
}

/// Whose Yos ended (`Event::NotSent`) as the app is still to hear: handed out and not acknowledged, or kept for it by
/// another process. One that went again since (its event came, the acknowledgement did not) is acknowledged here, with
/// the older ones it went for too (plain Yos go again as one); `sent`, by user: those went, their own events may be
/// acknowledged already.
fn ended_unheard(client: &YoClient, sent: &[(String, Again)]) -> Result<HashSet<String>, YoError> {
    let (new, ended) = client.with(|c| {
        let new = c.saved_for_app()?;
        let mut ended = Vec::new();
        c.acknowledge_only(|event| {
            if let Event::NotSent { user, group: None, sent_at_ms, content } = event {
                let media = content.media().map(|m| m.id);
                let id = Again::new(user, *sent_at_ms, content.clone()).id;
                ended.push(((user.clone(), media), *sent_at_ms, id, event.clone()));
            }
            false
        });
        let mut went: Vec<_> = ended
            .iter()
            .filter(|(.., id, _)| c.command(id).is_some())
            .map(|(what, at, ..)| (what.clone(), *at))
            .collect();
        went.extend(sent.iter().map(|(user, one)| ((user.clone(), one.content.media().map(|m| m.id)), one.at)));
        let (again, ended): (Vec<_>, Vec<_>) =
            ended.into_iter().partition(|(what, at, ..)| went.iter().any(|(gone, until)| gone == what && at <= until));
        if !again.is_empty() {
            c.acknowledge_only(|event| again.iter().any(|(.., heard)| heard == event));
        }
        Ok::<_, YoError>((new, ended.into_iter().map(|((user, _), ..)| user).collect()))
    })??;
    // The app gets them with its next look.
    client.keep(new);
    Ok(ended)
}

#[uniffi::export]
impl YoUndelivered {
    /// `saved`: the file as it is; one of another account than `of` (a user id) counts for nothing, and the next `took`
    /// writes over it.
    #[uniffi::constructor]
    pub fn new(saved: Option<Vec<u8>>, of: String, file: Arc<dyn UndeliveredFile>, now_ms: u64) -> Arc<Self> {
        let mut now = saved.as_ref().map(|saved| Undelivered::read(saved, &of)).unwrap_or_default();
        let written = saved.unwrap_or_else(|| now.save(&of));
        now.expire(now_ms);
        Arc::new(Self { of, kept: Mutex::new(Kept { now, written }), file })
    }

    /// Whether a round without events has anything to do here (`took`): something is kept, or not written yet.
    pub fn due(&self) -> bool {
        let kept = self.kept();
        !kept.now.users().is_empty() || kept.now.save(&self.of) != kept.written
    }

    /// Every batch of events, before they are acknowledged; then what went again, is over or too old goes, by the outbox
    /// of `client`. An own Yo from another device counts as a later one; a group's member who did not get one is not told
    /// (SPEC). False: not written, a `NotSent` is to come again.
    pub fn took(&self, events: Vec<YoEvent>, client: Arc<YoClient>, now_ms: u64) -> bool {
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
        // Asked without the lock: `queue` takes it within the client's. Not to be asked now: the next time.
        _ = self.settle_queued(&client);
        let later = self.kept().now.later();
        let over = Self::reached(&client, later);
        self.change(|kept| kept.settle(|user| !over.iter().any(|gone| gone == user)))
    }

    /// The user sent something else to `user` (the core took it).
    pub fn sent(&self, user: String) {
        self.change(|kept| kept.sent(&user));
    }

    /// "Not Delivered", decided: each photo and video kept for `user`, and one Yo for the plain ones, goes into the outbox
    /// of `client`, once: its number is saved with it there, so no second tap or try sends it twice, nor does Yo ending in
    /// between. What did not get there stays. None: nothing is kept (sent meanwhile, or by the tap before), so nothing
    /// goes, nor is it signed.
    pub fn queue_again(&self, user: String, client: Arc<YoClient>) -> Option<QueuedAgain> {
        client.brake.pass();
        let mut again = QueuedAgain { queued: false, events: Vec::new(), error: None };
        if let Err(error) = self.ready(&client) {
            again.error = Some(error);
            return Some(again);
        }
        let all = self.kept().now.again(&user);
        for one in all {
            let sent = self.queue(&client, &user, &one);
            let there = client.look(|c| c.command(&one.id).is_some()).unwrap_or(false);
            if there || matches!(sent, Ok(Some(_))) {
                // Not acknowledged or not written: its number says it the next time (`settle_queued`).
                _ = self.went(&client, &[(user.clone(), one.clone())]);
            }
            match sent {
                Ok(None) => {}
                Ok(Some(events)) => {
                    again.queued = true;
                    again.events.extend(events);
                }
                Err(error) => {
                    // There, for their key or their update: the others go there too.
                    again.queued |= there;
                    let held = there && matches!(error, YoError::Unconfirmed);
                    again.error.get_or_insert(if held { YoError::Held } else { error });
                    if !there {
                        break;
                    }
                }
            }
        }
        (again.queued || again.error.is_some()).then_some(again)
    }

    /// `YoClient::send` for a Yo whose sender may run anew without knowing how far it came (Android's work of a widget
    /// tap: stopped, or Yo ended in it). Its `number` is saved with the Yo in the outbox. None: it is or was there, nothing
    /// goes. The core knows it for an hour at least. Where none may be taken now (`ready`) nothing goes: without its number
    /// the next try would send it a second time. The error is the one met: by it the app waits or asks (`yo_goes_later`).
    pub fn send_numbered(
        &self,
        target: SendTarget,
        kind: MessageKind,
        number: String,
        client: Arc<YoClient>,
    ) -> Result<Option<Vec<YoEvent>>, YoError> {
        let number = tap(&number);
        if client.look(|c| c.command(&number).is_some())? {
            return Ok(None);
        }
        self.ready(&client)?;
        client.send_as(target, kind, Some(&number)).map(Some)
    }

    /// Whether the Yo of `send_numbered` with `number` is or was in the outbox, as far as the core still knows: the number
    /// may be there long after its hour. Only reads.
    pub fn has_tap(&self, number: String, client: Arc<YoClient>) -> bool {
        client.look(|c| c.command(&tap(&number)).is_some()).unwrap_or(false)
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
        self.kept().now.again(&user).into_iter().map(|again| again.content.into()).collect()
    }
}
