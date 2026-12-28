#!/usr/bin/env bash
# What Devices says of a removal that did not happen (`RemovedDevices.words`), in every language of Settings, on Linux
# without a device or the Rust FFI: a device not in the vault yet says what to do, any other failure why it failed.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
app="$here/../YoApp"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
{
  echo "enum RemovedDevices {"
  sed -n '/^  private static func words(/,/^  }$/p' "$app/Sources/YoApp/Account/RemovedDevices.swift" | sed 's/^  private /  /'
  echo "}"
} > "$tmp/Words.swift"
cp "$here/RemovalWords.swift" "$tmp/main.swift"
swiftc -module-cache-path "$tmp/modules" -swift-version 6 "$tmp/Words.swift" "$tmp/main.swift" -o "$tmp/check"
"$tmp/check" "$app"/Resources/Settings/*.strings
