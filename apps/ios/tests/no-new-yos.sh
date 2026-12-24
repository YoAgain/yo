#!/usr/bin/env bash
# What a push with nothing new says (ShareBridge.again), on Linux: the newest Yo notification again, quietly; with none on
# the screen "No new Yos", or "You may have received a Yo" if that is not known. Silent, never a bare "Yo".
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
python3 -I - "${YO_SOURCE:-$here/../YoApp/Sources/YoApp/Shared/ShareBridge.swift}" "$tmp/bridge.swift" <<'PY'
from pathlib import Path
import sys
source = Path(sys.argv[1]).read_text()
start = source.index("  private static func nothings(")
end = source.index("\n  }\n", source.index("private static func again(")) + 5
Path(sys.argv[2]).write_text("import Foundation\nenum ShareBridge {\n  static let yoCategory = \"yo\"\n"
  + source[start:end].replace("private static", "static") + "}\n")
PY
cat > "$tmp/stubs.swift" <<'SWIFT'
import Foundation
enum Level { case active, passive }
final class UNMutableNotificationContent {
  var title = "", subtitle = "", body = "You may have received a Yo", categoryIdentifier = "yo", threadIdentifier = ""
  var sound: String? = "yo.caf", interruptionLevel = Level.active, badge: NSNumber?
  var userInfo: [AnyHashable: Any] = [:]
}
struct UNNotificationRequest { let identifier: String; let content: UNMutableNotificationContent }
struct UNNotification { let request: UNNotificationRequest; let date: Date }
final class UNUserNotificationCenter {
  nonisolated(unsafe) static let one = UNUserNotificationCenter()
  static func current() -> UNUserNotificationCenter { one }
  func setBadgeCount(_: Int) {}
}
enum Text { case yo, noNewYos, notificationFallback }
enum Language { case english }
func productText(text: Text, lang: Language) -> String {
  switch text { case .yo: "Yo"; case .noNewYos: "No new Yos"; case .notificationFallback: "You may have received a Yo" }
}
enum NotifyFallback {
  static let text = productText(text: .notificationFallback, lang: .english)
  static let noNewYos = productText(text: .noNewYos, lang: .english)
}
SWIFT
cat > "$tmp/main.swift" <<'SWIFT'
import Foundation
func check(_ ok: Bool, _ what: String) { if !ok { fatalError(what) } }
func quiet(_ c: UNMutableNotificationContent) -> Bool { c.sound == nil && c.interruptionLevel == .passive }
for (unsure, body) in [(false, "No new Yos"), (true, "You may have received a Yo")] {
  let content = UNMutableNotificationContent()
  check(ShareBridge.again(content, over: [], unread: 0, unsure: unsure) == [], "replaces none")
  check(content.body == body && content.title.isEmpty && quiet(content), "\(unsure): \(content.body)")
  check(content.categoryIdentifier.isEmpty, "nobody's, so no Yo Back on it")
}
let old = UNMutableNotificationContent()
(old.body, old.categoryIdentifier) = ("No new Yos", "")
let nothing = UNNotification(request: UNNotificationRequest(identifier: "old", content: old), date: .now)
check(ShareBridge.again(UNMutableNotificationContent(), over: [nothing], unread: 0, unsure: false) == ["old"], "never two")
let shown = UNMutableNotificationContent()
(shown.title, shown.body, shown.threadIdentifier, shown.userInfo) = ("MIA", "Yo", "mia", ["id": "mia/1"])
let content = UNMutableNotificationContent()
let on = [UNNotification(request: UNNotificationRequest(identifier: "one", content: shown), date: .now)]
check(ShareBridge.again(content, over: on, unread: 1, unsure: false) == ["one"], "in its place")
check(content.title == "MIA" && content.threadIdentifier == "mia" && quiet(content), "the newest again, quietly")
print("Nothing new: quiet, never a bare Yo, and said only when known")
SWIFT
swiftc -module-cache-path "$tmp/modules" -swift-version 6 "$tmp/bridge.swift" "$tmp/stubs.swift" "$tmp/main.swift" -o "$tmp/check"
"$tmp/check"
