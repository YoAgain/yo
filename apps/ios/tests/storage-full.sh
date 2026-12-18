#!/usr/bin/env bash
# When the phone's storage is full (StorageFullGate.swift) on Linux: which failures are that, told once until a write
# goes through again.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cp "$here/StorageFull.swift" "$tmp/main.swift"
swiftc -module-cache-path "$tmp/modules" -swift-version 6 \
  "$here/../YoApp/Sources/YoApp/Media/StorageFullGate.swift" "$tmp/main.swift" -o "$tmp/check"
"$tmp/check"
