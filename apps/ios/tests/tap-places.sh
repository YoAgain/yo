#!/usr/bin/env bash
# Which taps go nowhere after the bars changed place (TapPlaces.swift), on Linux: only those on another person than stood there.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cp "$here/TapPlaces.swift" "$tmp/main.swift"
swiftc -module-cache-path "$tmp/modules" -swift-version 6 \
  "$here/../YoApp/Sources/YoApp/List/TapPlaces.swift" "$tmp/main.swift" -o "$tmp/check"
"$tmp/check"
