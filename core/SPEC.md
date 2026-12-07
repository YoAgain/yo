# YoIP – Yo over OyIP

Status: draft. YoIP is what Yo adds to [OyIP](https://github.com/chriopter/Oy/blob/main/protocol/SPEC.md), the protocol
of [Oy](https://github.com/chriopter/Oy). OyIP defines everything not written here: identity and recovery, sessions,
frames and the control messages (types 2, 6, 8, 10, 11, 12, 13), envelopes and sealed sender, contacts, groups,
transport, accounts, storage and apps. Yo is the app `yo` (OyIP §4.4).

YoIP is laid over OyIP: its chapters and sections are OyIP's, with the same numbers and titles, so both read side by
side. Each section says how Yo uses OyIP's:

- **Adopted:** as OyIP says, nothing set or added.
- **Configured:** as OyIP says, with the values Yo sets, mostly in Yo's app section [`yo.oy-app.toml`](../yo.oy-app.toml)
  (`[apps.yo]`, OyIP §4.4), checked by `dev/check-app-section.py`. A key not named there is the server's default.
- **Extended:** what Yo adds or narrows on top: its message types, what they mean, its services.
- **Not used:** Yo does not use it, with the reason.

Yo-only matters without an OyIP section are in [6. Yo only](#6-yo-only). Code: [`src/content.rs`](src/content.rs) is
the content, [`ui/src/list.rs`](ui/src/list.rs) the app's list, [`../services`](../services) the services; Oy's
crates (`oyip`, `oy-client`, `oy-hub`) are pinned by tag in [`../Cargo.toml`](../Cargo.toml). Keywords are BCP 14's,
as in OyIP §1.3.

## Contents

| OyIP | Section | Yo |
|---|---|---|
| **1. Overview** | [1.1 Goals](#11-goals) | Extended: retention, comfort |
| | [1.2 Threat model](#12-threat-model) | Extended: services |
| | [1.3 Definitions](#13-definitions) | Adopted |
| **2. Identity** | [2.1 Account and devices](#21-account-and-devices) | Extended: bots |
| | [2.2 Username](#22-username) | Configured: name minimums |
| | [2.3 Verification](#23-verification) | Adopted |
| | [2.4 Recovery](#24-recovery) | Adopted, until the vault |
| | [2.5 Linking a device](#25-linking-a-device) | Configured: `link` |
| | [2.6 Vault and doors](#26-vault-and-doors) | Configured (off), extended: doors, migration, backup status |
| **3. Session** | [3.1 Sessions](#31-sessions) | Adopted |
| | [3.2 Messages](#32-messages) | Extended: the Yo, photo, video, Connect; media, shown, seen |
| | [3.3 Contacts](#33-contacts) | Extended: requests |
| | [3.4 Groups](#34-groups) | Configured: group size; extended: group Yos |
| | [3.5 Services](#35-services) | Extended: Yo's services |
| **4. Net** | [4.1 Transport](#41-transport) | Configured: OHTTP pins, `Yo-App` with install source |
| | [4.2 Accounts](#42-accounts) | Configured: attestation, push, minimum builds |
| | [4.3 Storage](#43-storage) | Configured: blob retention |
| | [4.4 Apps](#44-apps) | Configured: the app section |
| **5. Considerations** | [5.1 Known limits](#51-known-limits) | Extended: services |
| | [5.2 Planned](#52-planned) | Adopted |
| | [5.3 References](#53-references) | Adopted |
| **6. Yo only** | [6.1 The app's list](#61-the-apps-list) | Yo's |

## 1. Overview

### 1.1 Goals

**Extended** ([OyIP §1.1](https://github.com/chriopter/Oy/blob/main/protocol/SPEC.md#11-goals)). Its data table holds
for Yo's accounts with Yo's retention (§4.4): envelopes and blobs ≤ 14 days. Security comes first, but not at any
price: where the risk is small, Yo chooses comfort and says so in §5.1. Example: the synced keychain door (§2.6), so a
new phone needs no recovery key; urgent pushes (§4.2).

### 1.2 Threat model

**Extended** ([OyIP §1.2](https://github.com/chriopter/Oy/blob/main/protocol/SPEC.md#12-threat-model)). One more party:
a Yo service's executor reads what is sent to that service (§3.5); it is end to end with the service's account, not
with a person.

### 1.3 Definitions

**Adopted** ([OyIP §1.3](https://github.com/chriopter/Oy/blob/main/protocol/SPEC.md#13-definitions)): keywords,
encoding, libsignal and the identifiers and keys. The structures below use OyIP's notation.

## 2. Identity

### 2.1 Account and devices

**Extended** ([OyIP §2.1](https://github.com/chriopter/Oy/blob/main/protocol/SPEC.md#21-account-and-devices)).

- **Bots.** An account MAY declare itself a bot (OyIP §2.1). Apps SHOULD show a bot symbol. Yo's services declare
  themselves bots (§3.5).
- More than one device per account: §2.5 (`link`).

### 2.2 Username

**Configured** ([OyIP §2.2](https://github.com/chriopter/Oy/blob/main/protocol/SPEC.md#22-username)). The name rules
are OyIP's; the minimums are Yo's (`[apps.yo.names]`):

| Key | Value | Meaning |
|---|---|---|
| `min` | 3 | the minimum for everyone while `attest` is off |
| `attest` | false | not yet: the minimum does not depend on attestation |
| `min_attested` | 4 | once `attest` is on: with a valid attestation (§4.2) |
| `min_unattested` | 8 | once `attest` is on: without |

### 2.3 Verification

**Adopted** ([OyIP §2.3](https://github.com/chriopter/Oy/blob/main/protocol/SPEC.md#23-verification)).

### 2.4 Recovery

**Adopted** ([OyIP §2.4](https://github.com/chriopter/Oy/blob/main/protocol/SPEC.md#24-recovery)) while Yo's vault is
off (§2.6): the recovery key (64 characters, shown in blocks of 4) and the optional passkey open the backup. Once the
vault is on, the backup of before is only a way into the vault for an account that has none yet (§2.6, Migration).

### 2.5 Linking a device

**Configured** ([OyIP §2.5](https://github.com/chriopter/Oy/blob/main/protocol/SPEC.md#25-linking-a-device)):
`link = true`, more than one device per account (false would make a new phone replace the device). Link v1 as OyIP
says; Link v2 only with the vault (§2.6). The CLI shows and takes the `yo-link:` text.

### 2.6 Vault and doors

**Configured, extended** ([OyIP §2.6](https://github.com/chriopter/Oy/blob/main/protocol/SPEC.md#26-vault-and-doors)).
The vault, its doors and the roster are OyIP's (§2.6), on for Yo once `yo.oy-app.toml` has `vault = true` (not yet).
Its rollout keys are OyIP's too (§2.6, Rollout): `vault_offer` (false pauses new migrations), `vault_min_build` (the
first build per platform shown the vault, `ios/…`, `android/…`, `cli/…`) and `vault_enforce` (the old path off); Yo
sets none yet. In Yo:

- **Doors.** The recovery key (64 characters, shown in blocks of 4), a passkey (optional, password manager), the synced
  keychain (iCloud Keychain / Google Block Store, automatic). The synced keychain item holds only the keychain door's
  secret (item version 4), never the account key or the recovery key.
- **Migration.** At each start the app runs the one-time step where the hub offers the vault; the item is rewritten as
  a door item only after the core checked the vault at the hub. A new phone comes back through the keychain door on
  its own; typing the recovery key or using the passkey tries the vault's door first, then the backup of before (§2.4)
  for an account that has no vault yet.
- **Backup status.** Nothing to say with a confirmed recovery key or a passkey; "add a second way back" with only the
  keychain door; a clear warning with no door but this phone.
- **Devices.** Removing a device takes a new vault key it never sees (§2.6).

## 3. Session

### 3.1 Sessions

**Adopted** ([OyIP §3.1](https://github.com/chriopter/Oy/blob/main/protocol/SPEC.md#31-sessions)).

### 3.2 Messages

**Extended** ([OyIP §3.2](https://github.com/chriopter/Oy/blob/main/protocol/SPEC.md#32-messages)). Delivery, own
devices, sent transcripts, outbox, inbox and decryption errors are OyIP's. A message is an OyIP `Frame` (§3.2). Yo's
types and attachment kinds:

```
Frame { uint16 version = 1; uint64 sent_at; uint16 type; opaque body<V>; }
With  { uint16 kind; opaque data<V>; }
Media { opaque id[16], key[32], sha256[32]; uint32 size; uint16 width, height; }
```

| Type / kind | Body | Shown | Rule |
|---|---|---|---|
| 1 Yo | empty or `With with<V>` | yes | sorted, unique by kind |
| ↳ `With` 4 photo | `Media` | | ≤ 2048 px; wins over a later video |
| ↳ `With` 5 video | `Media media; uint32 duration_ms` | | ≤ 10 s, ≤ 9 MB, below `MAX_BLOB_LEN` |
| ↳ `With` 6 group | `GroupTag` | | OyIP §3.4 |
| ↳ `With` 7 `🔑 profile key` | `opaque key[32]; uint32 generation` | | OyIP §3.3 |
| 14 Connect | `uint8 kind; opaque code[32]` | no | [services](#35-services); matched by code |

- **Absent content is a Yo.** A Yo with an empty body, or with no kind that says what it carries, is a plain Yo.
  Receivers MUST skip unknown `With` kinds and still show the Yo.
- A `With` list, if present, MUST name at least one kind.
- Of a photo and a video, receivers MUST take the photo.
- Only a Yo carries a group or a profile key; receipts and the other control messages carry neither.
- A plain Yo is 13 bytes (53 with the profile key).
- Connect kinds: 0 connect by link code · 1 end by fresh code · 2 connected · 3 refused · 4 ended · 5 decline without
  reply.
- Reserved: types 3–5, 7 and 9 (app types OyIP leaves to Yo, never sent); `With` 1–3.
- New Yo data is a new `With` kind. Receivers MUST drop an unknown type as OyIP §4.1 says: acknowledged, not shown,
  answered with nothing (no receipt, no error), counted among the dropped messages (`Unsupported`).

**Media.** Photos and videos are view-once: encrypted as OyIP says (§3.2, §4.3), and clients SHOULD delete file and
key after viewing. They SHOULD NOT resend a `Media` among the last 64 per recipient; new members still get theirs.

**Shown.** A Yo (type 1, with a photo or video or not) is Yo's one shown type (OyIP §3.2): it carries the profile key
(§3.3), is urgent (§4.2; its own-account copies not), counts as unread and gets a receipt. Connect (14) is not shown.

**Seen.** A Yo counts as seen for the whole account once one of its devices shows it (the list in front, or on Android a
notification's Yo Back or Mark as read): the others drop its notification and badge (OyIP §3.2 Sync Read). Senders
learn nothing of it.

**Control messages** (OyIP's, handled as OyIP says):

| Type | In Yo |
|---|---|
| 2 Profile | Not sent: a contact is shown by username. Received as OyIP says (from apps of before). |
| 6 Receipt, 8 Group, 10 ProfileKey | Adopted. |
| 11 Probe, 12 ProbeReply | Adopted; the apps' round-trip check in Settings probes the service `PING` (§3.5). |
| 13 Sync | Adopted: Read (Seen, below) and StorageChanged. |

### 3.3 Contacts

**Extended** ([OyIP §3.3](https://github.com/chriopter/Oy/blob/main/protocol/SPEC.md#33-contacts)). Admission, access
keys and blocking are OyIP's (§3.3). In Yo:

- A Yo or an add makes a contact, and restores a removed one. A Yo from a stranger is a **request**: it is held apart,
  and no receipt, key or error goes back until it is accepted, by accepting, adding or replying. Clients MUST NOT send
  any of them while a sender's Yo waits as a request; a sender with no such Yo (none opened, or a declined request)
  still gets decryption errors, so its session heals (OyIP §3.3, Requests).
- Clients MUST attach the profile key (`With` 7) to every Yo to contacts and joined members.
- "Requests from strangers" (storage `ro`, §4.3) is on by default. Off, clients drop strangers and unjoined groups
  silently.
- Blocking is local and says nothing to the blocked sender.

### 3.4 Groups

**Configured, extended** ([OyIP §3.4](https://github.com/chriopter/Oy/blob/main/protocol/SPEC.md#34-groups)). Groups
are OyIP's (§3.4). In Yo:

- At most 20 accounts (`[apps.yo.limits] group_size = 20`, OyIP's default); the title is 1–32 bytes.
- A group Yo is a type 1 with `With` 6, sent pairwise to each member; one blob serves them all. It creates no direct
  chat.
- A group from a stranger is a request, like a Yo: accepted by joining, declined by leaving.

### 3.5 Services

**Extended** ([OyIP §3.5](https://github.com/chriopter/Oy/blob/main/protocol/SPEC.md#35-services)). OyIP leaves what a
service keeps and how it answers to the app; this is Yo's.

Services are bots (§2.1) whose Yo account lives on our server. A Yo to a service is end to end with the service's
account (OyIP §3.5), **not with a person**: the executor holds the account and decrypts what you send it. A script decides the answer; it gets no keys, no network and
not who you are. To the Oy server they are ordinary clients (OyIP §3.5).

```
Yo        phone ◄─encrypted─► hub ◄─► executor ◄─► script
Bridge    other service ──► api.justyo.app/NAME/… ──► entrance ──► executor ──► script
```

- The executor MUST keep per Yo only service, direction and time. It MAY keep the user id only while a reminder waits
  or for a connected user; a finished reminder's user stays readable 7 days, then only the count remains.
- Content MUST NOT be stored; the script answers and its input is discarded.
- Bridges: a connection stores only hashes of the call secret and the id the other side knows; connect requests expire
  after 600 s, OAuth codes after 300 s. For a connected user the executor keeps the last 50 items for the other side
  to fetch: at most 50 a fetch, of the last 7 days; after 7 days a row loses its user, as a reminder's.
- A connection travels as type 14 Connect (§3.2) between the user and the service.
- Each service declares its names, triggers and allowed calls in its manifest
  ([yo-services](https://github.com/YoAgain/yo-services)); anything else is refused.

## 4. Net

### 4.1 Transport

**Configured** ([OyIP §4.1](https://github.com/chriopter/Oy/blob/main/protocol/SPEC.md#41-transport)). Envelopes,
padding, signed requests and answers, endpoints and status codes are OyIP's.

- **OHTTP.** Yo's apps pin, per hub, the ML-KEM-1024 key configs with key ids 3 (in use) and 4 (the spare), from
  oy-client's `ohttp::PINNED`; the development hub has one pin. No X25519 pin; no fallback to direct requests.
- **`Yo-App`.** Clients MUST name the app as OyIP §4.1 asks, `yo/PLATFORM/BUILD[ VERSION]`: `yo/ios/YYYYMMDDHHMM`,
  `yo/android/YYYYMMDDHHMM` (development builds `yo/android/0YYYYMMDDHHMM`: digits, never taken for a Play build),
  `yo/cli/YYYYMMDDHHMM` (the CLI on signed requests only). Release builds add the version; Android's tags it with the
  install source as build metadata, `+play`, `+fdroid` or `+github`, the store or download the build was made for
  (self-reported, for counts). Platforms `ios`, `android`, `cli` are what `min_build` names. Yo 1.0.3 and before send
  the form of before apps (`ios/…`, `android/…`, the CLI `yogpt/…`), which still names `yo` until `min_build`
  excludes it (OyIP §4.4, Kept). A bot is told by its bot marker (§2.1), not by its header.
- **Limits.** The rates and quotas are the server's defaults (OyIP §4.1); Yo's section sets only the group size
  (§3.4).
- **Round trip** (`Yo-Rtt`). Adopted: reported as OyIP says by oy-client's OHTTP transport.
- **Support.** Yo's apps also use the support and crash endpoints (`/v1/help/*`), which are not part of OyIP.

### 4.2 Accounts

**Configured** ([OyIP §4.2](https://github.com/chriopter/Oy/blob/main/protocol/SPEC.md#42-accounts)). Registration,
hub prekeys and several hubs (the split fetch) are OyIP's.

- **Devices.** Up to 16 per account, by `link = true` (§2.5).
- **Minimum builds.** `min_build = []`: no build is refused (`426`) yet.
- **Attestation.** `[apps.yo.attestation] enabled = false`; `play_package = "app.justyo.android"`; the operator fills
  in the Play Integrity keys and `apple_app_ids`. `apple_development` is for the development hub only, never live.
- **Push** (`[apps.yo.push]`). On. Senders SHOULD mark a Yo, with a photo or video or not, urgent (OyIP §4.2). The
  push carries no content; its text is the server's configuration for Yo: alert "You may have received a Yo", sound
  `yo.caf`, category `yo`, data key `yo`, APNs topic `app.justyo.ios`; the APNs key and FCM service account are the
  operator's files.

  | Client | Push platform |
  |---|---|
  | iOS, App Store and TestFlight | 1 APNs |
  | iOS, Yo Dev | 2 APNs sandbox |
  | Android, Play build | 3 FCM |
  | Android, floss build (F-Droid, the GitHub release APK) | 0 none: a kept connection (foreground service) waits on the inbox |
  | CLI | 0 none |

### 4.3 Storage

**Configured** ([OyIP §4.3](https://github.com/chriopter/Oy/blob/main/protocol/SPEC.md#43-storage)). Blobs are kept
until fetched, at most `blob_days = 14` (§4.4). Storage is OyIP's record, its fields as OyIP lists them; photos and
videos are blobs as §3.2 says.

### 4.4 Apps

**Configured** ([OyIP §4.4](https://github.com/chriopter/Oy/blob/main/protocol/SPEC.md#44-apps)). Yo is the app `yo`,
also the app of every account, name, group and help thread from before apps. Its section,
[`yo.oy-app.toml`](../yo.oy-app.toml), is the defaults for any operator; an operator overrides values in its own
config (oy-deploy merges both). No secrets in it.

| Key | Value | § |
|---|---|---|
| `server_certificate`, `zk_params` | `yo/server.cert`, `yo/zk.params`: Yo's own key id and zkgroup params | 4.1, 3.4 |
| `min_build` | `[]` | 4.2 |
| `link` | `true` | 2.5 |
| `vault` | not set: off | 2.6 |
| `vault_offer`, `vault_min_build`, `vault_enforce` | not set (with the vault: offered, every build, dry run) | 2.6 |
| `names` | `min = 3`, `attest = false`, `min_attested = 4`, `min_unattested = 8` | 2.2 |
| `limits` | `group_size = 20`; rates the server's | 3.4, 4.1 |
| `totals` | not set: no cap | 4.4 |
| `retention` | `envelope_days = 14`, `blob_days = 14` | 4.1, 4.3 |
| `push` | on, texts as §4.2 | 4.2 |
| `attestation` | off, `play_package` as §4.2 | 4.2 |

## 5. Considerations

### 5.1 Known limits

**Extended** ([OyIP §5.1](https://github.com/chriopter/Oy/blob/main/protocol/SPEC.md#51-known-limits)). Also: what you
send a service is read by its executor (§3.5); the comfort of §1.1.

### 5.2 Planned

**Adopted** ([OyIP §5.2](https://github.com/chriopter/Oy/blob/main/protocol/SPEC.md#52-planned)). For Yo the vault
comes with `vault = true` (§2.6).

### 5.3 References

**Adopted** ([OyIP §5.3](https://github.com/chriopter/Oy/blob/main/protocol/SPEC.md#53-references)).

## 6. Yo only

### 6.1 The app's list

The app's list (order, colours, what a row says) is not protocol.
