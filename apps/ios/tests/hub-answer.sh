#!/usr/bin/env bash
# What a hub's answer says about the app's "Offline" (HubAnswer.swift) without an iOS device, on Linux or a Mac: no
# answer and the hub's 5xx are "Offline", the mesh's "later" is not, a refusal such as 507 is an answer, and the hub's
# probe answered after a 5xx ends it.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cp "$here/HubAnswer.swift" "$tmp/main.swift"
swiftc -module-cache-path "$tmp/modules" -swift-version 6 \
  "${HUB_ANSWER:-$here/../YoApp/Sources/YoApp/Shared/HubAnswer.swift}" "$tmp/main.swift" -o "$tmp/check"
"$tmp/check"
