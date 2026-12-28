//! Devices › Remove: a device is off the list at the tap, and its removal goes on by itself, one after the other, until
//! the hub's own list says what became of it.

use crate::product::product_problem_of;
use crate::{device_id, locked, YoClient, YoDevice, YoError};
use std::collections::HashMap;
use std::sync::Mutex;
use std::time::{Duration, Instant};
use yo_ui::Problem;

/// What became of a try to take a device out (`take_out_device`).
#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum YoTakenOut {
    /// The hub no longer has it.
    Gone,
    /// The hub, asked again, still lists it, and why the try failed.
    Listed { problem: Problem },
    /// The hub could not be asked: it may be gone or not.
    Unknown,
}

#[uniffi::export]
impl YoClient {
    /// One try to take out the device `own_devices` listed with this number and registration (a number is given again to
    /// another device). An answer lost says nothing: what counts is the hub's list, asked again. An error is only about
    /// this device or client (`Replaced`, `Closed`, `State`).
    pub fn take_out_device(&self, number: u8, created_at_ms: u64) -> Result<YoTakenOut, YoError> {
        let listed = || match self.own_devices() {
            Ok(devices) => Ok(Some(devices.iter().any(|d| device_id(d) == (number, created_at_ms)))),
            Err(error) => own(error).map(|_| None),
        };
        match listed()? {
            Some(true) => {}
            Some(false) => return Ok(YoTakenOut::Gone),
            None => return Ok(YoTakenOut::Unknown),
        }
        let Some(problem) = self.not_removed(number)? else { return Ok(YoTakenOut::Gone) };
        Ok(match listed()? {
            Some(true) => YoTakenOut::Listed { problem },
            Some(false) => YoTakenOut::Gone,
            None => YoTakenOut::Unknown,
        })
    }
}

impl YoClient {
    /// `remove_device`, and why it failed. The core names no more than the status of a refusal; a `409` to a device
    /// without the vault is the hub's `409 vault` (Oy spec 2.6): only a device in it takes one out. It looks then whether
    /// another device has let it in, and else offers itself anew, to be let in once Yo is opened there.
    fn not_removed(&self, number: u8) -> Result<Option<Problem>, YoError> {
        let try_it = || match self.remove_device(number) {
            Ok(()) => Ok(None),
            Err(error) => own(error).map(Some),
        };
        let mut refused = try_it()?;
        if matches!(refused, Some(YoError::Refused { status: 409 })) && !self.has_vault() {
            if let Err(error) = self.vault_sync() {
                own(error)?;
            }
            if !self.has_vault() {
                return Ok(Some(Problem::OpenOtherDevice));
            }
            refused = try_it()?;
        }
        Ok(refused.as_ref().map(product_problem_of))
    }
}

/// `Err` for what no other try changes.
fn own(error: YoError) -> Result<YoError, YoError> {
    match error {
        YoError::Replaced | YoError::Closed | YoError::State => Err(error),
        other => Ok(other),
    }
}

/// The pauses after a try that left the device listed; after the last of them it failed.
const LISTED_PAUSES: [u64; 3] = [1_000, 3_000, 8_000];
/// The longest pause while the hub is not reached; there is no last one.
const UNKNOWN_MOST: u64 = 30_000;
/// How long a device just taken out stays hidden from a list asked for before that.
const GONE_FOR: Duration = Duration::from_secs(60);

type Id = (u8, u64);

/// A removal to try now.
#[derive(Clone, Debug, PartialEq, Eq, uniffi::Record)]
pub struct YoRemoval {
    pub number: u8,
    pub created_at_ms: u64,
    pub name: String,
}

/// One that did not happen: the device is still the account's.
#[derive(Clone, Debug, PartialEq, Eq, uniffi::Record)]
pub struct YoRemovalFailed {
    pub removal: YoRemoval,
    /// None: it failed before Yo was last closed, and why is not kept.
    pub problem: Option<Problem>,
}

#[derive(Debug)]
struct Entry {
    removal: YoRemoval,
    listed: usize,
    unknown: u32,
    failed: Option<Option<Problem>>,
    told: bool,
}

/// The removals of one account, in the order tapped. The app saves `saved` after each change and opens it again with it.
#[derive(uniffi::Object)]
pub struct DeviceRemovals {
    user: String,
    now: Mutex<(Vec<Entry>, HashMap<Id, Instant>)>,
}

#[uniffi::export]
impl DeviceRemovals {
    /// With what was `saved` for `user`; another account's is not taken up.
    #[uniffi::constructor]
    pub fn open(user: String, saved: Option<String>) -> std::sync::Arc<Self> {
        let saved = saved.unwrap_or_default();
        let mut lines = saved.lines();
        let entries = match lines.next() == Some(user.as_str()) {
            true => lines.filter_map(entry_of).collect(),
            false => Vec::new(),
        };
        DeviceRemovals { user, now: Mutex::new((entries, HashMap::new())) }.into()
    }

