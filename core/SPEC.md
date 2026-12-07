# YoIP – Yo over OyIP

Status: draft. YoIP is what Yo adds to [OyIP](https://github.com/chriopter/Oy/blob/main/protocol/SPEC.md), the protocol
of [Oy](https://github.com/chriopter/Oy). OyIP defines everything not written here: identity and recovery, sessions,
frames and the control messages (types 2, 6, 8, 10, 11, 12, 13), envelopes and sealed sender, contacts, groups,
transport, accounts, storage and apps. Section numbers below are OyIP's. Yo is the app `yo` (§4.4).

Code: [`src/content.rs`](src/content.rs) is the content, [`ui/src/list.rs`](ui/src/list.rs) the app's list,
[`../services`](../services) the services. Keywords are BCP 14's, as in OyIP §1.3.

## Content

A message is an OyIP `Frame` (§3.2). Yo's types and attachment kinds:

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
| ↳ `With` 8 name | `opaque name<1..64>` | | OyIP §3.2: the recipient's username, in sent transcripts to own devices only |
| 14 Connect | `uint8 kind; opaque code[32]` | no | [services](#services); matched by code |

- **Absent content is a Yo.** A Yo with an empty body, or with no kind that says what it carries, is a plain Yo. Receivers MUST skip unknown `With` kinds and still show the Yo.
- A `With` list, if present, MUST name at least one kind.
- Of a photo and a video, receivers MUST take the photo.
- Only a Yo carries a group or a profile key; receipts and the other control messages carry neither.
- A plain Yo is 13 bytes (53 with the profile key).
- Connect kinds: 0 connect by link code · 1 end by fresh code · 2 connected · 3 refused · 4 ended · 5 decline without reply.
- Reserved: types 3–5 and 7; `With` 1–3.
- New Yo data is a new `With` kind. Receivers MUST report an unknown type, not refuse it (OyIP §4.1).

**Media.** Photos and videos are view-once: encrypted as OyIP says (§3.2, §4.3), and clients SHOULD delete file and key after viewing. They SHOULD NOT resend a `Media` among the last 64 per recipient; new members still get theirs.

**Push.** Senders SHOULD mark a Yo, with a photo or video or not, urgent (OyIP §4.2). The push carries no content; its text is the server's configuration for Yo ([`yo.oy-app.toml`](../yo.oy-app.toml): "You may have received a Yo").

## Contacts and requests

Admission, access keys and blocking are OyIP's (§3.3). In Yo:

- A Yo or an add makes a contact, and restores a removed one. A Yo from a stranger is a **request**: it is held apart, and no receipt, key or error goes back until it is accepted, by accepting, adding or replying.
- Clients MUST attach the profile key (`With` 7) to every Yo to contacts and joined members.
- "Requests from strangers" is on by default. Off, clients drop strangers and unjoined groups silently.
- Blocking is local and says nothing to the blocked sender.
- The app's list (order, colours, what a row says) is not protocol.

## Groups

Groups are OyIP's (§3.4). In Yo:

- At most 20 accounts; the title is 1–32 bytes.
- A group Yo is a type 1 with `With` 6, sent pairwise to each member; one blob serves them all. It creates no direct chat.
- A group from a stranger is a request, like a Yo: accepted by joining, declined by leaving.

## Account and devices

The vault, its doors and the roster are OyIP's (§2.6), on for Yo once `yo.oy-app.toml` has `vault = true` (not yet). In Yo:

- **Doors.** The recovery key (64 characters, shown in blocks of 4), passkeys (several, each its own door; removing one draws a new vault key), the synced keychain (iCloud Keychain / Google Block Store, automatic). The synced keychain item holds only the keychain door's secret (item version 4), never the account key or the recovery key.
- **Migration.** At each start the app runs the one-time step where the hub offers the vault; the item is rewritten as a door item only after the core checked the vault at the hub. A new phone comes back through the keychain door on its own; typing the recovery key or using a passkey tries the vault's door first, then the backup of before (§2.4) for an account that has no vault yet.
- **Backup status.** Nothing to say with a confirmed recovery key or a passkey; "add a second way back" with only the keychain door; a clear warning with no door but this phone.
- **Devices.** Removing a device takes a new vault key it never sees (§2.6).
- **Install source.** Android release builds tag the `Yo-App` version (OyIP §4.1) with build metadata: `+play`, `+fdroid` or `+github`, the store or download the build was made for (self-reported, for counts).
- **Seen.** A Yo counts as seen for the whole account once one of its devices shows it (the list in front, or on Android a notification's Yo Back or Mark as read): the others drop its notification and badge (OyIP §3.2 Sync Read). Senders learn nothing of it.

## Bots

An account MAY declare itself a bot (OyIP §2.1). Apps SHOULD show a bot symbol.

## Services

Services are bots whose Yo account lives on our server. They are **not end-to-end** with the service: the executor holds the account and decrypts what you send it. A script decides the answer; it gets no keys, no network and not who you are. To the Oy server they are ordinary clients (OyIP §3.5).

```
Yo        phone ◄─encrypted─► hub ◄─► executor ◄─► script
Bridge    other service ──► api.justyo.app/NAME/… ──► entrance ──► executor ──► script
```

- The executor MUST keep per Yo only service, direction and time. It MAY keep the user id only while a reminder waits or for a connected user; a finished reminder's user stays readable 7 days, then only the count remains.
- Content MUST NOT be stored; the script answers and its input is discarded.
- Bridges: a connection stores only hashes of the call secret and the id the other side knows; connect requests expire after 600 s, OAuth codes after 300 s. For a connected user the executor keeps the last 50 items for the other side to fetch.
- Each service declares its names, triggers and allowed calls in its manifest ([yo-services](https://github.com/YoAgain/yo-services)); anything else is refused.
