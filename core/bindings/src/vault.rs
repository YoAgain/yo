//! The account's vault (Oy spec 2.6) for the apps: the one-time migration at start, the doors (recovery key,
//! passkey, synced keychain), the backup status, and a new phone coming back through a door. Everything is the client
//! core's (`oy_client::vault`); this is its Swift and Kotlin surface.

use crate::{
    asked_again, first_turn, key_of, patience, wire, HttpTransport, Shared, StateDb, StateLock, Turn, YoClient, YoError,
};
use oy_client::vault::{BackupStatus, Migrated, VaultScope, MAX_PASSKEYS};
use oyip::net::vault::{DoorOpen, VaultState, DOOR_PASSKEY, DOOR_RECOVERY_KEY, MAILBOX_DEVICE};
use oyip::seal::vault::DoorSecret;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, PoisonError};
use yo_core::shared;
use yo_core::statedb::Loaded;
use yo_core::Client;

/// The network and app an account identity is bound to (Oy spec 2.6, scope), pinned by the app at each start as it
/// names the hub (`set_vault_scope`). Without it a client has no vault.
static VAULT_SCOPE: Mutex<Option<VaultScope>> = Mutex::new(None);
/// A test network's build (`allow_vault_remake`): a vault the hub no longer has is made again. Release builds: never.
static VAULT_REMAKE: AtomicBool = AtomicBool::new(false);

/// Pins the network (the hub's host the app pins its keys for, e.g. `hub.justyo.app`) and the app (`yo`) an account
/// identity is bound to: an identity bound for another network or app is none here. Call at start, before any client
/// is made or restored (with `use_hub`). `Protocol`: a name not of `a-z`, `0-9`, `.`, `-` (at most 63).
#[uniffi::export]
pub fn set_vault_scope(network: String, app: String) -> Result<(), YoError> {
    let scope = VaultScope::new(&network, &app)?;
    *VAULT_SCOPE.lock().unwrap_or_else(PoisonError::into_inner) = Some(scope);
    Ok(())
}

/// Development builds only (a test network): a vault the hub no longer has (its operator reset the app's vaults) is
/// made again with the same identity. A release build never calls it: there a hub without the vault changes nothing.
#[uniffi::export]
pub fn allow_vault_remake(allowed: bool) {
    VAULT_REMAKE.store(allowed, Ordering::SeqCst);
}

fn vault_scope() -> Option<VaultScope> {
    VAULT_SCOPE.lock().unwrap_or_else(PoisonError::into_inner).clone()
}

/// The pinned scope, the remake rule and Yo's receipts onto a client, as it is made or restored.
pub(crate) fn set_up(client: &mut Client) {
    yo_core::set_receipts(client);
    if let Some(scope) = vault_scope() {
        client.set_vault_scope(scope);
    }
    client.allow_vault_remake(VAULT_REMAKE.load(Ordering::SeqCst));
}

/// The id a keychain door's secret goes by in the vault (`YoVaultDoor::id`): which door is this device's own. None: no
/// door's secret.
#[uniffi::export]
pub fn keychain_door_id(secret: Vec<u8>) -> Option<Vec<u8>> {
    Some(DoorSecret::keychain(&key_of(secret).ok()?).id().to_vec())
}

/// What the migration did (`YoClient::migrate_to_vault`).
#[derive(Debug, uniffi::Enum)]
pub enum YoMigrated {
    /// The hub keeps no vaults for Yo: nothing changed; asked again at the next start.
    NotOffered,
    /// This device made the vault: save the keychain door's secret, then `keychain_door_saved`; handed out again at
    /// each start until then. In the dry run into an item of its own beside the one of before (kept as it is); once
    /// the old path is off as `synced_item_with_door(item, keychain)` over the item of before (the account key leaves
    /// the keychain only then, after the vault was checked at the hub).
    Made { keychain: Vec<u8> },
    /// Another device of the account made it: this one waits for it (`vault_sync` at each start).
    Waiting,
    /// This device holds the vault already.
    Done,
}

