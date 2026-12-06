#!/usr/bin/env bash
# Builds the Rust core (core/bindings) and its Swift bindings, into YoCore/build/core (iOS) or YoWatch/build/core
# (watchOS), both ignored:
#   yoFFI.xcframework   libyo.a for arm64 with the C headers and one module map (binary target yoFFI)
#   swift/*.swift       UniFFI's Swift side (target YoCore; on iOS YoCore/Package.swift's one shared framework)
# libyo exports one UniFFI namespace per crate with an interface (yo: yo-bindings; oy: oy-client). Each gets its
# <name>.swift, <name>FFI.h and Clang module <name>FFI; whatever bindgen writes is packaged.
# Runs with the host's rustup (the toolchain of rust-toolchain.toml, plus the target via `rustup target add`):
# on Linux against the darwin Swift SDK of omarchy-apple-dev (iOS only), on macOS against Xcode's SDK. No C
# compiler is needed: the core has no C dependencies (its SQLite is the SDK's libsqlite3).
# dev/push.sh calls it before the iOS app's build.
# YO_CORE_TARGET selects the target (default: aarch64-apple-ios):
#   aarch64-apple-ios          iPhone (YoCore/build/core)
#   aarch64-apple-ios-sim      iPhone Simulator, macOS (YoCore/build/core; dev/sim.sh build)
#   aarch64-apple-watchos      Apple Watch, macOS (YoWatch/build/core)
#   aarch64-apple-watchos-sim  Apple Watch Simulator, macOS (YoWatch/build/core; dev/sim.sh watch-test)
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
[ -f "$here/local.env" ] && . "$here/local.env"
root=$(cd "$here/../../.." && pwd)
target=${YO_CORE_TARGET:-aarch64-apple-ios}
PATH="$HOME/.cargo/bin:$PATH"

case "$target" in
  aarch64-apple-ios)
    out="$root/apps/ios/YoCore/build/core"
    sdk_name=iphoneos
    platform=ios
    slice=ios-arm64
    variant=
    deploy_var=IPHONEOS_DEPLOYMENT_TARGET
    ;;
  aarch64-apple-ios-sim)
    out="$root/apps/ios/YoCore/build/core"
    sdk_name=iphonesimulator
    platform=ios
    slice=ios-arm64-simulator
    variant='<key>SupportedPlatformVariant</key><string>simulator</string>'
    deploy_var=IPHONEOS_DEPLOYMENT_TARGET
    ;;
  aarch64-apple-watchos)
    out="$root/apps/ios/YoWatch/build/core"
    sdk_name=watchos
    platform=watchos
    slice=watchos-arm64
    variant=
    deploy_var=WATCHOS_DEPLOYMENT_TARGET
    ;;
  aarch64-apple-watchos-sim)
    out="$root/apps/ios/YoWatch/build/core"
    sdk_name=watchsimulator
    platform=watchos
    slice=watchos-arm64-simulator
    variant='<key>SupportedPlatformVariant</key><string>simulator</string>'
    deploy_var=WATCHOS_DEPLOYMENT_TARGET
    ;;
  *)
    echo "unsupported YO_CORE_TARGET: $target" >&2
    exit 2
    ;;
esac

if [ "$(uname)" = Darwin ]; then
  sdk=$(xcrun --sdk "$sdk_name" --show-sdk-path)
else
  if [ "$platform" = watchos ]; then
    echo "watchOS targets require macOS with Xcode's watchOS SDK ($target)" >&2
    exit 2
  fi
  sdk=$(swift sdk configure --show-configuration darwin arm64-apple-ios | sed -n 's/^sdkRootPath: //p')
fi
[ -d "$sdk" ] || { echo "no $sdk_name SDK (xcrun or swift sdk configure)" >&2; exit 2; }

# A target directory of its own: dev/cargo's container builds in ./target under another path, so sharing it would
# rebuild everything each time one of them runs.
export CARGO_TARGET_DIR="$root/target/ios"
cd "$root"

