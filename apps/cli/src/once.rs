//! A command that must not be carried out twice has an id, also on its way to a listener. The client saves the id in the
//! account's state with what the command queues or makes, in one save (`Client::for_command`). Asked for again under its
//! id, by a CLI that got no answer because the process that had it ended, a command is answered by what became of it if
//! that save was made, and carried out if it was not.
//!
//! Every other command may simply run again (`already_so`).

use crate::commands::{self, Context};
use crate::{Failure, UNKNOWN};
use serde_json::{json, Value};
use std::collections::BTreeSet;
use std::sync::{Mutex, PoisonError};
use std::time::{Duration, Instant};

/// How long a second request waits for the first of its id, still under way here.
const UNDER_WAY: Duration = Duration::from_secs(120);
/// The longest id taken from outside.
const MAX_ID: usize = 128;

/// Whether a command does something anew each time it runs: what it sends, or the group it makes.
pub fn needs_id(command: &[String]) -> bool {
    let words: Vec<&str> = command.iter().map(String::as_str).collect();
    matches!(
        words.as_slice(),
        ["send" | "echo-probe" | "connect" | "decline" | "service-answer", ..] | ["groups", "create", ..]
    )
}

pub fn new_id() -> Result<String, Failure> {
    let mut bytes = [0u8; 16];
    getrandom::fill(&mut bytes).map_err(|e| Failure::new(e.to_string()))?;
    Ok(yo_core::state::hex(&bytes))
}

/// A request's `id`, if it has one: one that cannot be kept is refused, never left out.
pub fn id_of(request: &Value) -> Result<Option<String>, Failure> {
    match &request["id"] {
        Value::Null => Ok(None),
        Value::String(id) if !id.is_empty() && id.len() <= MAX_ID => Ok(Some(id.clone())),
        _ => Err(Failure::usage(format!("id: 1 to {MAX_ID} bytes of text"))),
    }
}

/// The outcome cannot be told: never carried out again on a guess.
pub fn unknown() -> Failure {
    Failure {
        code: UNKNOWN,
        error: "no answer: it may have been carried out or not; look before you run it again".into(),
        retryable: false,
    }
}

/// The ids under way in this process: a second request of one waits for the first.
#[derive(Default)]
pub struct UnderWay(Mutex<BTreeSet<String>>);

pub struct Turn<'a>(&'a UnderWay, &'a str);

impl UnderWay {
    pub fn turn<'a>(&'a self, id: &'a str) -> Result<Turn<'a>, Failure> {
        let started = Instant::now();
        while !self.0.lock().unwrap_or_else(PoisonError::into_inner).insert(id.to_owned()) {
            if started.elapsed() > UNDER_WAY {
                return Err(unknown());
            }
            std::thread::sleep(Duration::from_millis(20));
        }
        Ok(Turn(self, id))
    }
}

impl Drop for Turn<'_> {
    fn drop(&mut self) {
        self.0 .0.lock().unwrap_or_else(PoisonError::into_inner).remove(self.1);
    }
}

/// A command, under its id if it needs one (`context.id`).
pub fn run(context: &Context, command: &[String]) -> Result<Value, Failure> {
    let context = &Context { id: context.id.filter(|_| needs_id(command)), ..*context };
    die_at("begun");
    let became = context.id.and_then(|id| context.client().command(id));
    let outcome = match became {
        Some(became) => commands::done_before(context, command, became),
        None => commands::run(context, command),
    };
    die_at("carried out");
    outcome
}

/// What a command failed with that ran again because no answer came the first time: if it says that things are as asked
/// already, the first time did it. Only that very answer, never the hub's or the network's. A link used already is no
/// such answer: another may have used it, and it is about who gets into the account.
pub fn already_so(command: &[String], outcome: Result<Value, Failure>) -> Result<Value, Failure> {
    let Err(failure) = &outcome else { return outcome };
    let words: Vec<&str> = command.iter().map(String::as_str).collect();
    let (says, so) = match words.as_slice() {
        ["remove", _] => (commands::NO_FRIEND.to_owned(), json!({ "removed": true })),
        ["disconnect", _] => (commands::NOT_CONNECTED.to_owned(), json!({ "done": true })),
        ["devices", "remove", number] => match number.parse::<u8>() {
            Ok(number) => (commands::no_device(number), json!({ "removed": number })),
            Err(_) => return outcome,
        },
        ["link-approve", _]
            if failure.code == crate::FAILED
                && [commands::LINK_USED, commands::LINK_GONE].contains(&failure.error.as_str()) =>
        {
            return Err(Failure {
                error: "this link may have been used, by this command or by someone else: look at yo devices".into(),
                ..unknown()
            });
        }
        _ => return outcome,
    };
    match failure.code == crate::FAILED && !failure.retryable && failure.error == says {
        true => Ok(so),
        false => outcome,
    }
}

/// For the tests: the process ends as if killed when it comes to `at` (`YO_DIE_AT`). In no release.
pub fn die_at(at: &str) {
    #[cfg(debug_assertions)]
    if std::env::var("YO_DIE_AT").is_ok_and(|die| die == at) {
        // SAFETY: kill and getpid take no pointers.
        unsafe { libc::kill(libc::getpid(), libc::SIGKILL) };
    }
    #[cfg(not(debug_assertions))]
    let _ = at;
}

