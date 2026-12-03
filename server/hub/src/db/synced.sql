CREATE TABLE IF NOT EXISTS account (
    id BLOB PRIMARY KEY,
    account_key BLOB NOT NULL UNIQUE,
    created_at INTEGER NOT NULL,
    bot INTEGER NOT NULL DEFAULT 0
) WITHOUT ROWID;
CREATE TABLE IF NOT EXISTS account_key (
    key BLOB PRIMARY KEY,
    user_id BLOB NOT NULL REFERENCES account(id) ON DELETE CASCADE
) WITHOUT ROWID;
CREATE INDEX IF NOT EXISTS account_key_by_user ON account_key(user_id);
CREATE TABLE IF NOT EXISTS account_name (
    kind INTEGER NOT NULL,
    value BLOB NOT NULL,
    user_id BLOB NOT NULL REFERENCES account(id) ON DELETE CASCADE,
    spelling TEXT,
    PRIMARY KEY (kind, value)
) WITHOUT ROWID;
CREATE INDEX IF NOT EXISTS account_name_by_user ON account_name(user_id, kind);
CREATE TABLE IF NOT EXISTS name_reserved (
    skeleton TEXT PRIMARY KEY,
    spelling TEXT NOT NULL,
    note TEXT,
    created_at INTEGER NOT NULL
) WITHOUT ROWID;
CREATE TABLE IF NOT EXISTS account_device (
    id BLOB PRIMARY KEY,
    user_id BLOB NOT NULL REFERENCES account(id) ON DELETE CASCADE,
    home_node TEXT NOT NULL,
    device_key BLOB NOT NULL UNIQUE,
    auth_key BLOB NOT NULL,
    push_platform INTEGER NOT NULL,
    push_token BLOB NOT NULL,
    created_at INTEGER NOT NULL,
    last_seen_at INTEGER NOT NULL,
    app TEXT,
    registration_id INTEGER NOT NULL DEFAULT 0,
    number INTEGER NOT NULL DEFAULT 1,
    prekey_max INTEGER NOT NULL DEFAULT 0,
    version TEXT,
    ohttp_at INTEGER,
    UNIQUE(user_id, number)
) WITHOUT ROWID;
CREATE INDEX IF NOT EXISTS account_device_by_user ON account_device(user_id);
CREATE INDEX IF NOT EXISTS account_device_by_push ON account_device(push_platform,push_token);
CREATE TABLE IF NOT EXISTS account_device_gone (
    id BLOB PRIMARY KEY,
    gone_at INTEGER NOT NULL
) WITHOUT ROWID;
-- What a write owes the stray tables (db/cleanup.rs), written in the write's own batch: kind 'device' (its envelopes)
-- or 'account' (its photos and reports), until a hub has cleared them.
-- A device number removed by its account (DELETE /v1/devices/{n}) and when: not given to a new device for a while,
-- so that the removal sent again after a "later" finds it gone instead of retiring the new device.
CREATE TABLE IF NOT EXISTS account_slot_gone (
    user_id BLOB NOT NULL,
    number INTEGER NOT NULL,
    at INTEGER NOT NULL,
    PRIMARY KEY (user_id, number)
) WITHOUT ROWID;
CREATE TABLE IF NOT EXISTS account_cleanup (
    kind TEXT NOT NULL,
    id BLOB NOT NULL,
    since INTEGER NOT NULL,
    PRIMARY KEY (kind, id)
) WITHOUT ROWID;
CREATE TABLE IF NOT EXISTS account_prekey (
    device_id BLOB NOT NULL REFERENCES account_device(id) ON DELETE CASCADE,
    kind INTEGER NOT NULL,
    id INTEGER NOT NULL,
    key BLOB NOT NULL,
    signature BLOB NOT NULL,
    PRIMARY KEY (device_id, kind, id)
) WITHOUT ROWID;
CREATE TABLE IF NOT EXISTS account_backup (
    user_id BLOB PRIMARY KEY REFERENCES account(id) ON DELETE CASCADE,
    locator BLOB UNIQUE,
    record BLOB NOT NULL,
    updated_at INTEGER NOT NULL,
    auth_passkey BLOB,
    auth_code BLOB
) WITHOUT ROWID;
CREATE TABLE IF NOT EXISTS account_storage (
    user_id BLOB PRIMARY KEY REFERENCES account(id) ON DELETE CASCADE,
    version INTEGER NOT NULL,
    data BLOB NOT NULL,
    updated_at INTEGER NOT NULL
) WITHOUT ROWID;
CREATE TABLE IF NOT EXISTS grp (
    id BLOB PRIMARY KEY,
    params BLOB NOT NULL,
    revision INTEGER NOT NULL,
    state BLOB NOT NULL,
    updated_at INTEGER NOT NULL,
    created_at INTEGER
) WITHOUT ROWID;
CREATE TABLE IF NOT EXISTS grp_gone (
    id BLOB PRIMARY KEY,
    at INTEGER NOT NULL
) WITHOUT ROWID;
-- A group's last change: its revision and the digest of the request that made it, written with it. The same request
-- sent again (a "later" whose change was committed after all) is answered as done, not 409 (groups.rs).
CREATE TABLE IF NOT EXISTS grp_change (
    id BLOB PRIMARY KEY,
    revision INTEGER NOT NULL,
    digest BLOB NOT NULL
) WITHOUT ROWID;
CREATE TABLE IF NOT EXISTS account_attestation (
    user_id BLOB PRIMARY KEY REFERENCES account(id) ON DELETE CASCADE,
    state TEXT NOT NULL CHECK(state IN ('attested','failed')),
    platform TEXT NOT NULL CHECK(platform IN ('ios','android')),
    reason TEXT, level TEXT, at_ms INTEGER NOT NULL
) WITHOUT ROWID;
CREATE TABLE IF NOT EXISTS account_profile (
    user_id BLOB PRIMARY KEY REFERENCES account(id) ON DELETE CASCADE,
    commitment BLOB NOT NULL
) WITHOUT ROWID;
CREATE TABLE IF NOT EXISTS account_contact_key (
    user_id BLOB PRIMARY KEY REFERENCES account(id) ON DELETE CASCADE,
    current BLOB NOT NULL,
    requests_open INTEGER NOT NULL DEFAULT 1
) WITHOUT ROWID;
CREATE TRIGGER IF NOT EXISTS reserved_username BEFORE INSERT ON account_name
WHEN NEW.kind=2 AND EXISTS (SELECT 1 FROM name_reserved WHERE skeleton=CAST(NEW.value AS TEXT))
BEGIN SELECT RAISE(ABORT,'reserved username'); END;
CREATE TRIGGER IF NOT EXISTS retired_device BEFORE INSERT ON account_device
WHEN EXISTS (SELECT 1 FROM account_device_gone WHERE id=NEW.id)
BEGIN SELECT RAISE(ABORT,'retired device'); END;
