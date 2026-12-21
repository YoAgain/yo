#!/usr/bin/env bash
# When the photo and video viewer takes the audio from other apps (ViewerAudio.swift, #69) on Linux: never for a photo.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cp "$here/ViewerAudio.swift" "$tmp/main.swift"
swiftc -module-cache-path "$tmp/modules" -swift-version 6 \
  "$here/../YoApp/Sources/YoApp/List/ViewerAudio.swift" "$tmp/main.swift" -o "$tmp/check"
"$tmp/check"
