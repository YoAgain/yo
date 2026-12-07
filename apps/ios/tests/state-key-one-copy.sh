#!/usr/bin/env bash
# The one-time step to one State Key copy (Migrations/StateKeyOneCopy.swift) on Linux, without an iOS device: the
# update from 1.0.3's keychain layout, killed between any two keychain calls.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cp "$here/StateKeyOneCopy.swift" "$tmp/main.swift"
swiftc -module-cache-path "$tmp/modules" -swift-version 6 \
  "$here/../YoApp/Sources/YoApp/Migrations/StateKeyOneCopy.swift" "$tmp/main.swift" -o "$tmp/check"
"$tmp/check"
