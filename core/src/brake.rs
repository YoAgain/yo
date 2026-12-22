//! A listener's brake: a long poll answered at once with nothing for the app is asked again at once only so often. A
//! few in a row are usual (receipts, an envelope sent again, a hub restarting); without end they are a fault here or at
//! the hub, and must not become a flood of requests. It holds up nothing a person waits for: whatever brought
//! something frees it, and a push, the app opened or a Yo sent passes it at once (`pass`).

use std::sync::{Condvar, Mutex, MutexGuard, PoisonError};
use std::time::{Duration, Instant};

/// Answered sooner than this, a long poll did not wait.
const AT_ONCE: Duration = Duration::from_secs(1);
/// So many are free, and one more every `EVERY`: also the longest a braked listener waits.
const FREE: u32 = 20;
const EVERY: Duration = Duration::from_secs(1);

#[derive(Default)]
pub struct Brake {
    state: Mutex<State>,
    passed: Condvar,
}

#[derive(Default)]
struct State {
    /// When every free one is there again; none used: none, or in the past.
    full_at: Option<Instant>,
    /// `pass`, since the last wait.
    pass: bool,
}

impl State {
    fn answered(&mut self, began: Instant, now: Instant, progress: bool) {
        if progress {
            self.full_at = None;
        } else if now.duration_since(began) < AT_ONCE {
            // No more than all of them used up: those let past (`pass`) must not add up to a longer wait.
            let used = self.full_at.map_or(now, |at| at.max(now)) + EVERY;
            self.full_at = Some(used.min(now + EVERY * FREE));
        }
    }

    fn pause(&self, now: Instant) -> Duration {
        self.full_at.map_or(Duration::ZERO, |at| at.saturating_duration_since(now).saturating_sub(EVERY * (FREE - 1)))
    }
}

impl Brake {
    fn state(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Before a long poll: returns when it may go, at once unless too many came back at once with nothing.
    pub fn wait(&self) {
        let mut state = self.state();
        let until = Instant::now() + state.pause(Instant::now());
        while !state.pass {
            let left = until.saturating_duration_since(Instant::now());
            if left.is_zero() {
                break;
            }
            state = self.passed.wait_timeout(state, left).unwrap_or_else(PoisonError::into_inner).0;
        }
        state.pass = false;
    }

    /// A long poll begun at `began` was answered now; `progress`: it brought something.
    pub fn answered(&self, began: Instant, progress: bool) {
        self.state().answered(began, Instant::now(), progress);
    }

    /// A push came, the app was opened, a Yo sent: the long poll that waits goes now, else the next one.
    pub fn pass(&self) {
        self.state().pass = true;
        self.passed.notify_all();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Long polls in a row, each answered after `took`, for `time`: how many.
    fn polls(took: Duration, time: Duration, progress: bool) -> u32 {
        let (mut brake, start) = (State::default(), Instant::now());
        let (mut now, mut asked) = (start, 0);
        while now < start + time {
            now += brake.pause(now);
            let began = now;
            now += took;
            brake.answered(began, now, progress);
            asked += 1;
        }
        asked
    }

    /// As many empty answers at once as make the next long poll wait.
    fn braked() -> Brake {
        let brake = Brake::default();
        for _ in 0..FREE + 5 {
            brake.answered(Instant::now(), false);
        }
        let pause = brake.state().pause(Instant::now());
        assert!(pause > EVERY / 2 && pause <= EVERY, "{pause:?}");
        brake
    }

    #[test]
    fn answers_at_once_with_nothing_are_slowed_down_and_nothing_else_is() {
        let (quick, minute) = (Duration::from_millis(3), Duration::from_secs(60));
        let asked = polls(quick, minute, false);
        assert!((FREE..=FREE + 61).contains(&asked), "{asked}");
        assert_eq!(polls(Duration::from_millis(100), minute, true), 600, "each brought something");
        assert_eq!(polls(Duration::from_secs(25), minute * 60, false), 144, "each waited");
    }

    #[test]
    fn a_listener_in_a_run_waits_no_longer_than_one_step() {
        let (mut brake, mut now) = (State::default(), Instant::now());
        for _ in 0..1000 {
            let pause = brake.pause(now);
            assert!(pause <= EVERY, "{pause:?}");
            now += pause;
            brake.answered(now, now, false);
        }
    }

    #[test]
    fn those_let_past_do_not_add_up_to_a_longer_wait() {
        let brake = braked();
        for _ in 0..100 {
            brake.pass();
            brake.wait();
            brake.answered(Instant::now(), false);
        }
        assert!(brake.state().pause(Instant::now()) <= EVERY);
    }

    #[test]
    fn whatever_came_frees_it() {
        let brake = braked();
        brake.answered(Instant::now(), true);
        assert_eq!(brake.state().pause(Instant::now()), Duration::ZERO);
    }

    #[test]
    fn a_push_an_opened_app_or_a_yo_sent_passes_it_at_once() {
        let brake = braked();
        std::thread::scope(|scope| {
            let waiting = scope.spawn(|| {
                let began = Instant::now();
                brake.wait();
                began.elapsed()
            });
            std::thread::sleep(Duration::from_millis(100));
            assert!(!waiting.is_finished(), "braked");
            brake.pass();
            assert!(waiting.join().unwrap() < Duration::from_millis(600));
        });
        // Just before the wait: it counts as well.
        brake.pass();
        let began = Instant::now();
        brake.wait();
        assert!(began.elapsed() < Duration::from_millis(500));
        assert!(brake.state().pause(Instant::now()) > Duration::ZERO, "passed once, not freed");
    }
}
