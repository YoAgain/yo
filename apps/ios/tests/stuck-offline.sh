#!/usr/bin/env bash
# The stuck "Offline" report's core (OfflineTrail.swift) without an iOS device, on Linux or a Mac: the trail keeps the
# last events and the requests under way, routes without ids; an episode is saved past 15 s and reported once past
# 30 s; the report's text; at most three reports a day.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cp "$here/StuckOffline.swift" "$tmp/main.swift"
swiftc -module-cache-path "$tmp/modules" -swift-version 6 \
  "$here/../YoApp/Sources/YoApp/App/OfflineTrail.swift" "$tmp/main.swift" -o "$tmp/check"
"$tmp/check"
