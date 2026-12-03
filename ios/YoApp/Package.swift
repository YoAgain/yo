// swift-tools-version: 6.2
// YoApp: the iOS app (an xtool project), SwiftUI only, iOS 26, Swift 6.
// Build on Linux with `xtool dev build`; install with `xtool dev run` (USB) or ../dev/push.sh (network).
import PackageDescription
import Foundation

let env = ProcessInfo.processInfo.environment

// App Intents metadata (Metadata.appintents, for Shortcuts, Siri and the Action button): ship.sh makes it from each
// target's .swiftconstvalues, which swift-build (Swift 6.4, Linux) writes by itself. The TestFlight runner's
// SwiftPM (Xcode's Swift) builds natively and writes none, so there (YO_CONST_VALUES=1) swiftc is asked for them,
// at the place ship.sh reads them from, with swift-build's list of protocols.
func constValues(_ target: String) -> [SwiftSetting] {
  guard env["YO_CONST_VALUES"] == "1" else { return [] }
  let objects = "\(Context.packageDirectory)/.build/out/Intermediates.noindex/YoApp.build/Release-iphoneos/\(target)-t.build/Objects-normal/arm64"
  return [.unsafeFlags([
    "-emit-const-values-path", "\(objects)/\(target)-primary.swiftconstvalues",
    // The frontend's flag: Xcode 26's swiftc has no driver flag for the list (-const-gather-protocols-list).
    "-Xfrontend", "-const-gather-protocols-file", "-Xfrontend", "\(Context.packageDirectory)/../dev/const-protocols.json",
  ])]
}

let package = Package(
  name: "YoApp",
  platforms: [.iOS(.v26)],
  products: [
    // An xtool project's first library product is the app.
    .library(name: "YoApp", targets: ["YoApp"]),
    // The extensions (xtool.yml extensions): the share sheet, and the notification service. Both open the app's state
    // with the core (SharedState.swift); the app's files they use (Sources/YoApp/Shared) are linked into Sources/Extensions.
    .library(name: "YoShare", targets: ["YoShare"]),
    .library(name: "YoNotify", targets: ["YoNotify"]),
    // The controls (Control Center, Lock Screen, Action button): Send Yo, Yo Back, Yo Camera, Open Yo.
    .library(name: "YoControls", targets: ["YoControls"]),
  ],
  targets: [
    .target(name: "YoApp", dependencies: ["YoCore"], path: "Sources/YoApp", swiftSettings: (env["YO_DEV_BUILD"] == "1" ? [.define("YO_DEV")] : []) + constValues("YoApp")),
    .target(name: "YoShare", dependencies: ["YoCore"], path: "Sources/Extensions/YoShare", swiftSettings: constValues("YoShare")),
    .target(name: "YoNotify", dependencies: ["YoCore"], path: "Sources/Extensions/YoNotify", swiftSettings: constValues("YoNotify")),
    .target(name: "YoControls", dependencies: ["YoCore"], path: "Sources/Extensions/YoControls", swiftSettings: constValues("YoControls")),
    // The Rust core (core/bindings) through UniFFI: `import YoCore`. ../dev/core.sh makes both into build/core
    // (ignored); run it before the first build and after a change in core/ or in Oy's
    // crates (Cargo.toml) (dev/push.sh does). The one binary target yoFFI holds the C modules of both UniFFI
    // namespaces (yoFFI, oyFFI); their Swift files are one module, YoCore.
    // The core keeps the state shared with the extensions in SQLite: the system's (libsqlite3 of the SDK).
    .target(name: "YoCore", dependencies: ["yoFFI"], path: "build/core/swift", linkerSettings: [.linkedLibrary("sqlite3")]),
    .binaryTarget(name: "yoFFI", path: "build/core/yoFFI.xcframework"),
  ],
  swiftLanguageModes: [.v6]
)
