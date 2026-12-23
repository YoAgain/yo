#!/usr/bin/env bash
# A registration beside a database another key made (Account/StateAside.swift), on Linux without an iOS device: set
# aside whole, and only when it is sure that nothing here opens it.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cp "$here/StateAside.swift" "$tmp/main.swift"
swiftc -module-cache-path "$tmp/modules" -swift-version 6 \
  "$here/../YoApp/Sources/YoApp/Account/StateAside.swift" "$tmp/main.swift" -o "$tmp/check"
"$tmp/check"