    /// To be kept; none: nothing is under way or untold.
    pub fn saved(&self) -> Option<String> {
        let now = locked(&self.now);
        let kept: Vec<String> = now.0.iter().filter(|e| !e.told).map(line_of).collect();
        (!kept.is_empty()).then(|| format!("{}\n{}", self.user, kept.join("\n")))
    }

    /// The person confirmed it: also one that failed before, tried anew. `name`: as the list shows it.
    pub fn add(&self, number: u8, created_at_ms: u64, name: String) {
        let removal = YoRemoval { number, created_at_ms, name };
        let mut now = locked(&self.now);
        if now.0.iter().any(|e| id(e) == (number, created_at_ms) && e.failed.is_none()) {
            return;
        }
        now.0.retain(|e| id(e) != (number, created_at_ms));
        now.0.push(Entry { removal, listed: 0, unknown: 0, failed: None, told: false });
    }

    /// The next to try; none: all are through.
    pub fn next(&self) -> Option<YoRemoval> {
        locked(&self.now).0.iter().find(|e| e.failed.is_none()).map(|e| e.removal.clone())
    }

    /// What became of a try, and how long to wait (ms) before the next one.
    pub fn tried(&self, removal: YoRemoval, taken: YoTakenOut) -> u64 {
        let which = (removal.number, removal.created_at_ms);
        let mut now = locked(&self.now);
        let Some(at) = now.0.iter().position(|e| id(e) == which) else { return 0 };
        let entry = &mut now.0[at];
        match taken {
            YoTakenOut::Gone => {
                now.0.remove(at);
                now.1.insert(which, Instant::now());
                0
            }
            YoTakenOut::Unknown => {
                entry.unknown += 1;
                (1_000u64 << entry.unknown.min(5)).min(UNKNOWN_MOST)
            }
            YoTakenOut::Listed { problem } => {
                entry.unknown = 0;
                entry.listed += 1;
                match LISTED_PAUSES.get(entry.listed - 1) {
                    Some(pause) => *pause,
                    None => {
                        entry.failed = Some(Some(problem));
                        0
                    }
                }
            }
        }
    }

    /// The devices to show of those the hub lists: none whose removal is under way, or was through a moment ago (the
    /// list may have been asked for before that). By registration, never by the number alone.
    pub fn shown(&self, devices: Vec<YoDevice>) -> Vec<YoDevice> {
        let now = locked(&self.now);
        let hidden = |d: &YoDevice| {
            let which = device_id(d);
            now.0.iter().any(|e| id(e) == which && e.failed.is_none())
                || now.1.get(&which).is_some_and(|at| at.elapsed() < GONE_FOR)
        };
        devices.into_iter().filter(|d| !hidden(d)).collect()
    }

    /// Whether it was taken out a moment ago: a list kept from before that drops it now.
    pub fn gone(&self, number: u8, created_at_ms: u64) -> bool {
        locked(&self.now).1.contains_key(&(number, created_at_ms))
    }

    /// Whether this listed device's removal failed.
    pub fn failed(&self, number: u8, created_at_ms: u64) -> bool {
        locked(&self.now).0.iter().any(|e| id(e) == (number, created_at_ms) && e.failed.is_some())
    }

    /// The names of those still under way once the hub could not be reached for one: said, as none of it is sure yet.
    pub fn waiting(&self) -> Vec<String> {
        let now = locked(&self.now);
        let under_way = || now.0.iter().filter(|e| e.failed.is_none());
        match under_way().any(|e| e.unknown > 0) {
            true => under_way().map(|e| e.removal.name.clone()).collect(),
            false => Vec::new(),
        }
    }

    /// Failed, and the person has not seen it yet.
    pub fn untold(&self) -> Vec<YoRemovalFailed> {
        let failed = |e: &Entry| e.failed.map(|problem| YoRemovalFailed { removal: e.removal.clone(), problem });
        locked(&self.now).0.iter().filter(|e| !e.told).filter_map(failed).collect()
    }

    /// The person saw which failed.
    pub fn told(&self) {
        locked(&self.now).0.iter_mut().filter(|e| e.failed.is_some()).for_each(|e| e.told = true);
    }
}

fn id(entry: &Entry) -> Id {
    (entry.removal.number, entry.removal.created_at_ms)
}

fn line_of(entry: &Entry) -> String {
    let YoRemoval { number, created_at_ms, name } = &entry.removal;
    let state = if entry.failed.is_some() { "failed" } else { "due" };
    format!("{number} {created_at_ms} {state} {}", name.replace(['\n', '\r'], " "))
}

