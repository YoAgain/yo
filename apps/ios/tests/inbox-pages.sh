#!/usr/bin/env bash
# The notification service's inbox page after page (InboxPages.swift) without an iOS device, on Linux or a Mac.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cp "$here/InboxPages.swift" "$tmp/main.swift"
swiftc -module-cache-path "$tmp/modules" -swift-version 6 \
  "$here/../YoApp/Sources/YoApp/Shared/InboxPages.swift" "$tmp/main.swift" -o "$tmp/check"
"$tmp/check"