/// How the person's ways back stand: what the app nudges (spec 2.6, backup status).
#[derive(Debug, uniffi::Enum)]
pub enum YoBackupStatus {
    /// No vault yet: as before (backup v3).
    None,
    /// A confirmed recovery key or a passkey: nothing to say.
    Safe,
    /// Only the synced keychain: "add a second way back".
    KeychainOnly,
    /// No way back but this device: a clear warning.
    OnlyThisDevice,
}

/// A door as the vault notes it. Kinds: 1 recovery key, 2 passkey, 3 synced keychain.
/// `name` and `credential` (WebAuthn credential id, for `excludeCredentials`) are set for passkeys only.
#[derive(Debug, uniffi::Record)]
pub struct YoVaultDoor {
    pub kind: u8,
    pub id: Vec<u8>,
    pub created_ms: u64,
    pub confirmed: bool,
    pub name: Option<String>,
    pub credential: Option<Vec<u8>>,
}

/// What opens a door on a new phone.
#[derive(uniffi::Enum)]
pub enum YoDoorSecret {
    RecoveryKey {
        key: String,
    },
    Passkey {
        prf: Vec<u8>,
    },
    /// The synced keychain item's door (`synced_item_door`).
    Keychain {
        secret: Vec<u8>,
    },
}

fn door_of(door: YoDoorSecret) -> Result<DoorSecret, YoError> {
    Ok(match door {
        YoDoorSecret::RecoveryKey { key } => DoorSecret::recovery_key(&crate::recovery_key(&key)?),
        YoDoorSecret::Passkey { prf } => DoorSecret::passkey(&prf),
        YoDoorSecret::Keychain { secret } => DoorSecret::keychain(&key_of(secret)?),
    })
}

/// Whether the hub keeps vaults for Yo (`/.well-known/yo-hub` names `vault`): only then does the app migrate or show
/// doors. The direct transport (discovery never goes through OHTTP).
#[uniffi::export]
pub fn vault_offered(transport: Arc<dyn HttpTransport>) -> Result<bool, YoError> {
    Ok(Client::vault_offered(wire(transport).as_ref())?)
}

/// Passkey doors an account may hold at once.
#[uniffi::export]
pub fn max_passkeys() -> u32 {
    MAX_PASSKEYS as u32
}

/// What the hub says of the vault for this build (issue #20): not shown to it, offered as a dry run (the old path
/// stays the account's: keep the iCloud / Google item of before, write the door into its own item), or the old path
/// off (day X: the door item replaces the one of before). Sent with the app's `Yo-App`: the hub shows the vault only
/// from its first build.
#[derive(Debug, PartialEq, Eq, uniffi::Enum)]
pub enum YoVaultMode {
    NotShown,
    DryRun,
    Enforced,
}

/// The hub's `YoVaultMode` for this build (`/.well-known/yo-hub`); hand it to `YoClient::set_vault_mode` before
/// `migrate_to_vault`.
#[uniffi::export]
pub fn vault_mode(transport: Arc<dyn HttpTransport>) -> Result<YoVaultMode, YoError> {
    // Direct, never through OHTTP (which carries only `/v1/`): the app's transport names its `Yo-App`.
    Ok(match Client::vault_mode(&crate::Http(transport))? {
        None => YoVaultMode::NotShown,
        Some(false) => YoVaultMode::DryRun,
        Some(true) => YoVaultMode::Enforced,
    })
}

impl YoClient {
    /// What this device knows of the vault, read without the turn: the main thread never gets one, and an answer that
    /// failed must not become "no vault". Not readable now, or closed: as this client holds it.
    #[track_caller]
    fn known<T>(&self, f: impl Fn(&Client) -> T) -> T {
        self.look(&f).unwrap_or_else(|_| f(&self.taken(|_| ())))
    }
}

#[uniffi::export]
impl YoClient {
    /// The one-time step at start, where the hub offers the vault. `recovery_key`: the one this device holds (from
    /// before), so its door goes in at once. A failure changes nothing; the next start tries again.
    pub fn migrate_to_vault(&self, recovery_key: Option<String>) -> Result<YoMigrated, YoError> {
        Ok(match shared::migrate_to_vault(self, recovery_key.as_deref())? {
            Migrated::NotOffered => YoMigrated::NotOffered,
            Migrated::Made { keychain } => YoMigrated::Made { keychain: keychain.to_vec() },
            Migrated::Waiting => YoMigrated::Waiting,
            Migrated::Done => YoMigrated::Done,
        })
    }

