#!/usr/bin/env bash
# A full account on Linux, without a device or the Rust FFI: what a new device is told (DeviceLimit), and how long the
# old one asks whether an approved device joined.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
app="$here/../YoApp/Sources/YoApp"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cp "$here/DeviceLimit.swift" "$tmp/main.swift"
swiftc -module-cache-path "$tmp/modules" -swift-version 6 "$app/Account/DeviceLimit.swift" "$tmp/main.swift" \
  -o "$tmp/check"
"$tmp/check"