fn entry_of(line: &str) -> Option<Entry> {
    let mut parts = line.splitn(4, ' ');
    let (number, created_at_ms) = (parts.next()?.parse().ok()?, parts.next()?.parse().ok()?);
    let failed = (parts.next()? == "failed").then_some(None);
    let removal = YoRemoval { number, created_at_ms, name: parts.next()?.to_owned() };
    Some(Entry { removal, listed: 0, unknown: 0, failed, told: false })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn device(number: u8, created_at_ms: u64) -> YoDevice {
        YoDevice { number, created_at_ms, last_seen_ms: 0, app: "ios/1".into(), name: None }
    }

    fn shown(removals: &DeviceRemovals, listed: &[(u8, u64)]) -> Vec<Id> {
        let devices = listed.iter().map(|(number, at)| device(*number, *at)).collect();
        removals.shown(devices).iter().map(device_id).collect()
    }

    const LISTED: YoTakenOut = YoTakenOut::Listed { problem: Problem::NoConnection };

    /// Several tapped one after the other: each goes in its turn, and no list, however old, shows one again.
    #[test]
    fn several_go_in_order_and_none_comes_back_by_an_old_list() {
        let removals = DeviceRemovals::open("me".into(), None);
        let all = [(1, 1), (2, 2), (3, 3), (4, 4)];
        for number in 2..=4 {
            removals.add(number, number.into(), format!("PHONE {number}"));
            removals.add(number, number.into(), "tapped twice".into());
        }
        assert_eq!(shown(&removals, &all), [(1, 1)]);
        for number in 2..=4 {
            let next = removals.next().unwrap();
            assert_eq!((next.number, next.name.clone()), (number, format!("PHONE {number}")));
            assert_eq!(removals.tried(next, YoTakenOut::Gone), 0);
            assert_eq!(shown(&removals, &all), [(1, 1)], "asked for before it went");
        }
        assert_eq!((removals.next(), removals.saved()), (None, None));
        assert_eq!(shown(&removals, &[(1, 1), (2, 9)]), [(1, 1), (2, 9)], "another device with the number");
    }

    /// The hub not reached is no error, however often: said to be under way, tried again.
    #[test]
    fn a_hub_not_reached_is_no_failure() {
        let removals = DeviceRemovals::open("me".into(), None);
        removals.add(2, 2, "PHONE".into());
        assert!(removals.waiting().is_empty(), "off the list, nothing more said");
        for pause in [2_000, 4_000, 8_000, 16_000, 30_000, 30_000, 30_000] {
            let next = removals.next().unwrap();
            assert_eq!(removals.tried(next, YoTakenOut::Unknown), pause);
            assert_eq!(removals.waiting(), ["PHONE"]);
            assert!(shown(&removals, &[(2, 2)]).is_empty() && removals.untold().is_empty());
        }
        assert_eq!(removals.tried(removals.next().unwrap(), YoTakenOut::Gone), 0);
        assert!(removals.waiting().is_empty());
    }

    /// Still listed after patience: it failed, comes back, and is told until seen, also after a restart; the next goes on.
    #[test]
    fn one_still_listed_comes_back_and_is_told_until_seen() {
        let removals = DeviceRemovals::open("me".into(), None);
        removals.add(2, 2, "OLD PHONE".into());
        removals.add(3, 3, "TABLET".into());
        for pause in [1_000, 3_000, 8_000, 0] {
            assert!(shown(&removals, &[(2, 2)]).is_empty() && removals.untold().is_empty());
            assert_eq!(removals.tried(removals.next().unwrap(), LISTED), pause);
        }
        assert_eq!(shown(&removals, &[(2, 2), (3, 3)]), [(2, 2)]);
        assert!(removals.failed(2, 2) && !removals.failed(2, 9) && !removals.failed(3, 3));
        assert_eq!(removals.untold()[0].problem, Some(Problem::NoConnection));
        assert_eq!(removals.next().unwrap().number, 3, "the next goes on");

        let again = DeviceRemovals::open("me".into(), removals.saved());
        assert_eq!(again.untold().iter().map(|f| f.removal.name.as_str()).collect::<Vec<_>>(), ["OLD PHONE"]);
        assert_eq!(again.next().unwrap().name, "TABLET", "goes on after a restart");
        again.told();
        assert!(again.untold().is_empty() && again.failed(2, 2));
        again.tried(again.next().unwrap(), YoTakenOut::Gone);
        assert_eq!(again.saved(), None);

        again.add(2, 2, "OLD PHONE".into());
        assert!(!again.failed(2, 2) && again.next().is_some(), "tapped again: tried anew");
        assert_eq!(DeviceRemovals::open("other".into(), again.saved()).next(), None, "another account's");
    }
}
