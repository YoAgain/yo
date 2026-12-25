#!/usr/bin/env bash
# Signed out, replaced or opened anew in the middle of something (AccountStore.session), the shipped lines on Linux or a
# Mac: what began for an account is over once that one left, and goes on where only its client was opened anew. And what
# opens its state: a full or refused storage costs nothing, however long it lasts; only a damaged state goes, aside. The
# core, the keychain and UIKit are stubbed (AccountSession.swift).
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
app="${APP:-$here/../YoApp/Sources/YoApp}"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
account="$app/Account/Account.swift"
part() { sed -n "/^  $1/,/^  }/p" "$account"; }
{
  echo "import Foundation"
  echo "@MainActor final class AccountStore: Stubs {"
  part "@ObservationIgnored private(set) var session"  # and the account below it
  part "func reopenClosed() async"
  part "func openNow(wake"
  echo "  let openRetry = OpenRetry()"
  part "func clientSoon("
  part "private func open() async"
  part "private func openOnce() async"
  grep "^  nonisolated private static func notNow" "$account"
  part "private static func surely"
  part "nonisolated private static func damaged"
  part "@ObservationIgnored private(set) var noRoom"
  part "private func lookForRoom"
  part "func recover() async"
  part "private func migrate() async"
  part "func confirmVaultPasskey() async"
  part "private func still("
  part "private func hub<"
  part "func deleteAccount() async"
  part "func replaced("
  part "private func keepUnsent("
  # What a sign-out does at once; the rest is files and the keychain.
  sed -n "/^  func reset(/,/^    wiping()/p" "$account"
  echo "  }"
  echo "}"
  echo "@MainActor enum YoApp {"
  sed -n "/^  private static func forget(/,/^  }/p" "$app/App/YoApp.swift"
  echo "  static func wire(_ accounts: AccountStore, _ friends: Friends, _ inbox: Inbox, _ outbox: MediaOutbox) {"
  grep "^    accounts.unsentHere = " "$app/App/YoApp.swift"
  sed -n "/^    accounts.wiping = {/,/^    }/p" "$app/App/YoApp.swift"
  echo "  }"
  echo "}"
} | sed -e "s/@ObservationIgnored //; s/^  private(set) var/  var/; s/^  private /  /; s/^  nonisolated private /  nonisolated /" > "$tmp/Shipped.swift"
{
  echo "import Foundation"
  echo "import Observation"
  sed -n "/^@MainActor @Observable/,/^}/p" "$app/App/Push.swift" | sed "s/fileprivate func/func/"
} > "$tmp/Push.swift"
for name in "func damaged" "var noRoom" "func lookForRoom" "func recover()" "func migrate()" "func confirmVaultPasskey" "func open()" "func reset" "accounts.wiping" "var session" "func hub"; do
  grep -q "$name" "$tmp/Shipped.swift" || { echo "not found: $name"; exit 1; }
done
swiftc -module-cache-path "$tmp/modules" -swift-version 6 -parse-as-library "$here/AccountSession.swift" "$tmp/Shipped.swift" \
  "$tmp/Push.swift" "$app/App/PushTurn.swift" "$app/App/PushResend.swift" "$app/Account/OpenRetry.swift" -o "$tmp/check"
run=("$tmp/check")
if command -v timeout > /dev/null; then run=(timeout 240 "${run[@]}"); fi
HOME="$tmp" "${run[@]}"
