#!/usr/bin/env bash
# The waits between tries to open the account's state (OpenRetry.swift), on Linux or a Mac: back in front ends one, also
# when it comes while a try is still under way ("Offline" stood up to 30 s).
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cp "$here/OpenRetry.swift" "$tmp/main.swift"
swiftc -module-cache-path "$tmp/modules" -swift-version 6 \
  "$here/../YoApp/Sources/YoApp/Account/OpenRetry.swift" "$tmp/main.swift" -o "$tmp/check"
"$tmp/check"
