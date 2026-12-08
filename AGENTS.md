# Agents

- Layout: `core/` (Rust core, YoIP; tests in `core/tests/`), `apps/ios/`, `apps/android/`, `apps/cli/`, `services/`, `dev/`. The server
  is Oy (github.com/chriopter/Oy), as are the protocol (OyIP) and the client core: change them there. For work across
  both, `dev/oy-local.sh on`; never commit a `[patch]`.
- Wire strings (headers `yo-*`, well-known paths, HKDF labels, type numbers) never change.
- A new network path outside OHTTP (app, hub or service) goes into OyIP §4.1 "Outside OHTTP" or YoIP §4.1 in the
  same change, and into SECURITY.md's list.
- The repository is public: never commit secrets, keys, device ids, addresses or personal names. Machine settings go
  in ignored files (`apps/ios/dev/local.env`). One exception: the app's credit line names Yo's owner and
  operator as justyo.co's imprint does ("Yo by Or Arbel, operated by Christopher Eller").
- No AI attribution in commits.

## Dependencies

Every pin has a watcher. [Dependabot](.github/dependabot.yml) opens weekly PRs (one per ecosystem for minor and
patch releases, one per major). [watch-pins.yml](.github/workflows/watch-pins.yml) runs
[dev/watch-pins.py](dev/watch-pins.py) every Monday (and by hand): what is behind goes into one PR "Pins behind
upstream" (branch `deps/pins`, rewritten each run, closed when nothing is; Test, Android, CLI and Fuzz started on it),
the report as its body. Merge PRs with **Squash and
merge**: main takes signed commits and a linear history only, and GitHub signs the squash. `dev/update-deps.sh` still
bumps every crate at once by hand.

| Pin | Where | Watched by |
|---|---|---|
| crates.io crates (exact `=x.y.z`) | every `Cargo.toml`, `Cargo.lock` | Dependabot `cargo` |
| fuzz crates | `core/tests/fuzz/Cargo.toml`, its `Cargo.lock` | Dependabot `cargo` |
| Oy (git tag: `oyip`, `oy-client`, `oy-hub`) | `Cargo.toml` | watch-pins PR: Oy's newest `vX.Y.Z` (CI takes tagged Oy commits only) |
| libsignal (git tag: `libsignal-protocol`, `zkgroup`) | `Cargo.toml` | watch-pins PR: the tag Oy's newest release builds with |
| Rust | `rust-toolchain.toml` (CI reads it), `dev/Dockerfile`, `dev/Dockerfile.fuzz`, `dev/cargo` | watch-pins PR; F-Droid's recipe follows by hand |
| AGP, Kotlin, AndroidX and the other Android libraries, Gradle wrapper | `apps/android/build.gradle.kts`, `app/build.gradle.kts`, `gradle/wrapper/gradle-wrapper.properties` | Dependabot `gradle` |
| GitHub Actions (major tags) | `.github/workflows/*.yml` | Dependabot `github-actions` |
| Android NDK, build-tools, platform, command-line tools, JDK (Temurin 25 LTS), cargo-ndk | `apps/android/dev/bootstrap.sh` (build-tools also `android.yml`) | watch-pins PR (command-line tools, JDK: named only, their sha256 by hand; build-tools: named only, also `android.yml`); NDK and cargo-ndk also in F-Droid's recipe |
| Rust nightly, cargo-fuzz | `.github/pins.env` (`fuzz.yml`), `dev/fuzz`, `dev/Dockerfile.fuzz` | watch-pins PR |
| Xcode, xtool, apple-codesign, omarchy-apple-dev | `.github/pins.env` (`testflight.yml`, `store-report.yml`) | watch-pins PR (Xcode: the newest on the xcode-27 image); tested only by a release run |
| zig, cargo-zigbuild (the static Linux CLI) | `.github/pins.env` (`cli.yml`) | watch-pins PR |

The workflows' tool pins are in `.github/pins.env`, not in the workflow files: a workflow's token may not change
workflow files. Held on purpose: `rand` stays 0.9 while libsignal takes rand 0.9 RNGs (Dependabot skips 0.10 and
later). testflight.yml patches omarchy-apple-dev's checkout and fails if a patched tool changed.
No Swift packages (the iOS app links only the core's xcframework, built from this repo) and no npm. Not pinned:
protoc and the runners' images.

## iOS (`ios`)

- SwiftUI only, iOS 26, Swift 6. Use the system's own parts wherever iOS has one (NavigationStack, toolbar, its
  Liquid Glass buttons, sheets, search, menus) and keep the Yo look (Flat UI rows, Montserrat Bold, Amethyst) to
  the content. Build your own control only where iOS has none.
- Build on Linux with xtool, install with `apps/ios/dev/push.sh` over Wi-Fi; see README.md, iOS.
- A crash's frames (`YoApp +0x3511f8`, its build in the report's `app`, `ios/<build>`) are symbolicated with that
  build's dSYMs: `yo-ios-dsym-<build>.zip` on its release (`gh release download v… -p 'yo-ios-dsym-*'`), else the
  TestFlight run's artifact `yo-ios-dsym-<build>` (90 days). The offset is from the binary's `__TEXT` at 0x100000000;
  an extension's frames take its own dSYM (YoNotify, YoShare, …). The core (Rust and its UniFFI Swift) is one shared
  framework, `YoCore +0x…` in the app's and every extension's frames: YoCore.dSYM, its `__TEXT` at 0 (the offset is
  the address; Rust frames give the function, no file and line). The shipped binaries are stripped (dev/strip.sh):
  without the dSYMs a frame is an offset only, but for YoCore's exported functions, which keep their names. On Linux:
  `printf '0x%x\n' $((0x100000000 + 0x3511f8)) | llvm-symbolizer --obj=dsym/YoApp.dSYM/Contents/Resources/DWARF/YoApp | swift demangle --simplified`;
  on a Mac: `atos -arch arm64 -o dsym/YoApp.dSYM/Contents/Resources/DWARF/YoApp -l 0x100000000 0x1003511f8`
  (YoCore: `-o dsym/YoCore.dSYM/Contents/Resources/DWARF/YoCore -l 0 0x2c0e28`).
