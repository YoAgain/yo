#!/usr/bin/env bash
# The hub's probe and the change to new sessions it may bring (HubSessions.swift) without an iOS device, on Linux or a
# Mac, against a hub whose dead connections never say so: "Offline" goes with a fresh connection's answer, new sessions
# come only once the old line proved silent, and what is on its way goes to its end or again, never twice.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cp "$here/HubProbe.swift" "$tmp/main.swift"
swiftc -module-cache-path "$tmp/modules" -swift-version 6 \
  "$here/../YoApp/Sources/YoApp/Shared/HubSessions.swift" "$tmp/main.swift" -o "$tmp/check"
run=("$tmp/check")
if command -v timeout > /dev/null; then run=(timeout 120 "${run[@]}"); fi
"${run[@]}"
