//! Per-install tracking of this install's own device registration, so re-registering cleans up a previous
//! never-fetched device of the same account without touching any fetched device or another install's device.

use crate::{Client, Error};
use serde::{Deserialize, Serialize};
use std::fmt::Write;
use std::path::Path;

/// One install's record of its latest registration and the keys of previous never-fetched devices still to remove
/// (keys, not numbers: the hub gives a number again to another device).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct OwnDeviceRecord {
    pub user_id: String,
    pub device_key: String,
    pub fetched: bool,
    #[serde(default)]
    pub pending_remove: Vec<String>,
}

/// Encodes a device key as lowercase hex.
pub fn device_key_hex(id: &[u8]) -> String {
    let mut out = String::with_capacity(id.len() * 2);
    for b in id {
        let _ = write!(out, "{b:02x}");
    }
    out
}

/// A device key from its hex, if it is one.
pub fn device_key_of(hex: &str) -> Option<[u8; 32]> {
    if hex.len() != 64 || !hex.is_ascii() {
        return None;
    }
    let mut key = [0; 32];
    for (i, byte) in key.iter_mut().enumerate() {
        *byte = u8::from_str_radix(&hex[2 * i..2 * i + 2], 16).ok()?;
    }
    Some(key)
}

impl OwnDeviceRecord {
    /// Updates the install's record after a registration of `user_id` succeeded. A previous device of the same account
    /// that never fetched is queued for best-effort removal, by its key.
    pub fn on_registered(prev: Option<Self>, user_id: &str, device_key: &str) -> Self {
        let mut pending = Vec::new();
        if let Some(p) = prev.filter(|p| p.user_id == user_id) {
            // Re-opening or finishing the same registration keeps its fetched flag and pending queue.
            if p.device_key == device_key {
                return p;
            }
            pending = p.pending_remove;
            if !p.fetched {
                pending.push(p.device_key);
            }
            pending.retain(|key| key != device_key);
            pending.dedup();
        }
        Self { user_id: user_id.to_owned(), device_key: device_key.to_owned(), fetched: false, pending_remove: pending }
    }

    /// Marks the recorded device as having completed a successful inbox fetch/sync.
    /// Returns true if the record changed.
    pub fn mark_fetched(&mut self, user_id: &str, device_key: &str) -> bool {
        if self.user_id == user_id && self.device_key == device_key && !self.fetched {
            self.fetched = true;
            true
        } else {
            false
        }
    }

    /// Removes the pending devices of `user_id`, never this one (`current`). Refused for good (404, 400): dropped;
    /// anything else stays queued for the next start and is returned for logging.
    pub fn cleanup_with<F>(&mut self, user_id: &str, current: &str, mut remove: F) -> Vec<(String, Error)>
    where
        F: FnMut(&str) -> crate::Result<()>,
    {
        if self.user_id != user_id {
            return Vec::new();
        }
        let (mut remaining, mut errors) = (Vec::new(), Vec::new());
        for key in std::mem::take(&mut self.pending_remove) {
            if key == current {
                continue;
            }
            match remove(&key) {
                Ok(()) | Err(Error::Refused(404 | 400)) => {}
                Err(error) => {
                    remaining.push(key.clone());
                    errors.push((key, error));
                }
            }
        }
        self.pending_remove = remaining;
        errors
    }

    /// Best-effort removal of the pending devices through `client`: each found by its key among the account's devices
    /// now, so one whose number went to another device is left alone.
    pub fn cleanup(&mut self, client: &mut Client) -> Vec<(String, Error)> {
        let user_id = client.user_id().to_owned();
        let current = device_key_hex(&client.device_key());
        self.cleanup_with(&user_id, &current, |key| match device_key_of(key) {
            Some(key) => client.remove_device_by_key(&key).map(drop),
            None => Ok(()),
        })
    }

    /// Loads a record from a JSON file, returning `None` if missing or unreadable.
    pub fn load(path: &Path) -> Option<Self> {
        let bytes = std::fs::read(path).ok()?;
        serde_json::from_slice(&bytes).ok()
    }

