#!/usr/bin/env bash
# The recovery key kept twice (a second tap queued behind the first) on Linux: the real steps of Account.swift, from
# `backupTurn` to `saveBackup`, in a store without the app, its passkeys or the core. Also with the client gone for a
# moment, the hub's answer lost, another key there, and at the next start.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
account="$here/../YoApp/Sources/YoApp/Account/Account.swift"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
steps=$(awk '/\/\/\/ Serialises backup changes/ { on = 1 } /\/\/\/ Through the client the change began with/ { on = 0 } on' "$account" \
  | sed 's/private func/func/')
for name in backupTurn retryingBusy keepWords saveBackup rescueWords openClient; do
  grep -q "func $name" <<< "$steps" || { echo "Account.swift: $name not found between the marks"; exit 1; }
done
{ sed '/^\/\/ STEPS$/,$d' "$here/KeepWords.swift"; echo "$steps"; sed '1,/^\/\/ STEPS$/d' "$here/KeepWords.swift"; } > "$tmp/main.swift"
swiftc -module-cache-path "$tmp/modules" -swift-version 6 "$tmp/main.swift" "$here/../YoApp/Sources/YoApp/Account/RecoveryRules.swift" -o "$tmp/check"
"$tmp/check"