/// For the tests: a moment longer at `at` (`YO_LATE_AT`), for what another thread does just then. In no release.
pub fn late_at(at: &str) {
    #[cfg(debug_assertions)]
    if std::env::var("YO_LATE_AT").is_ok_and(|late| late == at) {
        std::thread::sleep(std::time::Duration::from_millis(500));
    }
    #[cfg(not(debug_assertions))]
    let _ = at;
}

/// For the tests: the account's database, which ends the process before or after the save that has a command's id.
#[cfg(debug_assertions)]
pub struct Dying(pub yo_core::statedb::DbStore);

#[cfg(debug_assertions)]
impl Dying {
    fn save(&self, state: &yo_core::state::State, save: impl FnOnce() -> Result<(), String>) -> Result<(), String> {
        static SAVED: Mutex<Option<BTreeSet<String>>> = Mutex::new(None);
        let ids: BTreeSet<String> = state.commands.keys().cloned().collect();
        // Not those of a run before, there with the first save.
        let new = (SAVED.lock().unwrap().replace(ids.clone())).is_some_and(|saved| !ids.is_subset(&saved));
        if new {
            die_at("before the save");
        }
        let result = save();
        if new {
            die_at("after the save");
        }
        result
    }
}

#[cfg(debug_assertions)]
impl yo_core::Store<yo_core::Content> for Dying {
    fn save_state(&self, state: &yo_core::state::State, records: yo_core::signal::Entries) -> Result<(), String> {
        self.save(state, || self.0.save_state(state, records))
    }

    fn save_records(&self, state: &yo_core::state::State, records: &yo_core::signal::Records) -> Result<(), String> {
        self.save(state, || self.0.save_records(state, records))
    }

    fn backing_id(&self) -> Option<usize> {
        yo_core::Store::<yo_core::Content>::backing_id(&self.0)
    }

    fn file(&self) -> Option<String> {
        yo_core::Store::<yo_core::Content>::file(&self.0)
    }

    fn trail(&self, user: &str) -> Result<Option<yo_core::state::Trail>, String> {
        yo_core::Store::<yo_core::Content>::trail(&self.0, user)
    }

    fn backable(&self) -> Option<std::sync::Arc<yo_core::statedb::StateDb>> {
        yo_core::Store::<yo_core::Content>::backable(&self.0)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn words(command: &str) -> Vec<String> {
        command.split(' ').map(str::to_owned).collect()
    }

    #[test]
    fn already_so_is_only_the_very_answer_that_says_it() {
        let failed = |code, retryable, error: &str| Err(Failure { code, retryable, error: error.into() });
        let ok = |command: &str, outcome| already_so(&words(command), outcome).is_ok();
        assert!(ok("remove alice", failed(crate::FAILED, false, commands::NO_FRIEND)));
        assert!(ok("disconnect svc", failed(crate::FAILED, false, commands::NOT_CONNECTED)));
        assert!(ok("devices remove 3", failed(crate::FAILED, false, &commands::no_device(3))));
        // Who used the link cannot be told: never a success.
        for error in [commands::LINK_USED, commands::LINK_GONE] {
            let used = already_so(&words("link-approve yo:x"), failed(crate::FAILED, false, error)).unwrap_err();
            assert_eq!((used.code, used.retryable), (UNKNOWN, false));
            assert!(used.error.contains("yo devices"), "{}", used.error);
        }
        let gone = already_so(&words("link-approve yo:x"), failed(crate::GONE, false, "replaced")).unwrap_err();
        assert_eq!(gone.code, crate::GONE);
        assert!(!ok("devices remove 3", failed(crate::FAILED, false, &commands::no_device(4))));
        assert!(!ok("block alice", failed(crate::FAILED, false, commands::NO_FRIEND)));
        for code in [crate::GONE, crate::UNAUTHORIZED, crate::USAGE] {
            assert!(!ok("remove alice", failed(code, false, commands::NO_FRIEND)));
        }
        assert!(!ok("remove alice", failed(crate::FAILED, true, commands::NO_FRIEND)));
        assert!(!ok("remove alice", failed(crate::FAILED, false, "network: no answer")));
    }

    #[test]
    fn an_id_that_cannot_be_kept_is_refused() {
        assert!(matches!(id_of(&json!({})), Ok(None)) && matches!(id_of(&json!(["send"])), Ok(None)));
        assert!(matches!(id_of(&json!({ "id": "x".repeat(MAX_ID) })), Ok(Some(_))));
        for bad in [json!(""), json!("x".repeat(MAX_ID + 1)), json!(7), json!(["a"])] {
            assert_eq!(id_of(&json!({ "id": bad })).err().map(|f| f.code), Some(crate::USAGE));
        }
    }

    #[test]
    fn a_second_request_of_an_id_waits_for_the_first() {
        let under_way = UnderWay::default();
        let first = under_way.turn("a").unwrap();
        let _other = under_way.turn("b").unwrap();
        std::thread::scope(|scope| {
            let second = scope.spawn(|| drop(under_way.turn("a").unwrap()));
            std::thread::sleep(Duration::from_millis(60));
            assert!(!second.is_finished());
            drop(first);
        });
        drop(under_way.turn("a").unwrap());
    }
}
