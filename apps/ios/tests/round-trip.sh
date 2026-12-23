#!/usr/bin/env bash
# The round trip behind the titles and Status (RoundTripProbe.swift), without an iOS device: every tap shows and ends in
# an answer, one measurement at a time, a pause between two, no result of another account.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cp "$here/RoundTrip.swift" "$tmp/main.swift"
swiftc -module-cache-path "$tmp/modules" -swift-version 6 \
  "$here/../YoApp/Sources/YoApp/Settings/RoundTripProbe.swift" "$tmp/main.swift" -o "$tmp/check"
"$tmp/check"
