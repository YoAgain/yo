#!/usr/bin/env bash
# The push token's way to the hub (PushTurn.swift) without an iOS device, on Linux or a Mac: one registration at a
# time, with the token there is then; a renewal is done only if it registered.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cp "$here/PushTurn.swift" "$tmp/Checks.swift"
swiftc -module-cache-path "$tmp/modules" -swift-version 6 -parse-as-library \
  "$here/../YoApp/Sources/YoApp/App/PushTurn.swift" "$tmp/Checks.swift" -o "$tmp/check"
run=("$tmp/check")
if command -v timeout > /dev/null; then run=(timeout 60 "${run[@]}"); fi
"${run[@]}"
