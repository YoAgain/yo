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
# Two cores at most (Linux): the threads of part 4 take them from each other.
if command -v taskset >/dev/null; then
  taskset -c 0-1 "$tmp/check"
else
  "$tmp/check"
fi
