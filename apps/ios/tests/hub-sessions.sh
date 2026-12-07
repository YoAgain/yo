#!/usr/bin/env bash
# The hub's sessions (HubSessions.swift) without an iOS device or the Rust FFI, on Linux or a Mac: a request on a
# connection that never answers ends when `reconnect` replaces the sessions or its caller is cancelled, and no task is
# ever made on an invalidated session while they are replaced (the way back to the front ended the app, RC6).
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cp "$here/HubSessions.swift" "$tmp/main.swift"
swiftc -module-cache-path "$tmp/modules" -swift-version 6 \
  "$here/../YoApp/Sources/YoApp/Shared/HubSessions.swift" "$tmp/main.swift" -o "$tmp/check"
# A deadlock on the sessions' lock would block for good: ended from outside where `timeout` is there (Linux).
if command -v timeout > /dev/null; then timeout 300 "$tmp/check"; else "$tmp/check"; fi
