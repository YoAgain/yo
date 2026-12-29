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
the content, [`ui/src/list.rs`](ui/src/list.rs) the app's list, [yo-services](https://github.com/YoAgain/yo-services) the services (Oy runs them); Oy's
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
| | [2.3 Verification](#23-verification) | Adopted: Your Code, safety numbers |
| | [2.4 Recovery](#24-recovery) | Adopted, until the vault |
| | [2.5 Linking a device](#25-linking-a-device) | Configured: `link` |
| | [2.6 Vault and doors](#26-vault-and-doors) | Configured (off in Yo's section), extended: doors, passkeys, migration, backup status |
| **3. Session** | [3.1 Sessions](#31-sessions) | Adopted |
| | [3.2 Messages](#32-messages) | Extended: the Yo, photo, video, Connect; name in transcripts; media, shown, seen |
| | [3.3 Contacts](#33-contacts) | Extended: requests |
| | [3.4 Groups](#34-groups) | Configured: group size; extended: group Yos |
| | [3.5 Services](#35-services) | Extended: Yo's services, connections |
| **4. Net** | [4.1 Transport](#41-transport) | Configured: OHTTP pins, `Yo-App` (inside OHTTP) with install source, relay; extended: what goes outside OHTTP |
| | [4.2 Accounts](#42-accounts) | Configured: attestation, push (UnifiedPush off by default), minimum builds |
| | [4.3 Storage](#43-storage) | Configured: blob retention; extended: connections |
| | [4.4 Apps](#44-apps) | Configured: the app section |
| | [4.5 Services](#45-services) | Adopted: Yo's services on the mesh |
| **5. Considerations** | [5.1 Known limits](#51-known-limits) | Extended: services |
| | [5.2 Planned](#52-planned) | Extended: the vault |
| | [5.3 References](#53-references) | Adopted |
| **6. Yo only** | [6.1 The app's list](#61-the-apps-list) · [6.2 Invite links](#62-invite-links) | Yo's |

## 1. Overview

### 1.1 Goals

**Extended** ([OyIP §1.1](https://github.com/chriopter/Oy/blob/main/protocol/SPEC.md#11-goals)). Its data table holds
for Yo's accounts, with the retention of Yo's section (§4.4): envelopes and blobs ≤ 14 days. Security comes first, but
not at any price: where the risk is small, Yo chooses comfort and says so in §5.1. Example: the synced keychain door
(§2.6), so a new phone needs no recovery key; urgent pushes (§4.2).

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
- **Signing up and in** goes on by itself for a short while when the hub is away (`503`, a connection that broke off), and
  after the app was ended in the middle: each try is the whole step again with what the first one saved, so it stays one
  account and one device. Any other answer is told at once. Cancel ends the tries, and what was saved of them goes.
- **Another device has the account.** The app says so on its start screen, once, with how many of its Yos were not sent.
- **The hub no longer takes this device** (`401` to its signed requests, many in a row over a long time): the app says so
  and names the ways to sign in again. Nothing of the account is deleted by itself.

### 2.2 Username

**Configured** ([OyIP §2.2](https://github.com/chriopter/Oy/blob/main/protocol/SPEC.md#22-username)). The name rules
are OyIP's; the minimums are Yo's (`[apps.yo.names]`). An operator may override the defaults (§4.4), and Yo's own hub
(`hub.justyo.app`) does:

| Key | Default | Yo's hub | Meaning |
|---|---|---|---|
| `min` | 3 | unused | the minimum for everyone while `attest` is off |
| `attest` | false | true | whether the minimum depends on attestation |
| `min_attested` | 4 | 4 | while `attest` is on: with a valid attestation (§4.2) |
| `min_unattested` | 8 | 8 | while `attest` is on: without |

So a new name on Yo's hub has at least 4 characters today with a valid attestation and 8 without. The minimum follows
trust signals such as device attestation and may change at any time: clients take it from `Yo-Name-Min` and never fix
it. Short names are meant for people, longer ones for bot and CLI accounts (planned). Names already taken stay valid.

### 2.3 Verification

**Adopted** ([OyIP §2.3](https://github.com/chriopter/Oy/blob/main/protocol/SPEC.md#23-verification)). The mark of an
account's own code stands in its QR code's link as `#k=` (§6.2). Both apps show the safety number as digits and as a QR
code and scan the other's; a contact's page says *matches the code* or *verified*.

### 2.4 Recovery

**Adopted** ([OyIP §2.4](https://github.com/chriopter/Oy/blob/main/protocol/SPEC.md#24-recovery)) while Yo's vault is
off (§2.6): the recovery key (64 characters, shown in blocks of 4) and the optional passkey open the backup. Once the
vault is on, the backup of before is only a way into the vault for an account that has none yet (§2.6, Migration);
in the vault's dry run the app still keeps and writes it (OyIP §2.6, Rollout).

### 2.5 Linking a device

**Configured** ([OyIP §2.5](https://github.com/chriopter/Oy/blob/main/protocol/SPEC.md#25-linking-a-device)):
`link = true`, more than one device per account (false would make a new phone replace the device). Link v1 as OyIP says;
Link v2 only once the vault is enforced (§2.6). The CLI shows and takes the link's text (`yo-link:`, `yo-link2:`).

### 2.6 Vault and doors

**Configured, extended** ([OyIP §2.6](https://github.com/chriopter/Oy/blob/main/protocol/SPEC.md#26-vault-and-doors)).
The vault, its doors and the roster (format 3, a chain of signed rosters) are OyIP's (§2.6). Yo's apps, the CLI and the
core speak it (since Oy v0.6.5); Yo's section does not set `vault = true` yet, so it is on only where an operator sets
it (Yo's own hub: not yet). Its rollout keys are OyIP's too (§2.6, Rollout): `vault_offer` (false pauses new
migrations), `vault_min_build` (the first build per platform shown the vault, `ios/…`, `android/…`, `cli/…`),
`vault_enforce` (the old path off, day X: once the vault says `"enforced"` it stays so) and `vault_reset` (test networks
only, never Yo's live app); Yo's section sets none. In Yo:

- **Scope.** The app pins the network (the hub name it pins the keys for) and the app `yo` (`set_vault_scope`, at
  each start): an identity bound for another network or app is none here (OyIP §2.6, Scope). Only development builds
  make a vault again that a test network's operator reset (`allow_vault_remake`).

- **Doors.** The recovery key (64 characters, shown in blocks of 4, once, when it is made: no device and not the vault
  keeps it; a lost one is replaced by a new one), passkeys (several, at most 7, each its own door in a password
  manager; removing one draws a new vault key; their names live in the vault), the synced keychain (iCloud Keychain /
  Google Block Store, automatic; none in the floss build): each device its own beside the others' (at most 8, OyIP
  §2.6), so signing in on one never costs another its way back. One iPhones share by one iCloud Keychain is one door.
  Signing in through the vault notes on the device that a door is to come, until it is saved: only by that note is one
  made up for later. At each start a device's door that opens nothing any more (an app of before replaced it) is made
  anew, in the dry run too; an iCloud Keychain item the person took out stays out. The synced keychain item holds only
  the keychain door's secret (item version 4), never the account key or the recovery key. In the dry run the item of
  before stays the account's until day X; an item that could not be read is not one that is not there: no door is made
  and nothing written for it. The door's secret waits beside it, on iOS in a synced item of its own, on
  Android on the phone only. The account key goes into the item without asking the hub, unless this device knows by
  itself that the account is its vault's (`in_vault`: linked into one, or the old path off): then only a door does,
  and until it has one (or while a device signed in through the vault has not heard yet whether the old path is off, or
  one that heard so could not note it) the item stays as it is and the app says that there is no backup. A door in the
  item is never replaced by the account key.
- **Migration.** At each start the app runs the one-time step where the hub offers the vault; the item is rewritten as a
  door item only after the core checked the vault at the hub. A new phone comes back through the keychain door on its
  own (Android: with a tap on the saved account); typing the recovery key or using a passkey tries the vault's door
  first, then the backup of before (§2.4) for an account that has no vault yet. The CLI moves an account in by hand
  (`yo vault migrate`), only with a recovery key saved there.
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
| ↳ `With` 8 name | `opaque name<1..64>` | | OyIP §3.2: the recipient's username, in sent transcripts to own devices only, for an accepted contact |
| 14 Connect | `uint8 kind; opaque code[32]` | no | [services](#35-services); matched by code |

- **Absent content is a Yo.** A Yo with an empty body, or with no kind that says what it carries, is a plain Yo.
  Receivers MUST skip unknown `With` kinds and still show the Yo.
- A `With` list, if present, MUST name at least one kind.
- Of a photo and a video, receivers MUST take the photo.
- Only a Yo carries a group, a profile key or a name; receipts and the other control messages carry none.
- A plain Yo is 13 bytes (53 with the profile key).
- Connect kinds: 0 connect by link code · 1 end by fresh code · 2 connected · 3 refused · 4 ended · 5 decline without
  reply.
- Reserved: types 3–5, 7 and 9 (app types OyIP leaves to Yo, never sent); `With` 1–3.
- New Yo data is a new `With` kind. Receivers MUST drop an unknown type as OyIP §4.1 says: acknowledged, not shown,
  answered with nothing (no receipt, no error), counted among the dropped messages (`Unsupported`).

**Media.** Photos and videos are view-once: encrypted as OyIP says (§3.2, §4.3), and clients SHOULD delete file and
key after viewing. They SHOULD NOT resend a `Media` among the last 64 per recipient; new members still get theirs.

**Shown.** A Yo (type 1, with a photo or video or not) is Yo's one shown type (OyIP §3.2): it carries the profile key
(§3.3), is urgent (§4.2; its own-account copies not), counts as unread and gets a receipt: between two people each time, in a
group rarely (OyIP §3.2, after six hours without sending). Connect (14) is not shown.

**Seen.** A Yo counts as seen for the whole account once one of its devices shows it (the list in front, or on Android a
notification's Yo Back or Mark as read): the others drop its notification and badge (OyIP §3.2 Sync Read). Senders
learn nothing of it.

**Control messages** (OyIP's, handled as OyIP says):

| Type | In Yo |
|---|---|
| 2 Profile | Not sent: a contact is shown by username. Received as OyIP says (from apps of before). |
| 6 Receipt, 8 Group, 10 ProfileKey | Adopted. |
| 11 Probe, 12 ProbeReply | Adopted; the apps' round-trip check in Settings probes the service `PING` (§3.5). |
| 13 Sync | Adopted: Read (Seen, above) and StorageChanged. |

- **Not delivered.** A Yo to a contact that waited until its end (OyIP §4.1, `Event::NotSent`) turns the contact's bar
  to "Not Delivered", without push, sound or banner and always in the same words: the app names no reason and hints at
  none. A tap asks and sends nothing by itself: "Try Again" or "Cancel" (the line stays). Plain Yos go again as one,
  photos and videos each. The line goes with the choice, with a later Yo the hub took, and with the contact removed or
  blocked. The phone keeps for it only what the Yos carried, sealed: of a photo or video the reference and key of the
  hub's file, 20 a contact, 28 days.
- **A Yo that waits for a friend's new key alone** says "Sent Yo", as one to a phone that is off, and nothing of it is
  told later: not on the bar, in a notification, by the command line, in a count or an exit code. It could be a block
  (§3.3). After 24 h it ends, unsaid (OyIP §3.3). Removing the friend and adding them again asks for the key.
- **When a wait ends.** For a group's endorsement after 3 days (OyIP §3.4). For a limit, a full inbox or a sender
  certificate only after 30 days (OyIP §4.1). A plain Yo's line is kept 28 days from that end. Known limit: a photo or
  video that waited so long is gone at the hub, so its bar says nothing.
- **In a group** the sender is not told that one member did not get a Yo: the event says so, the apps show nothing yet.
- What else the hub has not taken yet says "Waiting to Send" everywhere (list, watches, widgets, Siri), never "Sent". A
  Yo still on its way after half a second says "Sending" in the list.
- **Yo Not Sent Yet.** One silent notification on this phone, 15 minutes after the app was left, while a Yo, photo or
  video of the person's own waits for this phone to send it. It names nobody, comes once for each, never while one may be
  on its way, and goes once all is sent. On the iPhone only for what the app itself keeps, not for what waits in the core's
  outbox. No push, and the hub learns nothing of it.
- **After a long wait**, or a new start of the app, the device's inbox is asked before what waited goes, once for all of
  it. Only the hub's clear answer that another device has the account holds it back. A new Yo tapped while nothing
  waits goes at once, without that question.
- **Some Yos are missing.** A device that was off for long says so once, when the hub noted it (OyIP §3.2, Left out).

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
- Blocking is local and says nothing to the blocked sender: with no group in common they see what they see of a friend
  whose phone is off, whatever they send and however often (§3.2). What they write meanwhile is never shown, not after
  the block is taken back either (OyIP §3.3, Blocking); only what was written within a minute before that may be.

### 3.4 Groups

**Configured, extended** ([OyIP §3.4](https://github.com/chriopter/Oy/blob/main/protocol/SPEC.md#34-groups)). Groups
are OyIP's (§3.4). In Yo:

- At most as many accounts as the hub's `group_size` says (`[apps.yo.limits]`, OyIP's default 20, at most 100); an app
  asks for it (`/.well-known/yo-hub`) as its sheet to make or grow a group opens. The title is 1–32 bytes.
- Several friends are added in one change, told in one picture. Whoever cannot be added (the group is full, blocked here,
  an app too old for sessions) is left out and named with the reason; the others are added all the same. While the hub
  is asked about them, Yos go out and come in; the change is made on the group as it is then.
- An app from before 1.1 in a group past 20 receives and sends as any member; renaming (from 21 members on), leaving
  (from 22 on) and removing (while more than 20 stay) fail there ("Something Went Wrong") until it is updated: the app
  refuses, not the hub. Leaving, it has sent "X left" by then, and is in the group all the same; a member with 1.1 can
  remove it. Its list says "25 of 20" and offers nobody to add. Invited past 20 by a stranger it sees the request with
  every member: its yes joins on the device and its Yos arrive, as a contact's or, where a member's app has not answered
  yet, as a request; the hub keeps it as invited until the update. From 22 members on its no fails too and the request
  stays (blocking works).
- Friends who never answered are strangers to the hub: a new group reaches 20 of them at once, the others about one an
  hour (OyIP §4.1). The sheet says so before the group is made, and the group's bar says "Waiting to Send" after a Yo
  or media to it as long as one waits for such a member.
- Past the hub's limit by address (`429`, many phones on one Wi-Fi) a Yo is kept in the core's saved outbox, also a
  first one to someone, and goes once, by itself, also after a restart: the bar or the banner says "Waiting to Send",
  never "Not Sent". From Siri, a widget or the share sheet too: the app sends it when it next runs. Taking the friend
  off the list drops it; a block pauses it until the unblock. A photo or video waits in the app's line the same way.
- One tap on an Android widget is one Yo, however often Android stops its work and runs it anew: the tap's number is saved
  with the Yo in the outbox.
- A photo or video that could not go for now says "Waiting to Send" and is tried again by itself: without a connection
  for as long as it takes, and at once when a network comes; past the hub's limit the same. "Not Sent · Tap to Retry" it
  says only once the hub refused it, or answered eight tries in a row with an error of its own.
- A Yo the core could not queue without a connection (the first to a friend) is kept by the app, from the tap on, and says the same.
- Yo ended in the middle of sending a photo or video never makes two of it: its blob's id is saved with the message in the
  outbox.
- An upload whose bytes still leave goes on, however slowly, within the time the hub gives it. One on which nothing leaves
  any more, while the hub answers on a new connection, is given up and goes again, or goes a second time beside it, under
  the same blob id: the hub keeps and counts it once.
- What is on its way as the app is left goes on for the time the system gives: on Android a worker, also after the app was
  swiped away; on the iPhone the background time iOS allows, the rest once Yo is open again.
- A phone whose storage is full keeps the account and every Yo, says so until there is room, and goes on by itself then.
- A group Yo is a type 1 with `With` 6; one blob serves them all. It creates no direct chat. When the hub names
  `group_send: true` in `/.well-known/yo-hub` (`[apps.yo.group_send]`), groups from 20 members on (19 other accounts whose
  devices read them) send it encrypted once with a sender key over `POST /v1/group-send` (OyIP §3.4); otherwise, for
  members without the key, and on a `404` (which turns `group_send` off at once), each account gets a pairwise delivery.
  Apps and the CLI check `/.well-known/yo-hub` at start, once a day while running, and on a hub change, and save the
  flag in `state.db` for extensions and offline starts.
- A group from a stranger is a request, like a Yo: accepted by joining, declined by leaving.
- Before leaving, an app tells the others with a picture ("LEO left FAMILY"). With nobody else in the group (asked after
  a fresh read of the inbox) it leaves at once and the group ends; what waits for a group left or empty is dropped.

### 3.5 Services

**Extended** ([OyIP §3.5](https://github.com/chriopter/Oy/blob/main/protocol/SPEC.md#35-services)). OyIP leaves what a
service keeps and how it answers to the app; this is Yo's.

Services are bots (§2.1) whose Yo account lives on our servers, a linked device of it on each node (§4.5). A Yo to a
service is end to end with the service's account (OyIP §3.5), **not with a person**: the executor (Oy's service host,
§4.5) holds the account and decrypts what you send it. A script decides the answer; it gets no keys, no network and not
who you are. To the Oy server they are ordinary clients (OyIP §3.5). Their accounts are stateless (OyIP §3.3): no friend
list, no receipts for what they get.

```
Yo        phone ◄─encrypted─► hub ◄─► executor ◄─► script
Bridge    other service ──► Oy: /v1/svc/NAME/hook/… ──► executor ──► script
```

- The executor MUST keep per Yo only service, direction and time. It MAY keep the user id only while a reminder waits
  or for a connected user. A reminder's row goes once it is sent, at the latest a day after its time; an
  ended connection leaves a mark for 15 minutes, so that no older request connects again; the key of a removed row, which
  names the user, goes a day later (OyIP §4.5). Without a mesh a finished reminder's user stays readable 7 days. After
  that only the count remains.
- Content MUST NOT be stored; the script answers and its input is discarded.
- Bridges: a connection stores only hashes of the call secret and the id the other side knows; connect requests expire
  after 600 s, OAuth codes after 300 s. For a connected user the executor keeps the last 50 items for the other side
  to fetch: at most 50 a fetch, of the last 7 days; an older one goes.
- A connection travels as type 14 Connect (§3.2) between the user and the service. Its state, and since when it is
  connected, are in the storage (§4.3), the same on every device: Settings › Services lists the connected
  services, since when, and Disconnect (an end by fresh code), beside the others of the catalog.
- The catalog comes from the hub inside OHTTP (`/v1/services`, OyIP §4.5), never from `api.justyo.app`, which is for the
  web. An app asks only while Settings › Services is open, at most once an hour, for a logo once, and keeps both; a hub
  without it changes nothing. A bridge with `open` false is not offered, only shown while connected. The catalog is not
  trusted: an app takes only plain names, short texts, logos by the catalog's own paths and links to hosts it knows,
  and asks before it opens one.
- The connection is Yo's alone (the client takes type 14 itself, OyIP §3.2, and `s` is an app field, OyIP §4.3). A
  service's answer counts only with the code it was asked by (`w` for connected or refused, `e` for ended); connected
  sets `s` (since) unless already connected, an end clears it. A changed connection's time is set past the stored one;
  `s` merges as every field (per user `[value, ms]`, the newest wins, ties to the bytewise larger JSON). A waiting code
  counts for 600 s. A user's connect, end and decline go to the service, at most 256 waiting, none from a blocked user.
- Each service declares its names, triggers and allowed calls in its manifest
  ([yo-services](https://github.com/YoAgain/yo-services)); anything else is refused.

## 4. Net

### 4.1 Transport

**Configured, extended** ([OyIP §4.1](https://github.com/chriopter/Oy/blob/main/protocol/SPEC.md#41-transport)).
Envelopes, padding, signed requests, endpoints and status codes are OyIP's.

- **OHTTP.** Yo's apps pin, per hub, the ML-KEM-1024 key configs with key ids 3 (in use) and 4 (the spare), from
  oy-client's `ohttp::PINNED`; the development hub has one pin. No X25519 pin; no fallback to direct requests.
- **Trust roots.** Yo's apps pin four for the live hub (in use, its offline spare, the service seed's, the spare
  seed's) and three for the development hub (no spare seed), the same ones on every platform. A server certificate
  counts by the root that signed it: clients check no key id.
- **`Yo-App`.** Clients MUST name the app as OyIP §4.1 asks, `yo/PLATFORM/BUILD[ VERSION]`: `yo/ios/YYYYMMDDHHMM`,
  `yo/android/YYYYMMDDHHMM` (development builds `yo/android/0YYYYMMDDHHMM`: digits, never taken for a Play build),
  `yo/cli/YYYYMMDDHHMM` (the CLI: inside every wrapped request). The standalone
  watch apps, not released yet, are `yo/watchos/…` and `yo/wearos/…`. Release builds add the version; Android's tags it
  with the install source as build metadata, `+play`, `+fdroid` or `+github`, the store or download the build was made
  for (self-reported, for counts). Platforms `ios`, `android`, `cli` are what `min_build` names. Yo 1.0.3 and before
  send the form of before apps (`ios/…`, `android/…`, the CLI `yogpt/…`), which still names `yo` until `min_build`
  excludes it (OyIP §4.4, Kept). A bot is told by its bot marker (§2.1), not by its header.
- **Limits.** The rates and quotas are the server's defaults (OyIP §4.1); Yo's section sets only the group size
  (§3.4). An operator may set its own, as Yo's hub does for new accounts per address: clients go by the `429`, never by
  a number.
- **Inside OHTTP.** The apps and the CLI name `Yo-App` inside every wrapped request too (`use_app`, Oy's
  `Ohttp::with_app`): the hub takes that one first; the outer one, which the TLS proxy may change, is for apps from
  before. From Yo 1.1 the apps name it only inside, as the CLI does, not on the outer request (nor on a ticket
  transfer, which carries the one sealed in its ticket). The apps' direct requests (discovery) still name it; the CLI's
  never.
- **Round trip** (`Yo-Rtt`). Adopted: reported as OyIP says by oy-client's OHTTP transport.
- **Relay** (`Oy-Relay`, OyIP §4.1 Relay). Adopted from Yo 1.1 by oy-client's `relay`: the apps send their OHTTP posts
  and ticket transfers to the nearest node's host the hub names (one label under `justyo.app`, its name the operator's
  to change: clients take it from the hub, never from a list), kept across launches in a file of the app's
  (`use_relay_store`). Once more to `hub.justyo.app` only when the proxy says no node got it (`421`, `530`), or for a
  listed request safe twice (a fetch, an acknowledgement, a ticket's download, …); a Yo, a link's bundle or a photo
  upload whose answer was lost is never sent again by it (OyIP §4.1 Relay: nothing lost or taken twice). The hub the app
  talks to stays `hub.justyo.app`: its pins, trust roots, zkgroup parameters and the vault's scope are by that host, and
  discovery and every direct request go only there. The CLI follows it for its wrapped requests, keeps the name beside the
  account (`relay`), and takes photos and videos from the shared host.
- **Support.** Yo's apps also use the support and crash endpoints (`/v1/help/*`), which are not part of OyIP: messages to
  the team and its answers, reports of users, crash and error reports, by a random install id, never the account. All
  of them go inside OHTTP, on the anonymous line, never direct instead: while OHTTP does not work (no hub reached, a pin
  or certificate refused) a crash or error report, one about just that included, waits on the phone and goes later. One
  answered inside with a `4xx` but `426` and `429` is dropped and counted. The hub takes them direct from apps from
  before.
- **Outside OHTTP.** OyIP's closed list (OyIP §4.1, "Outside OHTTP") holds for Yo, with what Yo adds below. A new
  path of Yo's outside OHTTP MUST be added here, with who sees what, before it ships.
  - Push: APNs for iOS, FCM for the Play build, UnifiedPush for the floss build when a distributor is installed
    (§4.2). The UnifiedPush distributor (ntfy or another) is the person's choice, not Yo's: it gets each wake-up from
    the hub (the hub's IP, time, size, `Urgency`, the wake-up encrypted), and its own app on the phone keeps a
    connection to it. The floss build's kept connection without a distributor is not a path of its own: it waits on
    the inbox inside OHTTP.
  - Media, discovery, attestation, keychain and passkeys: as OyIP's list says. Support and crash reports on it are
    only those of apps from before.
  - Services (§3.5): the other side's calls and the browser's steps of connecting (`connect`, the connect page's
    question) go to `api.justyo.app`, which any node's hub answers, direct, through Cloudflare (Cloudflare and the hub
    see the IP, time and the call); the executor's calls to the other side leave from the node (the other side sees the
    node's IP, time and what the call carries, which is what the person connected it for); so does a picture it fetches
    from a public address that side names (that host sees the node's IP, time and the address).
  - Links the app opens or shares (invite links, justyo.co pages, the store pages, a partner's own pages after
    connecting) open in the browser or the store, not through the hub: that site or store, and a proxy in front of
    it, sees the IP, time and the address opened (an invite link names a username; a fragment after `#` stays in the
    browser).
  - The OHTTP request itself: from Yo 1.1 the TLS proxy sees only IP, time and size. Apps before 1.1 also send
    `Yo-App` outside the wrapped request (Inside OHTTP above), so for them it sees the platform, build, version and
    install source too.

### 4.2 Accounts

**Configured** ([OyIP §4.2](https://github.com/chriopter/Oy/blob/main/protocol/SPEC.md#42-accounts)). Registration,
hub prekeys and several hubs (the split fetch) are OyIP's.

- **Devices.** Up to 16 per account, by `link = true` (§2.5).
- **Minimum builds.** `min_build = []` by default: no build is refused (`426`). Yo's hub has
  `["ios/202611242239", "android/202611242239"]`: it refuses the apps' builds before that, and none of the CLI.
- **Attestation.** `[apps.yo.attestation] enabled = false` by default, on at Yo's hub;
  `play_package = "app.justyo.android"`; the operator fills in the Play Integrity keys and `apple_app_ids`.
  `apple_development` is for the development hub only, never live.
- **Push** (`[apps.yo.push]`). On. Senders SHOULD mark a Yo, with a photo or video or not, urgent (OyIP §4.2). The push
  carries no content; its text is the server's configuration for Yo: alert "You may have received a Yo", sound `yo.caf`,
  category `yo`, data key `yo`, APNs topic `app.justyo.ios`; the APNs key and FCM service account are the operator's
  files. On the iPhone the notification extension reads the inbox and puts who wrote in the text's place; with nothing new
  it shows the newest Yo's notification again, quietly, or without one "No new Yos", only when that is certain. UnifiedPush (platform 4, OyIP §4.2) is off by default (`unifiedpush`, not set in Yo's section), on at Yo's hub:
  a hub without it answers its `PUT /v1/push` `400` and the floss build keeps its connection. The hub taking the address is
  no proof that the distributor wakes Yo, and the hub does not tell the app of a push that failed: the floss build lets
  its connection go only once a wake came through the current address, and takes it back when a Yo is there a minute
  without its wake (it looks into the inbox once an hour for that), or the hub refuses the address. One place decides
  which of the two wakes Yo (`PushWays`), and Status shows what it decided; with neither, since Android lets no
  connection start from the background, a notification asks to open Yo. Status › Push Via also chooses the distributor.

  | Client | Push platform |
  |---|---|
  | iOS, App Store and TestFlight | 1 APNs |
  | iOS, Yo Dev | 2 APNs sandbox |
  | Android, Play build | 3 FCM |
  | Android, floss build (F-Droid, the GitHub release APK) | 4 UnifiedPush when a distributor is installed and the hub takes it, else 0 none; until a wake came through it, a kept connection (foreground service) waits on the inbox |
  | CLI | 0 none |

### 4.3 Storage

**Configured, extended** ([OyIP §4.3](https://github.com/chriopter/Oy/blob/main/protocol/SPEC.md#43-storage)). Blobs are
kept until fetched, at most `blob_days` (14 in Yo's section, §4.4). What is picked once from the library or shared to
Yo and sent to several chats is one blob (OyIP §4.3, "One upload for several chats"): the first Yo goes at once, a minute
after the last the app names how many fetches it is for. A photo or video from the camera is a blob for its chat alone. Storage is OyIP's record with OyIP's fields, and two
of Yo's (an app's field, OyIP §4.3): `"b": { "<user id>": [true, ms] }`, the friends that are bots, so a device linked
later shows them so too (never taken back); and `"s": { "<user id>": [{ "n": name, "c": connected, "w": waiting link code,
"x": refused, "e": ending code, "s": connected since (ms) }, ms] }`, the services connected (§3.5). Photos and videos are
blobs as §3.2 says.

### 4.4 Apps

**Configured** ([OyIP §4.4](https://github.com/chriopter/Oy/blob/main/protocol/SPEC.md#44-apps)). Yo is the app `yo`,
also the app of every account, name, group and help thread from before apps. Its section,
[`yo.oy-app.toml`](../yo.oy-app.toml), is the defaults for any operator; an operator overrides values in its own
config (oy-deploy merges both). No secrets in it. Yo's own hub overrides, among others, `names` (§2.2), `min_build`,
`unifiedpush` and `attestation` (§4.2). The defaults:

| Key | Default | § |
|---|---|---|
| `server_certificate`, `zk_params` | `yo/server.cert`, `yo/zk.params`: Yo's own key id and zkgroup params | 4.1, 3.4 |
| `min_build` | `[]` | 4.2 |
| `link` | `true` | 2.5 |
| `vault` | not set: off | 2.6 |
| `vault_offer`, `vault_min_build`, `vault_enforce`, `vault_reset` | not set (with the vault: offered, every build, dry run; never reset) | 2.6 |
| `names` | `min = 3`, `attest = false`, `min_attested = 4`, `min_unattested = 8` | 2.2 |
| `limits` | `group_size = 20`; rates the server's | 3.4, 4.1 |
| `group_send` | not set: off | 3.4 |
| `totals` | not set: no cap | 4.4 |
| `retention` | `envelope_days = 14`, `blob_days = 14` | 4.1, 4.3 |
| `push` | on, texts as §4.2; `unifiedpush` not set: off | 4.2 |
| `attestation` | off, `play_package` as §4.2 | 4.2 |

### 4.5 Services

**Adopted** ([OyIP §4.5](https://github.com/chriopter/Oy/blob/main/protocol/SPEC.md#45-services)). Yo's services run on
the mesh as OyIP §4.5 says: every node runs each pinned service in its sandboxed runner, each instance a linked device
of the service's account. Oy's service host ([`svc-host`](https://github.com/chriopter/Oy/tree/main/svc-host)) claims a
Yo before it answers, or answers first at the node the Yo came in at and writes claim and done beside the send
(OyIP §4.5, Local first). It keeps its book (connections, reminders) in Oy's shared state and its reminders as Oy's
timers, and takes bridge calls as web calls (`/v1/svc/NAME/hook/…`, from outside `api.justyo.app/NAME/…`). Without Oy's
socket (`OY_SVC_SOCKET`) it runs as a plain client (§3.5), without bridges.

## 5. Considerations

### 5.1 Known limits

**Extended** ([OyIP §5.1](https://github.com/chriopter/Oy/blob/main/protocol/SPEC.md#51-known-limits)). Also: what you
send a service is read by its executor (§3.5), on every node of the mesh (§4.5); the comfort of §1.1, among it the
keychain door (OyIP §5.1).

### 5.2 Planned

**Extended** ([OyIP §5.2](https://github.com/chriopter/Oy/blob/main/protocol/SPEC.md#52-planned)). For Yo the vault
comes with `vault = true` in Yo's section (§2.6), then day X with `vault_enforce`; the backup of before goes with it.

### 5.3 References

**Adopted** ([OyIP §5.3](https://github.com/chriopter/Oy/blob/main/protocol/SPEC.md#53-references)).

## 6. Yo only

### 6.1 The app's list

The app's list (order, colours, what a row says) is not protocol.

### 6.2 Invite links

`https://justyo.co/NAME` (a universal link / App Link) and `yo://NAME` add NAME as a contact (§3.3), kept until the
list can add it, also through sign-up; a link to one's own name is dropped. justyo.co's own one-part pages are never
an invite: `privacy`, `security`, `terms`, `legal`, `faq`, `support`, `services`, `cli`. Apps MUST NOT take them for a
name (both hold this list), whatever the site's association files send to the app. A service's connect link
(`yo://services/…`) is not an invite (§3.5), nor are the apps' own `yo://camera` and `yo://open`.

Your Code, the QR code, is that link with the mark of the account key after it: `https://justyo.co/NAME#k=MARK` (OyIP
§2.3). A browser does not send it and apps of before skip it; the link as text goes without. An app that reads it and
finds the hub naming another key adds nobody and says so; the same key is noted as *matches the code* once NAME is a
contact. Anything else after `#` is no mark.
