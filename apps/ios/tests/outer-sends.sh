#!/usr/bin/env bash
# What a report of a 400 inside a wrapped answer says of its sends (Shared/OuterSends.swift), on Linux or a Mac.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cp "$here/OuterSends.swift" "$tmp/main.swift"
swiftc -module-cache-path "$tmp/modules" -swift-version 6 \
  "$here/../YoApp/Sources/YoApp/Shared/OuterSends.swift" "$tmp/main.swift" -o "$tmp/check"
"$tmp/check"
