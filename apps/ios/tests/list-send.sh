#!/usr/bin/env bash
# A Yo from the list (Inbox.send and what is kept to go again, the shipped lines), on Linux: one that waits is never "Not
# Sent", to a group as to a friend, so nobody taps a second one; one kept here goes once, wherever Yo ends; what refuses it
# later is told as after a tap. Then the same in random order with whatever may happen (ListFuzz.swift): YO_SEED=n YO_RUNS=n.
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
  part "  \/\/\/ Nobody can give a number now" "  \/\/\/ \(An extension sent\|The photo outbox gave\)"
  part "  \/\/\/ Yos kept for groups this account is out of go" "  \/\/\/ While the list is on screen"
  part "  \/\/\/ Counts the networks that came" "  \/\/\/ A wait .reconnect. can end early"
  grep -E "^  static let (groupEmpty|requestWaiting|confirmNewKey)" "$inbox"
  cat <<'S'
  func take(_ events: [YoEvent], contacts: [YoContact], client: YoClient, accounts: AccountStore, friends: Friends) async {}
  func noteContact(_ contact: YoContact, client: YoClient) {}
  func reconnect() {
    wake()
  }
  func forgetMedia() {
    unsent.clear()
    phoneOver()
    resending?.cancel()
    resending = nil
  }
  /// What the tests ask.
  static func onDisk() -> [String: [String]] {
    let kept = (Disk.files["/disk/Kept/yos.json"].flatMap { try? JSONSerialization.jsonObject(with: $0) }) as? [String: Any]
    return (kept?["bars"] as? [String: [String: Any]] ?? [:]).mapValues { $0["numbers"] as? [String] ?? [] }
  }
  static func numbersOnDisk() -> [String] { onDisk().values.flatMap { $0 } }
  /// None where another account left them.
  static func numbersOnDisk(of account: Data) -> [String] {
    let kept = (Disk.files["/disk/Kept/yos.json"].flatMap { try? JSONSerialization.jsonObject(with: $0) }) as? [String: Any]
    return kept?["account"] as? String == account.base64EncodedString() ? numbersOnDisk() : []
  }
  static func keptOnDisk() -> Int { numbersOnDisk().count }
  static func nextOnDisk(_ bar: UUID) -> String { onDisk()[bar.uuidString]![0] }
  static func doneOnDisk(_ bar: UUID, _ number: String) {
    let kept = UnsentYos()
    kept.account = Data("me".utf8).base64EncodedString()
    kept.done(bar, number)
  }
  /// The bars whose Yos go by themselves.
  var waitsNow: Set<UUID> { Set(unsent.waiting) }
  var keptNow: [(bar: UUID, number: String, asks: Bool)] {
    unsent.all.map { ($0.bar, $0.number, !unsent.waiting.contains($0.bar) || unsent.tried.contains($0.bar)) }
  }
S
  echo "}"
  sed "/^import Foundation/d" "$app/List/UnsentYos.swift"
  echo "enum Diagnostics {"
  sed -n "/^  static func saveKind/,/^  }/p" "$app/Shared/Diagnostics.swift"
  echo "}"
} | sed -e "s/@ObservationIgnored //; s/^  private(set) var/  var/; s/^  private /  /; s/UserDefaults.standard/Kept.disk/g" \
  -e "s/Task.sleep(for:/Time.sleep(for:/g; s/Date\.now/Time.date/g; s/time: Date = \.now/time: Date = Time.date/; s/at: \.now/at: Time.date/" \
  -e "s/FileManager.default/Disk/g; s/Data(contentsOf: Self.file)/Disk.read(Self.file)/" \
  -e "s/URL { \.applicationSupportDirectory.appending(path: \(.*\)) }/URL { Disk.folder.appendingPathComponent(\1) }/" \
  -e "s/try data.write(to: Self.file, .*/try Disk.write(data, to: Self.file)/" > "$tmp/Inbox.swift"
grep -q "func sendNow" "$tmp/Inbox.swift"
grep -q "func resume" "$tmp/Inbox.swift"
grep -q "func deliverLater" "$tmp/Inbox.swift"
sed "s/^import YoCore$//" "$app/Shared/Waits.swift" > "$tmp/Waits.swift"
swiftc -module-cache-path "$tmp/modules" -swift-version 6 "$here/ListSend.swift" "$here/ListFuzz.swift" \
  "$tmp/Inbox.swift" "$tmp/Waits.swift" "$app/Media/StorageFullGate.swift" \
  -O -parse-as-library -o "$tmp/check"
# A seed gives the same run each time.
SWIFT_DETERMINISTIC_HASHING=1 LIBDISPATCH_COOPERATIVE_POOL_STRICT=1 "$tmp/check"
