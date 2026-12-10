#!/usr/bin/env bash
# Own-device cleanup and inactive-removal copy on Linux, without a device or the Rust FFI.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
app="$here/../YoApp/Sources/YoApp"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cp "$here/OwnDeviceCleanupTest.swift" "$tmp/main.swift"
swiftc -module-cache-path "$tmp/modules" -swift-version 6 "$app/Account/OwnDeviceCleanup.swift" "$tmp/main.swift" \
  -o "$tmp/check"
"$tmp/check"