    /// The hub's mode (`vault_mode`), at each start: in the dry run the account key and the backup of before stay
    /// the account's and nothing of them is deleted.
    pub fn set_vault_mode(&self, mode: YoVaultMode) -> Result<(), YoError> {
        Ok(self.with(|c| c.set_vault_enforced(mode == YoVaultMode::Enforced))??)
    }

    /// Whether the old path is off (`set_vault_mode`): only then does the synced keychain / Google item give up the
    /// account key for the keychain door.
    pub fn vault_enforced(&self) -> bool {
        self.known(|c| c.vault_enforced())
    }

    /// Whether this device knows, without asking, that the account is its vault's: linked into one (saved before its
    /// registration left, so also after a lost answer), or the old path off (`vault_enforced`). The account key then
    /// never goes into the synced item, only a door. Not for a vault made in the dry run: there the key still does.
    pub fn in_vault(&self) -> bool {
        self.shared.admitted || self.vault_enforced()
    }

    /// Whether `secret` is one of the vault's keychain doors now: what the app says of its own keychain.
    pub fn keychain_door_current(&self, secret: Vec<u8>) -> bool {
        let Ok(secret) = key_of(secret) else { return false };
        self.known(|c| c.keychain_door_current(&secret))
    }

    /// The app saved the keychain door's secret (`YoMigrated::Made`, `keychain_door`) in the synced keychain: it is not
    /// handed out again, and once the old path is off the backup of before goes.
    pub fn keychain_door_saved(&self) -> Result<(), YoError> {
        Ok(self.with(|c| c.keychain_door_saved())??)
    }

    /// Keeps up with the vault: a newer vault key, a sibling or a linked device let in.
    pub fn vault_sync(&self) -> Result<(), YoError> {
        shared::vault_sync(self)
    }

    /// Whether this device holds the vault.
    pub fn has_vault(&self) -> bool {
        self.known(|c| c.has_vault())
    }

    /// The doors, for the "Ways back" list.
    pub fn vault_doors(&self) -> Vec<YoVaultDoor> {
        let (doors, notes) = self.known(|c| (c.vault_doors(), c.passkey_notes()));
        doors
            .into_iter()
            .map(|d| {
                let note = if d.kind == DOOR_PASSKEY { notes.get(&oy_client::state::hex(&d.id)) } else { None };
                YoVaultDoor {
                    kind: d.kind,
                    id: d.id,
                    created_ms: d.created_ms,
                    confirmed: d.confirmed,
                    name: note.filter(|n| !n.name.is_empty()).map(|n| n.name.clone()),
                    credential: note.filter(|n| !n.credential.is_empty()).map(|n| n.credential.clone()),
                }
            })
            .collect()
    }

    /// The nudge. `cloud_signed_in`: an iCloud / Google account is signed in on this phone.
    pub fn backup_status(&self, cloud_signed_in: bool) -> YoBackupStatus {
        match self.known(|c| c.backup_status(cloud_signed_in)) {
            BackupStatus::Safe => YoBackupStatus::Safe,
            BackupStatus::KeychainOnly => YoBackupStatus::KeychainOnly,
            BackupStatus::OnlyThisDevice => YoBackupStatus::OnlyThisDevice,
            BackupStatus::None => YoBackupStatus::None,
        }
    }

    /// A new recovery key's door (the one before goes), under a new vault key. The key itself is kept nowhere, not in
    /// the vault and not on this device (issue #20): the app shows it once and forgets it.
    pub fn set_recovery_key_door(&self, recovery_key: String) -> Result<(), YoError> {
        Ok(self.with(|c| c.set_recovery_key_door(&recovery_key))??)
    }

