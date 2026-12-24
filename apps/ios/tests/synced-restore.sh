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
guard SyncedRestore.takesKey(storedIsDoor: false, inVault: false, oldPathHolds: true) else {
  fatalError("no vault: not backed up")
}
for n in 1..<8 where SyncedRestore.takesKey(storedIsDoor: n & 1 != 0, inVault: n & 2 != 0, oldPathHolds: n & 4 == 0) {
  fatalError("the account key over a vault's door, or without the hub's word: \(n)")
}
guard SyncedRestore.keepsDoor(doorDue: true, inKeychain: false) else { fatalError("a door never made is not made") }
guard SyncedRestore.keepsDoor(doorDue: false, inKeychain: true) else { fatalError("a dead door is not made anew") }
guard !SyncedRestore.keepsDoor(doorDue: false, inKeychain: false) else { fatalError("an item taken out comes back") }
print("ok: a door only where one is due or the account is in the keychain")
print("ok: the account key goes in without a vault only")
SWIFT
swiftc -module-cache-path "$tmp/modules" -swift-version 6 -I "$tmp" -L "$tmp" -lYoCore \
  "$here/../YoApp/Sources/YoApp/Account/SyncedRestore.swift" "$tmp/main.swift" -o "$tmp/check"
LD_LIBRARY_PATH="$tmp${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" "$tmp/check"
