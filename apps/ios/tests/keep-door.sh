#!/usr/bin/env bash
# The vault's steps and the iCloud Keychain item (Oy spec 2.6) on Linux: the real ones of Account.swift, in a store and
# a keychain without the app or the core. The account key never goes in where the old path is off, a keychain not read
# is not an empty one, and signed in again the item is no signed-out one. An account of before signed in by its key (a
# backup, the item of before, a link of before) has that item until its door is in. A full account asks there too
# which device goes.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
source="$here/../YoApp/Sources/YoApp/Account"
account="$source/Account.swift"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
{
  grep 'private var keepingDoor' "$account"
  awk '/private func saveSynced\(/ { on = 1 } /private struct VaultState/ { on = 0 } on' "$account"
  awk '/\/\/\/ The vault \(Oy spec 2\.6\): the one-time migration/ { on = 1 } /func recover\(\) async/ { on = 0 } on' "$account"
  awk '/\/\/\/ Linked from another device of the account/ { on = 1 } /\/\/\/ Given up: a registration/ { on = 0 } on' "$account"
  awk '/\/\/\/ The hub finds the account by key/ { on = 1 } /\/\/\/ One-time sign-in of an old install/ { on = 0 } on' "$account"
  awk '/@discardableResult/ { on = 0 } /^  func restore\($/ { on = 1 } /MARK: The account.s storage/ { on = 0 } on' "$account"
} | sed 's/private func/func/' > "$tmp/store"
awk '/\/\/\/ `inVault`: not the account key any more/ { on = 1 } /\/\/ The keychain door.s secret in the dry run/ { on = 0 } on' \
  "$account" > "$tmp/keychain"
for name in saveSynced vaultStep keepDoor doorToCome link restore adopt; do
  grep -q "func $name" "$tmp/store" || { echo "Account.swift: $name not found between the marks"; exit 1; }
done
for name in save saveDoor; do
  grep -q "func $name(" "$tmp/keychain" || { echo "Account.swift: $name not found between the marks"; exit 1; }
done
sed -e "/^\/\/ STORE STEPS$/r $tmp/store" -e "/^\/\/ KEYCHAIN STEPS$/r $tmp/keychain" "$here/KeepDoor.swift" > "$tmp/main.swift"
sed '/^import YoCore$/d' "$source/SyncedRestore.swift" > "$tmp/SyncedRestore.swift"
swiftc -module-cache-path "$tmp/modules" -swift-version 6 "$tmp/main.swift" "$tmp/SyncedRestore.swift" \
  "$source/DeviceLimit.swift" \
  "$source/RecoveryRules.swift" -o "$tmp/check"
"$tmp/check"