    /// Whether this recovery key opens the vault now, as this device last read it: a save sent again after a lost answer.
    pub fn recovery_key_door_current(&self, recovery_key: String) -> bool {
        let Ok(key) = crate::recovery_key(&recovery_key) else { return false };
        let id = DoorSecret::recovery_key(&key).id();
        self.known(|c| c.vault_doors().iter().any(|d| d.kind == DOOR_RECOVERY_KEY && d.id.as_slice() == id))
    }

    /// A new recovery key made and its door set (the one before goes): returned to be shown once, kept nowhere.
    pub fn new_vault_recovery_key(&self) -> Result<String, YoError> {
        Ok(self.with(|c| c.new_recovery_key())??)
    }

    /// Adds a passkey door from its PRF output (32 bytes), WebAuthn credential id and name; returns the door id.
    pub fn add_passkey_door(&self, prf: Vec<u8>, credential: Vec<u8>, name: String) -> Result<Vec<u8>, YoError> {
        Ok(self.with(|c| c.add_passkey_door(&prf, &credential, &name))??)
    }

    /// Removes a passkey door by id, under a new vault key so it opens nothing written after.
    pub fn remove_passkey_door(&self, id: Vec<u8>) -> Result<(), YoError> {
        Ok(self.with(|c| c.remove_passkey_door(&id))??)
    }

    /// Renames a passkey door by id, in the vault (the hub never reads it); empty: no name.
    pub fn rename_passkey_door(&self, id: Vec<u8>, name: String) -> Result<(), YoError> {
        Ok(self.with(|c| c.rename_passkey_door(&id, &name))??)
    }

    /// This device's keychain door: its secret, to save (`synced_item_with_door`), then `keychain_door_saved`. `held`:
    /// the ones the app has, the first that opens the vault given back; else a new one beside the other devices', the
    /// same again until it is saved. One that is no door's secret at all (a damaged item) opens nothing either. Asked
    /// only where the keychain is to have one: never because an item is not there.
    pub fn keychain_door(&self, held: Vec<Vec<u8>>) -> Result<Vec<u8>, YoError> {
        let held = held.into_iter().filter_map(|secret| key_of(secret).ok()).collect::<Vec<_>>();
        Ok(shared::keychain_door(self, &held)?.to_vec())
    }

    /// The person confirmed a door (typed part of the recovery key back, saved its code).
    pub fn confirm_door(&self, kind: u8) -> Result<(), YoError> {
        Ok(self.with(|c| c.confirm_door(kind))??)
    }

    /// Names this device for the account's devices list, in the vault (the hub never reads it); empty: none.
    pub fn set_device_name(&self, name: String) -> Result<(), YoError> {
        Ok(self.with(|c| c.set_device_name(&name))??)
    }

    /// For linking a device into an account with a vault: a one-time admit token it registers with.
    pub fn admit_device(&self) -> Result<Vec<u8>, YoError> {
        Ok(self.with(|c| c.admit_device())??.to_vec())
    }

    /// A device linked by v2 into an account with a vault (`YoLinked::vault`): registers into `db` under the turn
    /// with the admit token and a new hub password, then takes its place in the vault itself.
    #[uniffi::constructor]
    pub fn register_linked_db(
        transport: Arc<dyn HttpTransport>,
        db: Arc<StateDb>,
        state_key: Vec<u8>,
        lock: Option<Arc<dyn StateLock>>,
        linked: crate::YoLinked,
        push_platform: u8,
        push_token: String,
    ) -> Result<Arc<Self>, YoError> {
        let key = key_of(state_key)?;
        let vault = linked.vault.ok_or(YoError::State)?;
        let seed: [u8; 64] =
            vault.mailbox_seed.try_into().map_err(|_| YoError::Protocol { message: "link key".into() })?;
        let user: [u8; 16] = vault.user_id.try_into().map_err(|_| YoError::Protocol { message: "user id".into() })?;
        let linked = yo_core::link::Linked {
            username: linked.username,
            account_secret: key_of(linked.account_secret)?,
            legacy_storage_key: linked.legacy_storage_key.map(key_of).transpose()?,
            user_id: Some(user),
            vault_key: Some(key_of(vault.vault_key)?),
            admit: Some(key_of(vault.admit)?),
            mailbox_seed: Some(seed),
        };
        let push = yo_core::Push { platform: push_platform, token: push_token.into_bytes().into() };
        patience::tried(transport, &db.2, |http| {
            let mut turn = first_turn(&lock)?;
            // Its admit token is good once: the hub may have it from the try whose answer was lost.
            if let Some(resumed) = Self::resumed(http, &db, &key, &lock, &mut turn, linked.account_secret)? {
                // The vault key comes from a device that holds it, once this one's mailbox is offered.
                let _ = resumed.vault_sync();
                return Ok(resumed);
            }
            let shared = Shared { admitted: true, ..Shared::new(&db, db.0.word()?, lock.clone()) };
            if let Some(turn) = &mut turn {
                turn.store = Some(shared.store.clone());
            }
            let store = shared.store.clone();
            let mut client =
                Client::register_linked(http.clone(), store, key, &linked, None, push.clone(), vault_scope())
                    .map_err(|e| db.answered(&key, http, e))?;
            shared.keep(&mut client, &db, key)?;
            drop(turn);
            Ok(Self::on(client, shared))
        })
    }

