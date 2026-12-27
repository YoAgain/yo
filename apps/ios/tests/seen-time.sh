#!/usr/bin/env bash
# A banner runs out only while Yo is on the screen (SeenTime.swift), on Linux or a Mac.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cp "$here/SeenTime.swift" "$tmp/SeenTimeTest.swift"
swiftc -module-cache-path "$tmp/modules" -swift-version 6 -parse-as-library \
  "$here/../YoApp/Sources/YoApp/Shared/SeenTime.swift" "$tmp/SeenTimeTest.swift" -o "$tmp/check"
"$tmp/check"