    /// Saves the record atomically to `path`.
    pub fn save(&self, path: &Path) -> std::io::Result<()> {
        let data = serde_json::to_vec(self).map_err(std::io::Error::other)?;
        let tmp = path.with_extension("tmp");
        #[cfg(unix)]
        {
            use std::io::Write;
            use std::os::unix::fs::OpenOptionsExt;
            let mut file =
                std::fs::OpenOptions::new().write(true).create(true).truncate(true).mode(0o600).open(&tmp)?;
            file.write_all(&data)?;
            file.sync_all()?;
        }
        #[cfg(not(unix))]
        {
            std::fs::write(&tmp, &data)?;
        }
        std::fs::rename(&tmp, path)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn re_register_never_fetched_queues_previous() {
        let r1 = OwnDeviceRecord::on_registered(None, "u1", "aa");
        assert!(!r1.fetched);
        assert!(r1.pending_remove.is_empty());

        let r2 = OwnDeviceRecord::on_registered(Some(r1), "u1", "bb");
        assert_eq!(r2.device_key, "bb");
        assert!(!r2.fetched);
        assert_eq!(r2.pending_remove, vec!["aa".to_owned()]);
    }

    #[test]
    fn re_register_fetched_never_queues_previous() {
        let mut r1 = OwnDeviceRecord::on_registered(None, "u1", "aa");
        assert!(r1.mark_fetched("u1", "aa"));
        assert!(!r1.mark_fetched("u1", "aa"));

        let r2 = OwnDeviceRecord::on_registered(Some(r1), "u1", "bb");
        assert!(r2.pending_remove.is_empty());
    }

    #[test]
    fn re_register_other_account_clears_previous() {
        let r1 = OwnDeviceRecord::on_registered(None, "u1", "aa");
        let r2 = OwnDeviceRecord::on_registered(Some(r1), "u2", "bb");
        assert!(r2.pending_remove.is_empty());
    }

    #[test]
    fn same_registration_does_not_queue_itself() {
        let mut r1 = OwnDeviceRecord::on_registered(None, "u1", "aa");
        r1.mark_fetched("u1", "aa");
        let r2 = OwnDeviceRecord::on_registered(Some(r1.clone()), "u1", "aa");
        assert_eq!(r2, r1);
        assert!(r2.pending_remove.is_empty());
    }

    #[test]
    fn transient_failure_keeps_pending_until_retry() {
        let r1 = OwnDeviceRecord::on_registered(None, "u1", "aa");
        let mut r2 = OwnDeviceRecord::on_registered(Some(r1), "u1", "bb");
        let errs = r2.cleanup_with("u1", "bb", |_| Err(Error::Network("offline".into())));
        assert_eq!(errs.len(), 1);
        assert_eq!(r2.pending_remove, vec!["aa".to_owned()]);

        let errs = r2.cleanup_with("u1", "bb", |n| {
            assert_eq!(n, "aa");
            Ok(())
        });
        assert!(errs.is_empty());
        assert!(r2.pending_remove.is_empty());
    }

    #[test]
    fn permanent_refusal_drops_pending() {
        let r1 = OwnDeviceRecord::on_registered(None, "u1", "aa");
        let mut r2 = OwnDeviceRecord::on_registered(Some(r1), "u1", "bb");
        let errs = r2.cleanup_with("u1", "bb", |_| Err(Error::Refused(404)));
        assert!(errs.is_empty());
        assert!(r2.pending_remove.is_empty());
    }

    #[test]
    fn a_device_key_round_trips_and_nothing_else_is_one() {
        assert_eq!(device_key_of(&device_key_hex(&[0xa5; 32])), Some([0xa5; 32]));
        for bad in ["", "a5", &"zz".repeat(32), &"ä".repeat(32)] {
            assert_eq!(device_key_of(bad), None, "{bad}");
        }
    }
}
