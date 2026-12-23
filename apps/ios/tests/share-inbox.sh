#!/usr/bin/env bash
# The app's side of a share (ShareInbox in Share.swift, with the real note and VideoTrim) on Linux: a video over the
# limit whose sheet closed before its part was chosen is asked for in the app and never sent unasked; what else waits
# goes meanwhile, and nothing is lost in silence. The disk is real; the core, the outbox and the videos are stubbed.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
app="$here/../YoApp/Sources/YoApp"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cat > "$tmp/YoCore.swift" <<'SWIFT'
public protocol OneSend: AnyObject, Sendable {
  func take() -> Bool
  func putBack()
  func queued()
}
public enum ProductText: Sendable { case videoTooLong, videoUnreadable, notSent }
public enum ProductLanguage: Sendable { case english }
public func productText(text: ProductText, lang: ProductLanguage) -> String { "\(text)" }
public func productVideoLimitLabel() -> String { "max 10 s" }
SWIFT
swiftc -module-cache-path "$tmp/modules" -swift-version 6 -emit-library -emit-module -module-name YoCore \
  "$tmp/YoCore.swift" -o "$tmp/libYoCore.so"
python3 -I - "$app" "$tmp/inbox.swift" <<'PY'
from pathlib import Path
import sys
app = Path(sys.argv[1])
def part(file, start, end):
    source = (app / file).read_text()
    at = source.index(start)
    return source[at:source.index(end, at)]
Path(sys.argv[2]).write_text("\n".join([
    "import Foundation\nimport Observation\nimport YoCore",
    part("Media/Share.swift", "@MainActor\nenum ShareInbox", "  /// Nil when signed out. Written"),
    "  private static let writing = DispatchQueue(label: \"list\")\n",
    part("Media/Share.swift", "  static func clear()", "extension AccountStore"),
    part("Shared/VideoTrimmer.swift", "/// One video waiting", "extension View"),
    "extension ShareBridge {",
    part("Shared/ShareBridge.swift", "  struct Share: Codable", "  /// Without the group"),
    "}\n",
]))
PY
cat > "$tmp/stubs.swift" <<'SWIFT'
import Foundation
import YoCore

let group = FileManager.default.temporaryDirectory.appendingPathComponent("share-inbox-\(UUID().uuidString)")
enum ShareBridge {
  static var container: URL? { group }
  static var outbox: URL? {
    let dir = group.appendingPathComponent("Outbox")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
  }
  static func media(_ share: Share, in dir: URL) -> URL {
    dir.appendingPathComponent(share.id.uuidString + (share.kind == .photo ? ".jpg" : ".mp4"))
  }
}
/// A video is its length in seconds as text; "fails" opens but cannot be made, anything else does not open.
struct MediaFile: Sendable {
  enum Kind: String, Codable, Sendable { case photo, video }
  let kind: Kind, data: Data, width: Int, height: Int, durationMs: UInt32
  static let longestVideo = 10.0
  static func text(_ url: URL) -> String { (try? String(contentsOf: url, encoding: .utf8)) ?? "" }
  static func length(of video: URL) async -> Double? { text(video) == "fails" ? 5 : Double(text(video)) }
  static func pictures(in video: URL) async -> Int { await length(of: video) == nil ? 0 : 1 }
  static func video(_ recording: URL) async -> MediaFile? {
    defer { try? FileManager.default.removeItem(at: recording) }
    guard Double(text(recording)) != nil else { return nil }
    return MediaFile(kind: .video, data: Data(text(recording).utf8), width: 1, height: 1, durationMs: 1)
  }
  static func photo(_ data: Data) -> MediaFile? {
    MediaFile(kind: .photo, data: data, width: 1, height: 1, durationMs: 0)
  }
}
final class YoClient: Sendable {}
@MainActor final class AccountStore {
  var client: YoClient? = YoClient()
  var shareOwner: String? = "me"
}
@MainActor final class MediaOutbox {
  var sent: [UUID: String] = [:]
  var count = 0
  func send(_ file: MediaFile, to: String, from: YoClient?, accounts: AccountStore, id: UUID, at: Date, share: String?) async -> Bool {
    sent[id] = String(decoding: file.data, as: UTF8.self)
    count += 1
    return true
  }
}
enum Stats { static func sentYo(to: String) {} }
enum Diagnostics { static func record(_: Error) {} }
@MainActor final class Problems {
  static let shared = Problems()
  var said: [String] = []
  func say(_ message: String) { said.append(message) }
}
@MainActor final class UIApplication {
  enum State { case active, background }
  static let shared = UIApplication()
  var applicationState = State.active
}
@MainActor final class WatchLink {
  static let shared = WatchLink()
  func publish(_: String?) {}
}
enum FriendSpotlight { static func wipe() {} }
enum SiriMessages { static func teachNames(_: String?) {} }
SWIFT
cat > "$tmp/main.swift" <<'SWIFT'
import Foundation
import YoCore

func check(_ ok: Bool, _ what: String, line: Int = #line) {
  guard ok else { print("FAILED line \(line): \(what)"); exit(1) }
}
defer { try? FileManager.default.removeItem(at: group) }

