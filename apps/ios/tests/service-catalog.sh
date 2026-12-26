#!/usr/bin/env bash
# The services' catalog as the app reads it (Account/ServiceCatalog.swift) on Linux or a Mac: broken, empty, large and
# later answers, odd names and texts, and every connection shown whatever the catalog says.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cp "$here/ServiceCatalog.swift" "$tmp/main.swift"
swiftc -module-cache-path "$tmp/modules" -swift-version 6 \
  "$here/../YoApp/Sources/YoApp/Account/ServiceCatalog.swift" "$tmp/main.swift" -o "$tmp/check"
"$tmp/check"
