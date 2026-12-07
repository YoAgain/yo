<p align="center">
  <img src="dev/readme-banner.png" alt="Yo. It's that simple." width="200">
</p>

<p align="center">The 2014 one-tap app is back.<br>
Tap a name to send an encrypted Yo, photo or video.</p>

<p align="center"><a href="https://justyo.co">Web</a> · <a href="https://apps.apple.com/app/id6834493649">App Store</a> · <a href="https://testflight.apple.com/join/V3wa1DeX">TestFlight</a> · <a href="https://play.google.com/apps/testing/app.justyo.android">Play Store</a></p>

## Under the hood

Every Yo is end-to-end encrypted with the Signal protocol, and all apps share one [Rust core](core).<br>
They talk to [Oy](https://github.com/chriopter/Oy), a Signal server that runs as a mesh near the users; bots live in [yo-services](https://github.com/YoAgain/yo-services) ([spec](core/SPEC.md)).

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

<a id="android"></a>
#### Android

- Kotlin, Jetpack Compose; flavors `play` (FCM, Google backup) and `floss` (F-Droid, GitHub APK), tagged in `Yo-App` as `+play`, `+fdroid` or `+github`.
- `apps/android/dev/bootstrap.sh`, then `./gradlew assemblePlayDebug`.

<a id="cli"></a>
#### CLI

- `yo`: a Yo account on the command line. Text on a terminal, JSON when piped or with `--json`; bots use `yo listen`.
- `yo signup NAME` (a bot unless `--human`), `yo lina` sends a Yo, `yo tui` (or bare `yo`) opens the friend list as
  Yo bars. `yo help` lists the rest.
- **Install:** download `yo-linux-x86_64`, `yo-linux-aarch64` (static) or `yo-macos-arm64` from the
  [latest release](https://github.com/YoAgain/yo/releases/latest), check (`shasum -a 256 -c yo-linux-x86_64.sha256`,
  `gh attestation verify yo-linux-x86_64 -R YoAgain/yo`, offline `--bundle yo.sigstore.json`), then `chmod +x` and move
  it into a directory in `PATH` as `yo`.
- **From source:** `cargo build --release -p yo-cli` (needs `protoc`).

</details>

<details>
<summary><b>YoIP Protocol</b></summary>

<a id="encryption"></a>
#### Encryption

```text
Phone A ──Yo──► Hub ──push──► Phone B
Signal          sealed        fetches and
protocol        envelope      decrypts
```

- libsignal: PQXDH, Double Ratchet, sealed sender.
- Groups up to 20 with zkgroup; photos and videos view-once.
- Sign-up with a name only.

#### Keys

- **Account key:** the identity; iCloud Keychain or Google Block Store; restore with passkey or recovery key.
- **Device keys:** local database, sealed by the keystore.
- Code: [Oy](https://github.com/chriopter/Oy) (`protocol/`, `client/`); what a Yo carries: [core/src/content.rs](core/src/content.rs).
- Details: [OyIP §2](https://github.com/chriopter/Oy/blob/main/protocol/SPEC.md#2-identity), [§2.4](https://github.com/chriopter/Oy/blob/main/protocol/SPEC.md#24-recovery), [YoIP](core/SPEC.md), [SECURITY.md](SECURITY.md).

</details>

<details>
<summary><b>Services</b></summary>

<a id="services"></a>

- Bots (PING, YoGPT) and bridges (IFTTT), one folder each in [yo-services](https://github.com/YoAgain/yo-services).
- The [executor](services) runs a service with its own Yo account; the [entrance](services/src/entrance.rs) at `api.justyo.app` handles the catalog, OAuth and bridge requests.
- **Not end-to-end** with the service: it decrypts what you send it.
- **On the mesh**: Oy runs every service on every node, each copy a linked device of its account, all of a node in one sandboxed runner; the node a Yo came in at claims it first, none is answered twice, and what a service remembers (connections, reminders) is the mesh's. `yo listen` gives each Yo its claim id (and, built with `--features oy-inbox`, its inbox id); the [executor](services/src/mesh.rs) claims before it answers. See [yo-services](https://github.com/YoAgain/yo-services#how-services-run-on-the-mesh) and [OyIP §4.5](https://github.com/chriopter/Oy/blob/main/protocol/SPEC.md#45-services).

```text
Yo        phone ◄─encrypted─► hub ◄─► executor ◄─► script
Bridge    IFTTT ──► api.justyo.app/ifttt/… ──► entrance ──► executor ──► script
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
services/                           services (bots)
dev/                                scripts
```

Protocol, client core and server come from [Oy](https://github.com/chriopter/Oy) by tag. To work on both, check Oy out beside this repository:
`dev/oy-local.sh on` (`OY_DIR` for another place), `off` before committing.

#### Release

- `dev/release.sh VERSION notes.md`: signed tag → TestFlight, Play testing, F-Droid, CLI binary.
- Every push: Rust tests, lint, short fuzz run.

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

## License

Yo's sources are [MIT](LICENSE.md). The apps and the CLI as built include libsignal and Oy's client core
([AGPL-3.0](core/LICENSE-AGPL.md)) and are distributed under AGPL-3.0; in the app under Settings › Licenses.
