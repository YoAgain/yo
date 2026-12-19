#!/usr/bin/env bash
# Why TLS refused the hub's certificate (TLSRefusal.swift) on Linux, without Security: the reason, what is expected,
# one counted code for every route.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cp "$here/TLSRefusal.swift" "$tmp/main.swift"
swiftc -module-cache-path "$tmp/modules" -swift-version 6 \
  "$here/../YoApp/Sources/YoApp/Shared/TLSRefusal.swift" "$tmp/main.swift" -o "$tmp/check"
"$tmp/check"
