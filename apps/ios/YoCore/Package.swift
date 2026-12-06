// swift-tools-version: 6.2
// YoCore: the Rust core (core/bindings) and its UniFFI Swift bindings as one dynamic library,
// embedded once in YoApp.app/Frameworks and loaded by the app and its extensions (YoShare, YoNotify, YoControls).
// ../dev/core.sh builds build/core (ignored); run it before the first build and after a change in core/ or in Oy's
// crates (Cargo.toml) (dev/push.sh does).
import PackageDescription

let package = Package(
  name: "YoCore",
  platforms: [.iOS(.v26)],
  products: [
    // Dynamic: SwiftPM links libYoCore.dylib once (holding YoCore's Swift and libyo.a); xtool puts it in Frameworks/
    // and omarchy-apple-dev's asc.py wraps it as YoCore.framework for TestFlight and the App Store.
    .library(name: "YoCore", type: .dynamic, targets: ["YoCore"]),
  ],
  targets: [
    // The one binary target yoFFI holds the C modules of both UniFFI namespaces (yoFFI, oyFFI); their Swift files
    // are one module, YoCore. The core keeps the state shared with the extensions in SQLite: the system's
    // (libsqlite3 of the SDK).
    // Extension-safe, as Xcode's APPLICATION_EXTENSION_API_ONLY: Swift refuses APIs unavailable to app extensions, and
    // the linker marks the library safe for them (MH_APP_EXTENSION_SAFE) and warns on a dependency that is not.
    .target(
      name: "YoCore", dependencies: ["yoFFI"], path: "build/core/swift",
      swiftSettings: [.unsafeFlags(["-application-extension"])],
      linkerSettings: [.linkedLibrary("sqlite3"), .unsafeFlags(["-Xlinker", "-application_extension"])]),
    .binaryTarget(name: "yoFFI", path: "build/core/yoFFI.xcframework"),
  ],
  swiftLanguageModes: [.v6]
)
