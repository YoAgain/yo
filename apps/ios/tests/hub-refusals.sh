#!/usr/bin/env bash
# When the hub no longer takes this device (Account/HubRefusals.swift), on Linux: never after a few 401s or a short time.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cp "$here/HubRefusals.swift" "$tmp/main.swift"
swiftc -module-cache-path "$tmp/modules" -swift-version 6 \
  "$here/../YoApp/Sources/YoApp/Account/HubRefusals.swift" "$tmp/main.swift" -o "$tmp/check"
"$tmp/check"
