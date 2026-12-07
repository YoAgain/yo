#!/usr/bin/env bash
# The watch's send through the iPhone (YoWatch's WatchDelivery.swift) without a watch, on Linux or a Mac: "Sent Yo!"
# only when the iPhone answered ok; unreachable, an error or no reply in time is "Couldn't Yo", and nothing is queued
# to go later (#31).
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cp "$here/WatchSend.swift" "$tmp/main.swift"
swiftc -module-cache-path "$tmp/modules" -swift-version 6 \
  "$here/../YoWatch/Sources/App/WatchDelivery.swift" "$tmp/main.swift" -o "$tmp/check"
"$tmp/check"
