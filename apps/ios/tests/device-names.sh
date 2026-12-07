#!/usr/bin/env bash
# The device list's names and symbols on Linux, without a device or the Rust FFI: what each Yo-App platform is called
# (DevicePlatform), watches included.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
app="$here/../YoApp/Sources/YoApp"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cp "$here/DeviceNames.swift" "$tmp/main.swift"
swiftc -module-cache-path "$tmp/modules" -swift-version 6 "$app/Account/DevicePlatform.swift" "$tmp/main.swift" \
  -o "$tmp/check"
"$tmp/check"
