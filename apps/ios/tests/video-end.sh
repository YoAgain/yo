#!/usr/bin/env bash
# How a video recording ended (Recorded.swift) on Linux, without AVFoundation: a video with no data is no failure.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cp "$here/VideoEnd.swift" "$tmp/main.swift"
swiftc -module-cache-path "$tmp/modules" -swift-version 6 \
  "$here/../YoApp/Sources/YoApp/Media/Recorded.swift" "$tmp/main.swift" -o "$tmp/check"
"$tmp/check"
