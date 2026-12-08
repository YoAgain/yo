#!/usr/bin/env bash
# `Yo-App` only inside OHTTP (Shared/OuterApp.swift) on Linux or a Mac: the URLRequest of a wrapped request and of a
# ticket transfer names no app outside; Hub.swift's transport names it by OuterApp alone.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cp "$here/OuterApp.swift" "$tmp/main.swift"
swiftc -module-cache-path "$tmp/modules" -swift-version 6 \
  "$here/../YoApp/Sources/YoApp/Shared/OuterApp.swift" "$tmp/main.swift" -o "$tmp/check"
"$tmp/check"
# The transport sets the header in one place, by OuterApp, after the request's own headers.
hub="$here/../YoApp/Sources/YoApp/Shared/Hub.swift"
! grep -q 'forHTTPHeaderField: "Yo-App"' "$hub" || { echo "Hub.swift: Yo-App set besides OuterApp"; exit 1; }
[ "$(grep -c 'OuterApp.name(&request, path: outerPath, wire: AppUpdate.wire)' "$hub")" = 1 ] \
  || { echo "Hub.swift: Yo-App not named by OuterApp once"; exit 1; }
awk '/for header in headers \{ request.setValue/ { h = NR } /OuterApp.name\(&request/ { o = NR } END { exit !(h && o > h) }' "$hub" \
  || { echo "Hub.swift: OuterApp must come after the request's headers"; exit 1; }