let accounts = AccountStore(), outbox = MediaOutbox()
var shown: VideoTrim?
@MainActor func take() async {
  ShareInbox.take(outbox: outbox, accounts: accounts)
  try? await Task.sleep(for: .milliseconds(150))
}
/// As the extension leaves it; `cut` nil: as the released version did, without the field.
@MainActor func shared(_ text: String, _ kind: String = "video", cut: Bool? = nil, owner: String = "me") -> UUID {
  let id = UUID(), dir = ShareBridge.outbox!
  let field = cut.map { ",\"cut\":\($0)" } ?? ""
  let note = "{\"id\":\"\(id.uuidString)\",\"owner\":\"\(owner)\",\"to\":\"a\",\"name\":\"Mia\",\"kind\":\"\(kind)\","
    + "\"width\":0,\"height\":0,\"durationMs\":0,\"created\":1,\"original\":\"mov\"\(field)}"
  try! Data(text.utf8).write(to: dir.appendingPathComponent(id.uuidString + (kind == "photo" ? ".jpg" : ".mp4")))
  try! Data(note.utf8).write(to: dir.appendingPathComponent(id.uuidString + ".json"))
  return id
}
@MainActor func files(_ id: UUID) -> Int {
  ((try? FileManager.default.contentsOfDirectory(atPath: ShareBridge.outbox!.path)) ?? [])
    .filter { $0.hasPrefix(id.uuidString) }.count
}
/// The list opens the trimmer; `shown` is it.
@MainActor func open() async -> Task<Void, Never> {
  let task = Task { await ShareInbox.choose(outbox: outbox, accounts: accounts) { shown = $0 } }
  try? await Task.sleep(for: .milliseconds(50))
  return task
}
@MainActor func cut(_ text: String) -> URL {
  let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).mov")
  try! Data(text.utf8).write(to: url)
  return url
}
@MainActor func settle(_ task: Task<Void, Never>) async {
  await task.value
  try? await Task.sleep(for: .milliseconds(150))
}

// Too long, nobody chose: asked, not sent; what waits beside it goes.
let long = shared("60"), photo = shared("p", "photo"), short = shared("5")
await take()
check(outbox.sent == [photo: "p", short: "5"], "the others go, it does not: \(outbox.sent)")
check(ShareInbox.trims.next?.share.id == long && files(long) == 2 && shown == nil, "it waits for the trimmer")
// The trimmer open: not asked twice, however often the app looks. Closed by anything but X: asked again next time.
var opened = await open()
check(shown != nil && ShareInbox.trims.next == nil, "open")
await take()
check(ShareInbox.trims.next == nil, "asked once")
shown?.finish(.cancelled)
await settle(opened)
check(shown == nil && files(long) == 2 && ShareInbox.trims.next == nil && outbox.sent[long] == nil, "as it was")
await take()
check(ShareInbox.trims.next?.share.id == long, "asked again")
// Its cut not saved: said, and asked again.
opened = await open()
shown?.finish(.failed(.tooLong))
await settle(opened)
check(Problems.shared.said == ["videoTooLong · max 10 s"] && files(long) == 2, "not saved: \(Problems.shared.said)")
await take()
// Its part chosen, a hair over the limit: that goes, once, under the share's id, not asked again.
opened = await open()
shown?.finish(.cut(cut("10.02")))
await settle(opened)
check(outbox.sent[long] == "10.02" && outbox.count == 3 && files(long) == 0, "the chosen part: \(outbox.sent)")
check(ShareInbox.trims.next == nil, "answered")

// X: given up for good.
let refused = shared("60")
await take()
opened = await open()
shown?.refuse()
await settle(opened)
await take()
check(files(refused) == 0 && outbox.sent[refused] == nil && ShareInbox.trims.next == nil, "X")

// Two: one after the other. Signed out with the trimmer open: it closes, nothing is sent or kept.
let first = shared("60"), second = shared("70")
await take()
opened = await open()
ShareInbox.clear()
await settle(opened)
check(shown == nil && files(first) + files(second) == 0 && ShareInbox.trims.next == nil, "signed out")
check(outbox.count == 3, "nothing sent")

// Chosen in the extension already: goes. Another account's: neither asked nor sent.
let chosen = shared("10.02", cut: true), other = shared("60", owner: "you")
await take()
check(outbox.sent[chosen] == "10.02" && ShareInbox.trims.next == nil, "chosen before")
check(files(other) == 0 && outbox.sent[other] == nil, "another account's")

// It does not open, or cannot be made: said once Yo is in front, kept until then.
Problems.shared.said = []
UIApplication.shared.applicationState = .background
let broken = shared("?"), fails = shared("fails")
await take()
check(files(broken) == 2 && files(fails) == 2 && Problems.shared.said.isEmpty, "in the background")
UIApplication.shared.applicationState = .active
await take()
check(files(broken) + files(fails) == 0, "over")
check(Set(Problems.shared.said) == ["videoUnreadable", "notSent"], "\(Problems.shared.said)")
print("share-inbox: ok")
SWIFT
swiftc -module-cache-path "$tmp/modules" -swift-version 6 -I "$tmp" -L "$tmp" -lYoCore \
  "$app/Shared/ShareNote.swift" "$app/Shared/VideoRefusal.swift" "$tmp/inbox.swift" "$tmp/stubs.swift" \
  "$tmp/main.swift" -o "$tmp/check"
LD_LIBRARY_PATH="$tmp${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" "$tmp/check"
