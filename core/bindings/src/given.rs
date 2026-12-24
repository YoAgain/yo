//! What the app got of the events the state holds for it: the one place that says so.
//!
//! The state is the only source. A step moves events into its `handed` and saves; there they stay until the app takes
//! note of them (`YoClient::acknowledge`), and a restart hands them out anew. Here is which of them a call brought to
//! the app. Each look at the inbox that ends well brings all that are there and were not brought yet (`YoClient::hand`),
//! whichever step moved them there and however that step ended: a call that fails says nothing about them, and the next
//! look has them. So no step has to look after events of its own, and none is brought twice. A call made for something
//! else (a send) brings only what its own steps received (`hand_own`): what a look beside it is about to bring is that
//! one's.

use super::*;

/// One client's, as long as it lives: only one process on a state is the app, the others are guests.
#[derive(Default)]
pub(crate) struct Given(Mutex<Vec<One>>);

struct One {
    event: Event,
    /// The app took note of it, and that is not saved: it may be in the state again, and is not brought again.
    noted: bool,
}

/// The most kept, the oldest go first: an app that never takes note of anything.
const KEPT: usize = 10_000;

impl Given {
    fn all(&self) -> MutexGuard<'_, Vec<One>> {
        self.0.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Of `held`, in its order, what was not brought yet: brought from now on. Two that are the same are two. `only`: of
    /// these alone.
    fn new_of(&self, held: Vec<Event>, mut only: Option<Vec<Event>>) -> Vec<Event> {
        let mut all = self.all();
        let known = all.len();
        let mut met = vec![false; known];
        for event in held {
            match (0..known).find(|i| !met[*i] && all[*i].event == event) {
                Some(i) => met[i] = true,
                None => {
                    if let Some(only) = &mut only {
                        let Some(at) = only.iter().position(|one| *one == event) else { continue };
                        only.swap_remove(at);
                    }
                    all.push(One { event, noted: false });
                }
            }
        }
        let new = all[known..].iter().map(|one| one.event.clone()).collect();
        let over = all.len().saturating_sub(KEPT);
        all.drain(..over);
        new
    }

    /// Whether `held` has some not brought yet.
    fn lacks(&self, held: &[Event]) -> bool {
        let all = self.all();
        let mut met = vec![false; all.len()];
        held.iter().any(|event| match (0..all.len()).find(|i| !met[*i] && all[*i].event == *event) {
            Some(i) => {
                met[i] = true;
                false
            }
            None => true,
        })
    }
}

/// The events the state holds as handed out.
fn held(c: &mut Client) -> Vec<Event> {
    let mut held = Vec::new();
    c.acknowledge_only(|event| {
        held.push(event.clone());
        false
    });
    held
}

impl YoClient {
    /// The end of a call that went well, and the last thing it does: what the app gets. `came`: what the call's steps
    /// handed out, which counts for a guest only (it holds the events for the app). The state not to be read now, or
    /// gone: an error, and nothing counts as brought.
    pub(crate) fn hand(&self, came: Vec<Event>) -> Result<Vec<YoEvent>, YoError> {
        let new = self.current(|c| if c.is_guest() { came } else { self.given.new_of(held(c), None) })?;
        Ok(new.into_iter().map(Into::into).collect())
    }

    /// `hand` for a call that is no look at the inbox: of what is there only `came`.
    pub(crate) fn hand_own(&self, came: Vec<Event>) -> Result<Vec<YoEvent>, YoError> {
        let new = self.current(|c| if c.is_guest() { came } else { self.given.new_of(held(c), Some(came)) })?;
        Ok(new.into_iter().map(Into::into).collect())
    }

    /// `hand_own` for a call that did what it is for, whatever becomes of the events: a Yo told as failed would be sent
    /// again. They come with the next call then.
    pub(crate) fn hand_after(&self, came: Vec<Event>) -> Vec<YoEvent> {
        self.hand_own(came).unwrap_or_default()
    }

    /// Whether the state holds something for the app that no call brought yet: a look at the inbox does not wait then.
    pub(crate) fn owes(&self) -> bool {
        self.current(|c| !c.is_guest() && self.given.lacks(&held(c))).unwrap_or(false)
    }

    /// The app took note of `events`: in the state no more. Not saved, or no turn to be had: they are not brought again,
    /// and `note_again` tries it later.
    pub(crate) fn noted(&self, events: Vec<YoEvent>) {
        {
            let mut all = self.given.all();
            for event in &events {
                let brought = all.iter_mut().find(|one| !one.noted && YoEvent::from(one.event.clone()) == *event);
                if let Some(one) = brought {
                    one.noted = true;
                }
            }
        }
        // Those of an earlier client of this state are not known here.
        let mut left = events;
        self.note(move |event| {
            let event = YoEvent::from(event.clone());
            left.iter().position(|noted| *noted == event).map(|at| left.swap_remove(at)).is_some()
        });
    }

    /// What the app took note of and is in the state still.
    pub(crate) fn note_again(&self) {
        if self.given.all().iter().any(|one| one.noted) {
            self.note(|_| false);
        }
    }

    fn note(&self, mut more: impl FnMut(&Event) -> bool) {
        let mut left: Vec<Event> =
            self.given.all().iter().filter(|one| one.noted).map(|one| one.event.clone()).collect();
        let noted = left.clone();
        let saved = self.with(|c| {
            c.acknowledge_only(|event| match left.iter().position(|noted| noted == event) {
                Some(at) => {
                    left.swap_remove(at);
                    // Named too, and once: not another one that is the same.
                    more(event);
                    true
                }
                None => more(event),
            })
        });
        if matches!(saved, Ok(true)) {
            let mut all = self.given.all();
            for event in noted {
                if let Some(at) = all.iter().position(|one| one.noted && one.event == event) {
                    all.remove(at);
                }
            }
        }
    }

    /// For tests: the app takes note of all it got.
    #[cfg(feature = "test-support")]
    pub fn acknowledge_all_for_tests(&self) {
        let got = self.given.all().iter().filter(|one| !one.noted).map(|one| one.event.clone().into()).collect();
        self.noted(got);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// What a look at the inbox put there is that look's, though a send ends first; what the send received is its own.
    #[test]
    fn a_send_brings_only_what_it_received() {
        let event = |user: &str| Event::DeviceAdded { user: user.into() };
        let given = Given::default();
        let held = vec![event("look"), event("send"), event("look")];
        assert_eq!(given.new_of(held.clone(), Some(vec![event("send"), event("gone")])), [event("send")]);
        assert!(given.lacks(&held));
        assert_eq!(given.new_of(held.clone(), None), [event("look"), event("look")]);
        assert!(!given.lacks(&held) && given.new_of(held, None).is_empty());
    }
}
