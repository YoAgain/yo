#!/usr/bin/env bash
# A Yo from the list (Inbox.send and what is kept to go again, the shipped lines), on Linux: one that waits is never "Not
# Sent", to a group as to a friend, so nobody taps a second one; one kept here goes once, wherever Yo ends; what refuses it
# later is told as after a tap.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
app="${APP:-$here/../YoApp/Sources/YoApp}"
tmp=$(mktemp -d)
trap "rm -rf \"$tmp\"" EXIT
inbox="$app/List/Inbox.swift"
part() { sed -n "/^$1/,/^$2/p" "$inbox" | sed '$d'; }
{
  echo "import Foundation"
  echo "@MainActor final class Inbox {"
  part "  func send(to friend: Friend" "  enum Lookup"
  part "  \/\/\/ .number.: one kept here\|^  private func sendNow(" "  \/\/\/ \(An extension sent\|The photo outbox gave\)"
  part "  \/\/\/ Yos kept for groups this account is out of go" "  \/\/\/ Yos the hub did not take yet"
  part "  \/\/\/ What the core held for a friend goes now" "  @ObservationIgnored private var delivering"
  part "  \/\/\/ Counts the networks that came" "  \/\/\/ A wait .reconnect. can end early"
  grep -E "^  static let (groupEmpty|requestWaiting|confirmNewKey)" "$inbox"
  cat <<'S'
  var delivering: Task<Void, Never>?, delivers = 0
  func deliverLater(accounts: AccountStore, friends: Friends) { delivers += 1 }
  func take(_ events: [YoEvent], contacts: [YoContact], client: YoClient, accounts: AccountStore, friends: Friends) async {}
  func noteContact(_ contact: YoContact, client: YoClient) {}
  func reconnect() {
    networks += 1
    for rest in rests.values { rest.cancel() }
  }
  func forgetMedia() {
    unsent = [:]
    KeptYos.clear()
    resending?.cancel()
    resending = nil
  }
S
  # Before the list was told how a kept Yo ended.
  grep -q "var keptEnded" "$inbox" || echo "  var keptEnded: ((Friend, String?) -> Void)?"
  echo "}"
  sed -n "/^enum KeptYos {/,/^}/p" "$inbox"
} | sed -e "s/@ObservationIgnored //; s/^  private(set) var/  var/; s/^  private /  /; s/UserDefaults.standard/Kept.disk/g" > "$tmp/Inbox.swift"
grep -q "func sendNow" "$tmp/Inbox.swift"
grep -q "func resume" "$tmp/Inbox.swift"
sed "s/^import YoCore$//" "$app/Shared/Waits.swift" > "$tmp/Waits.swift"
swiftc -module-cache-path "$tmp/modules" -swift-version 6 "$here/ListSend.swift" "$tmp/Inbox.swift" "$tmp/Waits.swift" \
  -parse-as-library -o "$tmp/check"
"$tmp/check"
