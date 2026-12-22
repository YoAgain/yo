#!/usr/bin/env bash
# What arrives changes the list here, never who is a friend on the account's other devices: the real list (Friends.swift)
# without the app, SwiftUI or the core, on Linux or a Mac.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
sed '/^import SwiftUI$/d; /^import YoCore$/d' "$here/../YoApp/Sources/YoApp/List/Friends.swift" > "$tmp/Friends.swift"
swiftc -module-cache-path "$tmp/modules" -swift-version 6 -parse-as-library \
  "$tmp/Friends.swift" "$here/ArrivedFriends.swift" -o "$tmp/check"
"$tmp/check"