    /// A new phone through a door (spec 2.6): opens the vault, registers into `db` under the turn with a new hub
    /// password, and takes its place in the vault under a new vault key. `NotOnYo`: no such door, or it does not open.
    #[uniffi::constructor]
    pub fn register_through_door_db(
        transport: Arc<dyn HttpTransport>,
        db: Arc<StateDb>,
        state_key: Vec<u8>,
        lock: Option<Arc<dyn StateLock>>,
        door: YoDoorSecret,
        push_platform: u8,
        push_token: String,
    ) -> Result<Arc<Self>, YoError> {
        Self::through_door(transport, db, state_key, lock, door, (push_platform, push_token), None)
    }

    /// After `DeviceLimit` of `register_through_door_db`: the same sign-in in place of the account's device `replace`,
    /// the owner's choice. The door is opened again first; without it nobody's place is taken. `DeviceLimit` again, and
    /// nobody gone: the vault was written meanwhile, or the refused sign-in (kept in memory) is no more; asked anew.
    #[uniffi::constructor]
    #[allow(clippy::too_many_arguments)]
    pub fn register_through_door_replacing_db(
        transport: Arc<dyn HttpTransport>,
        db: Arc<StateDb>,
        state_key: Vec<u8>,
        lock: Option<Arc<dyn StateLock>>,
        door: YoDoorSecret,
        push_platform: u8,
        push_token: String,
        replace: u8,
    ) -> Result<Arc<Self>, YoError> {
        Self::through_door(transport, db, state_key, lock, door, (push_platform, push_token), Some(replace))
    }
}

impl YoClient {
    /// `register_through_door_db`, or with `replace` in that device's place.
    fn through_door(
        transport: Arc<dyn HttpTransport>,
        db: Arc<StateDb>,
        state_key: Vec<u8>,
        lock: Option<Arc<dyn StateLock>>,
        door: YoDoorSecret,
        push: (u8, String),
        replace: Option<u8>,
    ) -> Result<Arc<Self>, YoError> {
        let key = key_of(state_key)?;
        let door = door_of(door)?;
        // An identity bound for this network and app only: none pinned, no vault to come back to.
        let scope = vault_scope().ok_or(YoError::State)?;
        let push = yo_core::Push { platform: push.0, token: push.1.into_bytes().into() };
        patience::tried(transport, &db.2, |http| {
            let at_the_door = AtTheDoor(http.as_ref(), Mutex::default());
            let opened = Client::open_door(&at_the_door, &scope, &door)?;
            let vault = at_the_door.1.into_inner().unwrap_or_else(PoisonError::into_inner);
            let mut turn = first_turn(&lock)?;
            if let Some(number) = replace {
                // The sign-in refused before, back in the database with the choice in it: `gone_on` sends it.
                let aside = db.aside().take_if(|refused| refused.account_secret() == opened.account_secret());
                if let Some(mut refused) = aside.filter(|_| matches!(db.0.word(), Ok(None))) {
                    refused.persist_to(Shared::new(&db, None, lock.clone()).store, key)?;
                    refused.replace_on_register(number)?;
                }
            }
            if let Some(vault) = vault {
                if let Some(client) = Self::gone_on(http, &db, &key, &lock, &mut turn, opened.account_secret(), &vault)?
                {
                    return Ok(client);
                }
            }
            // The one that cannot go on (another device wrote the vault since): the new one takes it out.
            let before = db.0.load_backed(&key).ok().and_then(|(loaded, _)| match loaded {
                Loaded::Newer { state, .. }
                    if state.vault_join_due && state.account_secret == opened.account_secret() =>
                {
                    Some(state.device_key)
                }
                _ => None,
            });
            let shared = Shared::new(&db, db.0.word()?, lock.clone());
            if let Some(turn) = &mut turn {
                turn.store = Some(shared.store.clone());
            }
            let store = shared.store.clone();
            let mut client = Client::register_through_door(http.clone(), store, key, opened, &door, None, push.clone())
                .map_err(|e| db.answered(&key, http, e))?;
            shared.keep(&mut client, &db, key)?;
            if let Some(before) = before {
                let _ = client.remove_device_by_key(&before);
            }
            drop(turn);
            Ok(Self::on(client, shared))
        })
    }

