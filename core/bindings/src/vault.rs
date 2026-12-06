//! The account's vault (Oy spec 2.6) for the apps: the one-time migration at start, the doors (recovery key,
//! passkey, synced keychain), the backup status, and a new phone coming back through a door. Everything is the client
//! core's (`oy_client::vault`); this is its Swift and Kotlin surface.

use crate::{first_turn, key_of, wire, HttpTransport, Shared, StateDb, StateLock, YoClient, YoError};
use oy_client::vault::{BackupStatus, Migrated, MAX_PASSKEYS};
use oyip::net::vault::DOOR_PASSKEY;
use oyip::seal::vault::DoorSecret;
use std::sync::Arc;
use yo_core::Client;

/// What the migration did (`YoClient::migrate_to_vault`).
#[derive(Debug, uniffi::Enum)]
pub enum YoMigrated {
    /// The hub keeps no vaults for Yo: nothing changed; asked again at the next start.
    NotOffered,
    /// This device made the vault: write `synced_item_with_door(item, keychain)` over the synced keychain item now
    /// (the account key leaves the keychain only here, after the vault was checked at the hub).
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

#[uniffi::export]
impl YoClient {
    /// The one-time step at start, where the hub offers the vault. `recovery_key`: the one this device holds (from
    /// before), so its door goes in at once. A failure changes nothing; the next start tries again.
    pub fn migrate_to_vault(&self, recovery_key: Option<String>) -> Result<YoMigrated, YoError> {
        Ok(match self.with(|c| c.migrate_to_vault(recovery_key.as_deref()))?? {
            Migrated::NotOffered => YoMigrated::NotOffered,
            Migrated::Made { keychain } => YoMigrated::Made { keychain: keychain.to_vec() },
            Migrated::Waiting => YoMigrated::Waiting,
            Migrated::Done => YoMigrated::Done,
        })
    }

    /// Keeps up with the vault: a newer vault key, a sibling or a linked device let in.
    pub fn vault_sync(&self) -> Result<(), YoError> {
        Ok(self.with(|c| c.vault_sync())??)
    }

    /// Whether this device holds the vault.
    pub fn has_vault(&self) -> bool {
        self.with(|c| c.has_vault()).unwrap_or(false)
    }

    /// The doors, for the "Ways back" list.
    pub fn vault_doors(&self) -> Vec<YoVaultDoor> {
        let (doors, notes) = self.with(|c| (c.vault_doors(), c.passkey_notes())).unwrap_or_default();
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

    /// The recovery key the vault keeps, to show it again.
    pub fn vault_recovery_key(&self) -> Option<String> {
        self.with(|c| c.vault_recovery_key()).ok().flatten()
    }

    /// The nudge. `cloud_signed_in`: an iCloud / Google account is signed in on this phone.
    pub fn backup_status(&self, cloud_signed_in: bool) -> YoBackupStatus {
        match self.with(|c| c.backup_status(cloud_signed_in)) {
            Ok(BackupStatus::Safe) => YoBackupStatus::Safe,
            Ok(BackupStatus::KeychainOnly) => YoBackupStatus::KeychainOnly,
            Ok(BackupStatus::OnlyThisDevice) => YoBackupStatus::OnlyThisDevice,
            Ok(BackupStatus::None) | Err(_) => YoBackupStatus::None,
        }
    }

    /// A new recovery key's door (the one before goes), under a new vault key.
    pub fn set_recovery_key_door(&self, recovery_key: String) -> Result<(), YoError> {
        Ok(self.with(|c| c.set_recovery_key_door(&recovery_key))??)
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

    /// A new keychain door: its secret, for `synced_item_with_door`.
    pub fn renew_keychain_door(&self) -> Result<Vec<u8>, YoError> {
        Ok(self.with(|c| c.renew_keychain_door())??.to_vec())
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
        let mut turn = first_turn(&lock)?;
        let shared = Shared::new(&db, db.0.word()?, lock.clone());
        if let Some(turn) = &mut turn {
            turn.store = Some(shared.store.clone());
        }
        let client = Client::register_linked(wire(transport), shared.store.clone(), key, &linked, None, push)?;
        drop(turn);
        Ok(Self::on(client, shared))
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
        let key = key_of(state_key)?;
        let door = door_of(door)?;
        let http = wire(transport);
        let opened = Client::open_door(http.as_ref(), &door)?;
        let push = yo_core::Push { platform: push_platform, token: push_token.into_bytes().into() };
        let mut turn = first_turn(&lock)?;
        let shared = Shared::new(&db, db.0.word()?, lock.clone());
        if let Some(turn) = &mut turn {
            turn.store = Some(shared.store.clone());
        }
        let client = Client::register_through_door(http, shared.store.clone(), key, opened, &door, None, push)?;
        drop(turn);
        Ok(Self::on(client, shared))
    }
}
