#!/usr/bin/env bash
# The backup written again under the key kept here (a passkey added or removed, the start) once another device has put
# its own key there, on Linux: the real steps of Account.swift, from `put` to `removePasskey`, against a hub of one record.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
account="$here/../YoApp/Sources/YoApp/Account/Account.swift"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
steps=$(awk '/\/\/\/ Through the client the change began with/ { on = 1 } /  func newRecoveryKey/ { on = 0 } on' "$account" \
  | sed 's/private func/func/; s/private enum/enum/')
for name in put place rewrap ownBackup addAuthKeys makeAnew removePasskey; do
  grep -q "func $name" <<< "$steps" || { echo "Account.swift: $name not found between the marks"; exit 1; }
done
{ sed '/^\/\/ STEPS$/,$d' "$here/RewrapKey.swift"; echo "$steps"; sed '1,/^\/\/ STEPS$/d' "$here/RewrapKey.swift"; } > "$tmp/main.swift"
swiftc -module-cache-path "$tmp/modules" -swift-version 6 "$tmp/main.swift" "$here/../YoApp/Sources/YoApp/Account/RecoveryRules.swift" -o "$tmp/check"
"$tmp/check"
