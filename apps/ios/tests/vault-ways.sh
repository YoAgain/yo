#!/usr/bin/env bash
# The ways back once the vault is here, on Linux: a passkey of before the vault is asked, not replaced by a new one; one
# made and not tried to the end is tried again, by the kind it is; the recovery key counts as the person's only once saved on
# its screen or typed. The real steps of Account.swift (`refreshVault` to `confirmVaultPasskey`) and RecoveryRules.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
source="$here/../YoApp/Sources/YoApp/Account"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
{
  awk '/  func markWordsSaved/ { on = 1 } /  func declinePasskey/ { on = 0 } on' "$source/Account.swift"
  awk '/  var keychainRecoveryActive/ { on = 1 } /  \/\/\/ A client just opened/ { on = 0 } on' "$source/Account.swift"
  awk '/  private func saveSynced/ { on = 1 } /  func removeVaultPasskey/ { on = 0 } on' "$source/Account.swift"
  awk '/  \/\/\/ The keychain door.s secret in this/ { on = 1 } /  \/\/\/ Whether the code still takes/ { on = 0 } on' "$source/Devices.swift"
} > "$tmp/steps"
awk '/^struct WaysBack/ { on = 1 } on; /^}/ { on = 0 }' "$source/Devices.swift" > "$tmp/ways.swift"
grep -q "var keychainRecoveryActive" "$tmp/steps" || { echo "Account.swift: keychainRecoveryActive not found"; exit 1; }
for name in keychainOpens readWaysBack saveSyncedAgain devicesChanged markWordsSaved refreshVault addVaultPasskey confirmVaultPasskey; do
  grep -q "func $name" "$tmp/steps" || { echo "Account.swift: $name not found between the marks"; exit 1; }
done
sed "/^\/\/ STEPS$/r $tmp/steps" "$here/VaultWays.swift" | cat - "$tmp/ways.swift" > "$tmp/main.swift"
swiftc -module-cache-path "$tmp/modules" -swift-version 6 "$tmp/main.swift" "$source/RecoveryRules.swift" -o "$tmp/check"
"$tmp/check"
