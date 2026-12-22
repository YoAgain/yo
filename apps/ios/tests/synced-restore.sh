#!/usr/bin/env bash
# The rule for a failed sign-in from the synced account item (SyncedRestore.swift) on Linux, without an iOS device or
# the Rust FFI: whatever the failure (409 name taken, device limit, vault; 500; 426; the network), the item is kept.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cat > "$tmp/YoCore.swift" <<'SWIFT'
public enum YoError: Error { case Network(message: String), Refused(status: UInt16), Replaced, Clock }
SWIFT
swiftc -module-cache-path "$tmp/modules" -swift-version 6 -emit-library -emit-module -module-name YoCore "$tmp/YoCore.swift" -o "$tmp/libYoCore.so"
cat > "$tmp/main.swift" <<'SWIFT'
import YoCore
enum AccountError: Error { case taken, keychain, hub(YoError) }
let failures: [(String, Error)] = [
  ("409 name taken", AccountError.taken),
  ("409 device limit", AccountError.hub(.Refused(status: 409))),
  ("500", AccountError.hub(.Refused(status: 500))),
  ("503", AccountError.hub(.Refused(status: 503))),
  ("426", AccountError.hub(.Refused(status: 426))),
  ("404", AccountError.hub(.Refused(status: 404))),
  ("network", AccountError.hub(.Network(message: "offline"))),
  ("replaced", AccountError.hub(.Replaced)),
  ("keychain", AccountError.keychain),
]
for (name, error) in failures where SyncedRestore.removesItem(after: error) {
  fatalError("\(name) takes the synced item out")
}
print("ok: \(failures.count) failures keep the synced item")
guard SyncedRestore.takesKey(storedIsDoor: false, inVault: false) else { fatalError("no vault: not backed up") }
for (door, vault) in [(true, false), (false, true), (true, true)] where SyncedRestore.takesKey(storedIsDoor: door, inVault: vault) {
  fatalError("the account key over a vault's door: stored door \(door), in the vault \(vault)")
}
print("ok: the account key goes in without a vault only")
SWIFT
swiftc -module-cache-path "$tmp/modules" -swift-version 6 -I "$tmp" -L "$tmp" -lYoCore \
  "$here/../YoApp/Sources/YoApp/Account/SyncedRestore.swift" "$tmp/main.swift" -o "$tmp/check"
LD_LIBRARY_PATH="$tmp${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" "$tmp/check"
