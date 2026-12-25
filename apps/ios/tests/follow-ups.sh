#!/usr/bin/env bash
# The time for what the notification service asks after the inbox (FollowUps.swift), on Linux.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cp "$here/FollowUps.swift" "$tmp/main.swift"
swiftc -module-cache-path "$tmp/modules" -swift-version 6 \
  "$here/../YoApp/Sources/YoApp/Shared/FollowUps.swift" "$tmp/main.swift" -o "$tmp/check"
"$tmp/check"
