#!/usr/bin/env bash
# When the phone's storage is full (StorageFullGate.swift) on Linux: which failures are that, told once until a write
# goes through again, the room held for the Yos that wait, each Yo counted once, and a folder asked whether it takes more (a filled tmpfs, where a user may mount one).
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cp "$here/StorageFull.swift" "$tmp/main.swift"
sed -n "/^struct CountedYos/,/^}/p" "$here/../YoApp/Sources/YoApp/Settings/Stats.swift" > "$tmp/Counted.swift"
swiftc -module-cache-path "$tmp/modules" -swift-version 6 \
  "$here/../YoApp/Sources/YoApp/Media/StorageFullGate.swift" "$tmp/Counted.swift" "$tmp/main.swift" -o "$tmp/check"
if [ "$(uname)" = Linux ] && unshare -Urm mount -t tmpfs tmpfs /mnt 2>/dev/null; then
  mkdir "$tmp/small"
  SMALL_DISK="$tmp/small" unshare -Urm sh -ec '
    mount -t tmpfs -o size=1m tmpfs "$SMALL_DISK"
    cat /dev/zero > "$SMALL_DISK/fill" 2>/dev/null || true
    exec "$1"' sh "$tmp/check"
else
  "$tmp/check"
fi
