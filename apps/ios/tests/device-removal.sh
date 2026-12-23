#!/usr/bin/env bash
# Taking a device out in Settings > Devices on Linux, without a device or the Rust FFI: only one that is gone at the hub
# already counts as taken out, every other error stays one.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
app="$here/../YoApp/Sources/YoApp"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cp "$here/DeviceRemovalTest.swift" "$tmp/main.swift"
swiftc -module-cache-path "$tmp/modules" -swift-version 6 "$app/Account/DeviceRemoval.swift" "$tmp/main.swift" \
  -o "$tmp/check"
"$tmp/check"
