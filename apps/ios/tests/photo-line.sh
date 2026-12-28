#!/usr/bin/env bash
# The camera's photos, one at a time (PhotoLine.swift) on Linux: one the camera fails is taken again once.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cp "$here/PhotoLine.swift" "$tmp/main.swift"
swiftc -module-cache-path "$tmp/modules" -swift-version 6 \
  "$here/../YoApp/Sources/YoApp/Media/PhotoLine.swift" "$tmp/main.swift" -o "$tmp/check"
"$tmp/check"