# Only the staticlib: the cdylib in Cargo.toml would need Apple's ld64. Small rather than fast: the core is
# mostly waiting for the network.
env SDKROOT="$sdk" "${deploy_var}=26.0" \
  CARGO_PROFILE_RELEASE_OPT_LEVEL=s CARGO_PROFILE_RELEASE_LTO=fat CARGO_PROFILE_RELEASE_CODEGEN_UNITS=1 \
  CARGO_PROFILE_RELEASE_DEBUG=false \
  cargo rustc --locked -j 4 -q -p yo-bindings --lib --release --target "$target" --crate-type staticlib
lib="$CARGO_TARGET_DIR/$target/release/libyo.a"

# UniFFI reads the interface from the library itself (library mode).
rm -rf "$out"
mkdir -p "$out/swift" "$out/gen"
cargo run --locked -j 4 -q -p yo-bindings --bin uniffi-bindgen -- \
  generate --library "$lib" --language swift --out-dir "$out/gen" >/dev/null
mv "$out/gen/"*.swift "$out/swift/"

# The xcframework by hand (no xcodebuild here): one static library for arm64, its headers and module map.
fw="$out/yoFFI.xcframework"
lib_dir="$fw/$slice"
mkdir -p "$lib_dir/Headers"
cp "$lib" "$lib_dir/libyo.a"
# Rust's compiler_builtins brings compiler-rt's C members (atomics, __muldc3 ...), which the app's link also takes
# from libclang_rt.ios.a; Apple's ld64 lets that pass, ld64.lld calls them duplicates. Drop each member whose
# global symbols are all in libclang_rt.ios.a (omarchy-apple-dev FINDINGS.md, item 69). Not on macOS.
dropped=0
if [ "$(uname)" != Darwin ]; then
  rt="$(swift sdk configure --show-configuration darwin arm64-apple-ios | sed -n 's/^swiftResourcesPath: //p')/clang/lib/darwin/libclang_rt.ios.a"
  [ -f "$rt" ] || { echo "no libclang_rt.ios.a at $rt" >&2; exit 2; }
  tmp=$(mktemp -d)
  trap 'rm -rf "$tmp"' EXIT
  symbols() { llvm-nm --defined-only --extern-only "$1" 2>/dev/null | awk 'NF>=3 {print $NF}' | sort -u; }
  symbols "$rt" > "$tmp/rt"
  (cd "$tmp" && llvm-ar x "$lib_dir/libyo.a")
  while read -r member; do
    symbols "$tmp/$member" > "$tmp/symbols"
    if [ -s "$tmp/symbols" ] && ! comm -23 "$tmp/symbols" "$tmp/rt" | grep -q .; then
      llvm-ar d "$lib_dir/libyo.a" "$member"
      dropped=$((dropped + 1))
    fi
  done < <(llvm-ar t "$lib_dir/libyo.a" | grep -v '\.rcgu\.o$')   # Rust's own members are never C
  llvm-ranlib "$lib_dir/libyo.a"
fi
cp "$out/gen/"*FFI.h "$lib_dir/Headers/"
# SwiftPM looks for one module.modulemap; UniFFI writes one per namespace, so they are joined (awk ends each file's
# last line, which UniFFI leaves open).
awk 1 "$out/gen/"*FFI.modulemap > "$lib_dir/Headers/module.modulemap"
rm -r "$out/gen"
cat > "$fw/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>AvailableLibraries</key>
	<array>
		<dict>
			<key>BinaryPath</key>
			<string>libyo.a</string>
			<key>HeadersPath</key>
			<string>Headers</string>
			<key>LibraryIdentifier</key>
			<string>$slice</string>
			<key>LibraryPath</key>
			<string>libyo.a</string>
			<key>SupportedArchitectures</key>
			<array>
				<string>arm64</string>
			</array>
			<key>SupportedPlatform</key>
			<string>$platform</string>
			$variant
		</dict>
	</array>
	<key>CFBundlePackageType</key>
	<string>XFWK</string>
	<key>XCFrameworkFormatVersion</key>
	<string>1.0</string>
</dict>
</plist>
EOF
echo "core: $(du -h "$lib_dir/libyo.a" | cut -f1) $lib_dir/libyo.a ($dropped compiler-rt members dropped)"
