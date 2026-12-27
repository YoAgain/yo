#!/usr/bin/env bash
# A new device in place of another on Linux, without a device or the Rust FFI: nothing goes for a code that is over, and
# never a second one. What a removal itself tells is the core's (core/tests/tests/removals.rs).
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
app="$here/../YoApp/Sources/YoApp"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cp "$here/DeviceRemovalTest.swift" "$tmp/main.swift"
sed "s/^import YoCore$//" "$app/Account/DeviceRemoval.swift" > "$tmp/DeviceRemoval.swift"
swiftc -module-cache-path "$tmp/modules" -swift-version 6 "$tmp/DeviceRemoval.swift" "$tmp/main.swift" \
  -o "$tmp/check"
"$tmp/check"
