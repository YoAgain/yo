<p align="center">
  <img src="dev/readme-banner.png" alt="Yo. It's that simple." width="200">
</p>

<p align="center">The 2014 one-tap app is back.<br>
Tap a name to send an encrypted Yo, photo or video.</p>

<p align="center"><a href="https://justyo.co">Web</a> · <a href="https://apps.apple.com/app/id6834493649">App Store</a> · <a href="https://testflight.apple.com/join/V3wa1DeX">TestFlight</a> · <a href="https://play.google.com/apps/testing/app.justyo.android">Play Store</a></p>

## Under the hood

Every Yo is end-to-end encrypted with the Signal protocol, and all apps share one [Rust core](core).<br>
They talk to [Oy](https://github.com/chriopter/Oy), a Signal server that runs as a mesh near the users via [Murmur](https://github.com/chriopter/murmur); bots live in [yo-services](https://github.com/YoAgain/yo-services) ([spec](core/SPEC.md)).

<details>
<summary><b>App</b></summary>

#### Core

- **One core** for iOS, Android and CLI: account, sessions, groups, local database. It is Oy's client core
  (`oy-client`) with Yo's layer on top ([core](core)).
- **Apps add** UI, push and the keystore.
- **New phone:** friends, groups and settings come back via encrypted Account Sync; messages don't.
- **Crash reports:** on by default, off in Settings › Status; random install id, no content.
- **Migrations:** old CLI, database and Keychain formats are converted once.

| | iOS | Android |
|---|---|---|
| Account key | iCloud Keychain | Google Block Store |
| Device keys | Keychain | Keystore |
| Push | APNs | FCM, or UnifiedPush / a kept connection on F-Droid |
| UI | SwiftUI | Compose, Material 3 |

<a id="ios"></a>
#### iOS

- SwiftUI, iOS 26; share sheet, stickers, widgets, Apple Watch.
- Built on Linux with [xtool](https://github.com/xtool-org/xtool), no Mac: `apps/ios/dev/core.sh`, then `apps/ios/dev/push.sh`.
- The Rust core is one shared framework (`apps/ios/YoCore`, `YoCore.framework`), loaded by the app and its extensions.

<a id="android"></a>
#### Android

- Kotlin, Jetpack Compose; flavors `play` (FCM, Google backup) and `floss` (F-Droid, GitHub APK), tagged in `Yo-App` as `+play`, `+fdroid` or `+github`.
- `apps/android/dev/bootstrap.sh`, then `./gradlew assemblePlayDebug`.

<a id="languages"></a>
#### Languages

- Settings in English, German, French, Japanese, Russian, Spanish, Portuguese (Brazil), Italian, Korean and Greek: Auto follows the phone, Look › Language keeps one on this device. The notification "Yo Not Sent Yet" follows the same language. The rest (the list, its controls, the camera, sign-up, the other notifications) stays English; "Yo" is never translated.
- A language is one file per app: `apps/ios/YoApp/Resources/Settings/<code>.strings`, `apps/android/app/src/main/res/values-<code>/settings.xml`. `dev/check-settings-l10n.py` (Test, Android) fails on a missing key, English left in Settings or a text much longer than its English; `apps/ios/dev/sim/settings_shots.py` and `apps/android/dev/settings_shots.py` photograph every page and fail on a row that wraps or is cut.

<a id="cli"></a>
#### CLI

- `yo`: a Yo account on the command line. Text on a terminal, JSON when piped or with `--json`; bots use `yo listen`.
- `yo signup NAME` makes an account (a bot unless `--human`), `yo signin --link` signs in to yours from the app.
  `yo lina` sends a Yo, `yo tui` (or bare `yo`) opens the friend list as Yo bars. `yo help` lists the rest.
- **Bots:** the normal CLI is fine for bots with few contacts. For bots that answer many people, use `--stateless`
  (`yo signin --link --stateless`, or `yo stateless on`): no friend list and nothing kept per person, set once per
  account on a device. The services on an Oy mesh run so.
- **Not sent:** when `yo listen` says `not_sent`, a Yo was given up: the friend's key had changed and the new one never
  came. `yo send NAME --as-request` sends it as a request instead; **Yo's server then sees who it is from**, which it
  never does otherwise. For one person, not for a group. **An agent or script uses it only when the person asked for
  exactly this**, never by itself.
- **Replaced or removed:** when the hub says that this device is no longer the account's, `yo send` ends with "this device
  was replaced" and exit code 3 (`yo help exit-codes`).
- **Nearest node:** requests go to the node the hub names, as the apps' do; photos and videos come from the shared host.
- **Install:** download `yo-linux-x86_64`, `yo-linux-aarch64` (static) or `yo-macos-arm64` from the
  [latest release](https://github.com/YoAgain/yo/releases/latest), check (`shasum -a 256 -c yo-linux-x86_64.sha256`,
  `gh attestation verify yo-linux-x86_64 -R YoAgain/yo`, offline `--bundle yo.sigstore.json`), then `chmod +x` and move
  it into a directory in `PATH` as `yo`.
- **From source:** `cargo build --release -p yo-cli` (needs `protoc`).

</details>

<details>
<summary><b>Services</b></summary>

<a id="services"></a>

- Bots (PING, YoGPT) and bridges (IFTTT), one folder each in [yo-services](https://github.com/YoAgain/yo-services).
- Oy runs each of them itself ([OyIP §4.5](https://github.com/chriopter/Oy/blob/main/protocol/SPEC.md#45-services): `oy service-host`, `oy service-script`) with the service's own Yo account; a bridge's calls (catalog, OAuth, `api.justyo.app`) reach it at any node.
- End to end with the service's account, **not with a person**: the service decrypts what you send it.
- **On the mesh**: Oy runs every service on every node, each copy a linked device of its account, all of a node in one sandboxed runner; the node a Yo came in at claims it first, none is answered twice, and what a service remembers (connections, reminders) is the mesh's. `yo listen` gives each Yo, and each round-trip probe, its claim id and its inbox id; Oy's service host ([`svc-host`](https://github.com/chriopter/Oy/tree/main/svc-host)) claims before it answers. See [yo-services](https://github.com/YoAgain/yo-services#how-services-run-on-the-mesh) and [OyIP §4.5](https://github.com/chriopter/Oy/blob/main/protocol/SPEC.md#45-services).

```text
Yo        phone ◄─encrypted─► hub ◄─► oy service-host ◄─► script
Bridge    IFTTT ──► api.justyo.app/ifttt/… ──► any node's Oy ──► oy service-host ──► script
```

</details>

<details>
<summary><b>Server</b></summary>

<a id="routes"></a>
The server is [Oy](https://github.com/chriopter/Oy), a Signal-protocol server that runs as a mesh of nodes near the users (Falkenstein, Tokyo, Chicago) on [Murmur](https://github.com/chriopter/murmur), behind Cloudflare; it cannot read Yos.
Its hub, mesh, admin page and deploy tool live there.

- Routes, auth and limits: [OyIP §4](https://github.com/chriopter/Oy/blob/main/protocol/SPEC.md#4-net).
- Yo is one app on it, set apart by configuration only: [yo.oy-app.toml](yo.oy-app.toml).

</details>

<details>
<summary><b>Development</b></summary>

<!-- loc -->
![Lines of code: per day, by part and by app](dev/loc-chart.png)
<!-- /loc -->

The drop on day 23: the server and the protocol left for [Oy](https://github.com/chriopter/Oy); from there the line counts what is still in Yo. Redraw: `python3 -I dev/loc-chart.py`

#### Layout

```text
core/, core/{ui,bindings}           the Rust core: Yo over Oy, YoIP spec (SPEC.md)
core/tests, core/tests/fuzz         tests and fuzz targets
apps/ios/, apps/android/, apps/cli/                the apps (cli: `yo`)
dev/                                scripts
```

Protocol, client core and server come from [Oy](https://github.com/chriopter/Oy) by tag. To work on both, check Oy out beside this repository:
`dev/oy-local.sh on` (`OY_DIR` for another place), `off` before committing.

#### Release

| | Commit / PR | Release candidate (`v1.1.0-RC1`) | Stable (`v1.1.0`) |
|---|---|---|---|
| Rust tests, lint, fuzz | ✓ (fuzz: main and nightly) | ✓ | ✓ |
| Android, Watch, CLI builds | ✓ (each when its files change) | Android, CLI (Watch: –) | Android, CLI (Watch: –) |
| iPhone | – | TestFlight: internal + Public beta | the newest RC's build to App Review, released when approved |
| Android (Play) | – | internal testing only | production only |
| Android (APK) | – | APKs on the GitHub release | APKs on the GitHub release |
| F-Droid | – | as F-Droid's metadata takes pre-releases | F-Droid builds the tag itself |
| CLI | signed binaries as workflow artifacts (main, 90 days) | binaries on the release | binaries on the release |

A release is `dev/release.sh VERSION notes.md` (or Actions → Release). The CLI ships in the same release as the apps;
there are no CLI-only releases. A service node's
`yo-svc` is a signed build of a main commit: pinned by commit and sha256, checked with
`gh attestation verify yo-linux-x86_64 -R YoAgain/yo`.

#### Benchmark

| | |
|---|---|
| Hub alone | **10,431 Yos/s** · 1 CPU core · p50 2.1 ms · p99 130 ms |
| Yo to Yo | **p50 71 ms** · p90 89 ms · real phone, Wi-Fi, round trip to a bot |
| Yo to Yo, CLI | **p50 64 ms** · p90 75 ms · round trip, CLI to CLI, Germany, through the Cloudflare tunnel |
| After 100 s quiet | **p50 88 ms** · p90 101 ms · same round trip, first Yo after a pause |
| `yo NAME` | **p50 74 ms** to delivery · process ends at 71 ms · **34 ms** with a listener running |
| Send, one client core | **50 Yos/s** · p50 290 ms · p99 708 ms |
| Lost | **0** |

<a id="tests"></a>
#### Tests

- **End-to-end:** every flow, route and restore against a real Oy server.
- **Simulation:** seeded random runs; a failure names its seed.
- **Fuzz:** Yo's content and the receive path never panic (wire formats and routes: in Oy).
- **Chaos:** thousands of accounts through crashes; every message once, in order.
- **Load:** throughput of one hub.

`dev/cargo test --workspace` runs everything.

</details>

<a id="encryption"></a>
## How Yo's encryption works

<details>
<summary>Details</summary>

In full: [OyIP](https://github.com/chriopter/Oy/blob/main/protocol/SPEC.md), the protocol, and [YoIP](core/SPEC.md), what Yo adds.

#### Encryption

- [libsignal: PQXDH with Kyber-1024, Double Ratchet with SPQR](https://github.com/chriopter/Oy/blob/main/protocol/SPEC.md#13-definitions)
- [Sessions: post-quantum, forward secret, self-healing](https://github.com/chriopter/Oy/blob/main/protocol/SPEC.md#31-sessions)
- [Photos and videos: a fresh key each; deleted after viewing](core/SPEC.md#32-messages)
- [One photo picked for several friends: uploaded once, and what the server learns by it](https://github.com/chriopter/Oy/blob/main/protocol/SPEC.md#43-storage)
- [Groups (up to 100, set by the hub): zkgroup hides who is in them; title and members encrypted; sender keys for larger groups](https://github.com/chriopter/Oy/blob/main/protocol/SPEC.md#34-groups)

#### Account

- [A name only: no phone number, no email, no address book](https://github.com/chriopter/Oy/blob/main/protocol/SPEC.md#22-username)
- [One account key, which is also your Signal identity](https://github.com/chriopter/Oy/blob/main/protocol/SPEC.md#21-account-and-devices)
- [Synced by iCloud Keychain / Google Block Store: whoever holds that cloud account can restore it](https://github.com/chriopter/Oy/blob/main/protocol/SPEC.md#51-known-limits)

#### Devices

- [Up to 16, each with its own key, certified by the account key](https://github.com/chriopter/Oy/blob/main/protocol/SPEC.md#31-sessions)
- [Added by scanning a code on a signed-in device and a tap there; no secret shown](https://github.com/chriopter/Oy/blob/main/protocol/SPEC.md#25-linking-a-device)
- [Log in with a hub password per device, only inside OHTTP; without one, signed requests](https://github.com/chriopter/Oy/blob/main/protocol/SPEC.md#26-vault-and-doors)

#### Backup: vault and doors

- [The vault: the account's secrets, sealed; the server can't open it](https://github.com/chriopter/Oy/blob/main/protocol/SPEC.md#26-vault-and-doors)
- [Doors: Recovery Key (64 characters), passkeys, a synced keychain door for each device](core/SPEC.md#26-vault-and-doors)
- [Post-quantum: ML-KEM-1024 per door and device, an ML-DSA-87 identity](https://github.com/chriopter/Oy/blob/main/protocol/SPEC.md#26-vault-and-doors)
- [Coming with Yo 1.1; until then the current backup applies](https://github.com/chriopter/Oy/blob/main/protocol/SPEC.md#26-vault-and-doors)

#### Account Sync

- [Contacts, groups, settings: encrypted on your device, stored on the server](https://github.com/chriopter/Oy/blob/main/protocol/SPEC.md#43-storage)
- [No message history: Yos, photos and videos are not backed up](https://github.com/chriopter/Oy/blob/main/protocol/SPEC.md#24-recovery)

#### Identity & keys

- [Safety numbers by digits or QR code, verified mark, key-change warning](https://github.com/chriopter/Oy/blob/main/protocol/SPEC.md#23-verification)
- [Your Code, the QR code to add you, says which key it means](core/SPEC.md#62-invite-links)
- [A contact's key pinned on first contact](https://github.com/chriopter/Oy/blob/main/protocol/SPEC.md#21-account-and-devices)
- [Key answers authenticated by the pinned OHTTP key](https://github.com/chriopter/Oy/blob/main/protocol/SPEC.md#41-transport)

#### Metadata

- [Sealed sender to contacts: the server doesn't see who sent; requests to strangers are not sealed](https://github.com/chriopter/Oy/blob/main/protocol/SPEC.md#33-contacts)
- [Server sees: inbox, size bucket, time, IP address, lookups](https://github.com/chriopter/Oy/blob/main/protocol/SPEC.md#11-goals)
- [OHTTP with ML-KEM-1024: the proxy in front sees only IP, time, size (older apps also the app version)](https://github.com/chriopter/Oy/blob/main/protocol/SPEC.md#41-transport)
- [Outside OHTTP, a closed list: media by ticket, discovery, the list of services; push via Apple, Google or your UnifiedPush distributor (no content)](https://github.com/chriopter/Oy/blob/main/protocol/SPEC.md#41-transport)
- [Padding: Yos 736 B, 1, 4, 16, 64 KiB; requests from 3 KiB](https://github.com/chriopter/Oy/blob/main/protocol/SPEC.md#41-transport)

#### Server

- [A mesh of nodes; messages follow the reader](https://github.com/chriopter/Oy/blob/main/protocol/SPEC.md#42-accounts)
- [Nodes talk over mutual TLS 1.3, ML-KEM-1024 key exchange only](https://github.com/chriopter/Oy/blob/main/protocol/SPEC.md#41-transport)
- [Yos and media deleted once all devices fetched them, else after 14 days](yo.oy-app.toml)
- [Bots and services decrypt what you send them](core/SPEC.md#35-services)
- [What it keeps: privacy policy](https://justyo.co/p/legal#privacy)

#### On your phone

- [Yo's data on the phone is stored encrypted](https://github.com/chriopter/Oy/blob/main/client/src/statedb/cipher.rs)
- [Its key stays on the phone, guarded by the system's keystore](https://github.com/chriopter/Oy/blob/main/protocol/SPEC.md#12-threat-model)

#### Code

- [Open source: MIT; the apps as built AGPL-3.0 (libsignal, Oy)](#license)
- [Fuzzing, chaos and simulation tests](#tests)
- [Signed commits on main; CLI releases with build attestations](#cli)
- [Report a problem](SECURITY.md)

#### Not there yet

- [Key transparency (until then: compare safety numbers)](https://github.com/chriopter/Oy/blob/main/protocol/SPEC.md#52-planned)
- [Private contact discovery: the server sees who looks up whom](https://github.com/chriopter/Oy/blob/main/protocol/SPEC.md#52-planned)
- [Cover traffic](https://github.com/chriopter/Oy/blob/main/protocol/SPEC.md#52-planned)
- [A separate OHTTP relay: the server sees your IP](https://github.com/chriopter/Oy/blob/main/protocol/SPEC.md#41-transport)
- [TLS pinning, on purpose: the apps pin the OHTTP keys instead](https://github.com/chriopter/Oy/blob/main/protocol/SPEC.md#41-transport)

</details>

## License

Yo's sources are [MIT](LICENSE.md). The apps and the CLI as built include libsignal and Oy's client core
([AGPL-3.0](core/LICENSE-AGPL.md)) and are distributed under AGPL-3.0; in the app under Settings › Licenses.