    /// A sign-in through a door that broke off (a slow hub, the connection gone) goes on with its device: the hub may
    /// have it already, and another one would take a further place of the account's. None: there is none for this
    /// account; or another device wrote the `vault` since, which this one would write over with what it read before.
    fn gone_on(
        http: &Arc<dyn yo_core::Transport>,
        db: &Arc<StateDb>,
        key: &[u8; 32],
        lock: &Option<Arc<dyn StateLock>>,
        turn: &mut Option<Turn<'_>>,
        secret: [u8; 32],
        vault: &VaultState,
    ) -> Result<Option<Arc<Self>>, YoError> {
        let Ok((Loaded::Newer { word, mut state, records }, backing)) = db.0.load_backed(key) else { return Ok(None) };
        // Its write got there and only the answer was lost: then the vault has it, and it reads the vault from there.
        let written = vault.mailboxes.iter().any(|m| m.kind == MAILBOX_DEVICE && m.id.as_slice() == state.device_key);
        let current = state.vault.as_ref().is_some_and(|held| held.serial == vault.vault.serial);
        if state.account_secret != secret || !(written || state.vault_join_due && current) {
            return Ok(None);
        }
        // The hub answered the registration: it is asked for the device, then the rest follows as after a lost answer.
        let answered = asked_again(&mut state.registering);
        let (mut client, _) = Client::from_backed_snapshot(http.clone(), *state, records, backing)?;
        set_up(&mut client);
        let shared = Shared::new(db, Some(word), lock.clone());
        if let Some(turn) = turn {
            turn.store = Some(shared.store.clone());
        }
        // Not saved as it is here: on disk it stays one the hub answered, until its answer is in.
        client.keep_in(shared.store.clone(), *key);
        match client.finish_registration() {
            // The hub has it no more (removed meanwhile), and there is no registration to send again: a new device.
            Err(yo_core::Error::Refused(400)) if answered => return Ok(None),
            // In the vault under a mailbox key a build of before did not save before it wrote: a new device.
            Err(yo_core::Error::Protocol(_)) if written => return Ok(None),
            done => done.map_err(|e| db.answered(key, http, e))?,
        }
        shared.keep(&mut client, db, *key)?;
        drop(turn.take());
        Ok(Some(Self::on(client, shared)))
    }
}

/// The hub as the door is opened, keeping the vault it answered with.
struct AtTheDoor<'a>(&'a dyn yo_core::Transport, Mutex<Option<VaultState>>);

impl yo_core::Transport for AtTheDoor<'_> {
    fn request(
        &self,
        method: &str,
        path: &str,
        headers: &[(String, String)],
        body: &[u8],
    ) -> Result<yo_core::Response, String> {
        let response = self.0.request(method, path, headers, body)?;
        *self.1.lock().unwrap_or_else(PoisonError::into_inner) =
            oyip::decode::<DoorOpen>(&response.body).ok().map(|open| open.state);
        Ok(response)
    }
}
