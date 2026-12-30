#!/usr/bin/env bash
# The app's line of photos and videos (MediaOutbox in Media.swift) on Linux: two photos to a friend whose key changed are
# told as that, not as sent or failed, and go once each when it is confirmed. The disk, the core and the app are stubbed.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
app="$here/../YoApp/Sources/YoApp"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
swiftc -module-cache-path "$tmp/modules" -swift-version 6 -emit-library -emit-module -module-name YoCore "$here/WaitsCore.swift" -o "$tmp/libYoCore.so"
python3 -I - "$app/Media/Media.swift" "$tmp/outbox.swift" <<'PY'
from pathlib import Path
import sys
source = Path(sys.argv[1]).read_text()
start, end = source.index('struct StoredMedia:'), source.index('/// Received media, kept until seen once.')
Path(sys.argv[2]).write_text('import Foundation\nimport Observation\nimport YoCore\n' + source[start:end])
PY
cat > "$tmp/stubs.swift" <<'SWIFT'
import Foundation
import YoCore

struct YoMedia: Sendable { let id, key, sha256: Data; let size: UInt32; let width, height: UInt16 }
func sealMedia(plain: Data, width: UInt16, height: UInt16) throws -> (media: YoMedia, ciphertext: Data) {
  (YoMedia(id: plain, key: Data(), sha256: Data(), size: 1, width: width, height: height), plain)
}
/// Under a new id: here, its name with a mark.
func mediaAgain(media: YoMedia) throws -> YoMedia {
  YoMedia(id: media.id + Data("+".utf8), key: media.key, sha256: media.sha256, size: media.size, width: media.width, height: media.height)
}
enum MessageKind { case photo(media: YoMedia), video(media: YoMedia, durationMs: UInt32) }
struct YoEvent: Sendable {}
struct YoContact: Sendable { let user: String; var handles: [String] = [] }
func sendTarget(to: String) -> String { to }
final class YoClient: @unchecked Sendable {
  /// What the core does with a photo (its bytes): its upload, its Yo.
  nonisolated(unsafe) var uploads: (String) throws -> Void = { _ in }
  nonisolated(unsafe) var sends: (String) throws -> Void = { _ in }
  nonisolated(unsafe) var asked: [String] = []
  func userId() -> String { "me" }
  func contact(user: String) throws -> YoContact? { YoContact(user: user) }
  func groups() throws -> [(id: String, left: Bool)] { [] }
  /// Uploaded for the devices known now: a friend's new one finds it gone.
  nonisolated(unsafe) var counted: [String] = []
  func uploadMediaTo(target: String, media: YoMedia, ciphertext: Data) throws -> [YoEvent] {
    counted.append(String(decoding: media.id, as: UTF8.self))
    try uploads(String(decoding: media.id, as: UTF8.self))
    return []
  }
  /// What each pick was uploaded as: the first friend's. One at a time per pick; twice to one friend is an upload of its own.
  nonisolated(unsafe) var shares: [String: (media: YoMedia, to: Set<String>)] = [:]
  nonisolated(unsafe) private var turns: [String: NSLock] = [:]
  private let sharing = NSLock()
  func uploadMediaShared(target: String, share: String, media: YoMedia, ciphertext: Data) throws -> (media: YoMedia, events: [YoEvent]) {
    let turn = sharing.withLock {
      turns[share] = turns[share] ?? NSLock()
      return turns[share]!
    }
    return try turn.withLock {
      let there = sharing.withLock { shares[share] }
      if let there, !there.to.contains(target) {
        sharing.withLock { _ = shares[share]!.to.insert(target) }
        return (there.media, [])
      }
      try uploads(String(decoding: media.id, as: UTF8.self))
      if there == nil { sharing.withLock { shares[share] = (media, [target]) } }
      return (media, [])
    }
  }
  /// Each Yo with its friend, beside `sends`.
  nonisolated(unsafe) var yo: ((String, String) throws -> Void)?
  func send(target: String, kind: MessageKind) throws -> [YoEvent] {
    let media = switch kind { case .photo(let media), .video(let media, _): media }
    let photo = String(decoding: media.id, as: UTF8.self)
    if let yo { try yo(target, photo); return [] }
    asked.append(photo)
    try sends(photo)
    return []
  }
}
@MainActor final class AccountStore {
  var client: YoClient?
  func replaced(_ client: YoClient) {}
}
enum Hub { static func run<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T { try await Task.detached(operation: work).value } }
enum HubTransport { static let unsupported = false; nonisolated(unsafe) static var lost = 0 }
struct MediaFile: Sendable {
  enum Kind: String, Codable { case photo, video }
  let kind: Kind, data: Data, width: Int, height: Int, durationMs: UInt32
}
let folder = FileManager.default.temporaryDirectory.appendingPathComponent("media-outbox-\(UUID().uuidString)")
enum MediaStorage {
  enum Protection { case completeFileProtectionUntilFirstUserAuthentication }
  static func directory(_ name: String) -> URL {
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    return folder
  }
  static func write(_ data: Data, to url: URL, _: Protection) async -> Bool { (try? data.write(to: url)) != nil }
  static func quarantine(_: URL) -> Bool { false }
  static var kept: [FileAttributeKey: Any] { [:] }
  static func full(after _: (any Error)?) -> Bool { false }
  static func crowded(_: Bool) {}
  static var isRoomy: Bool { true }
}
/// Its own test is makings.sh.
enum SealedCopy {
  static func key() -> Data { Data([1]) }
  static func write(_ source: Makings.Source, to: URL, key: Data) throws {
    if case .data(let data) = source { try data.write(to: to) }
  }
  static func read(_ sealed: URL, to: URL, key: Data) throws { try Data(contentsOf: sealed).write(to: to) }
}
/// Set on the main queue: on Linux the main actor need not be on the thread `Thread.isMainThread` means.
let onMain = DispatchSpecificKey<Bool>()
enum ManifestSeal {
  enum Opened { case json(Data, legacy: Bool), notNow, unreadable }
  /// As the app's: read off the main thread only, which has it once it was read.
  nonisolated(unsafe) static var read = false
  static func key() throws { if DispatchQueue.getSpecific(key: onMain) == nil { read = true } }
  static func ready() async { read = true }
  static func seal(_ json: Data) -> Data? {
    try? key()
    return read ? json : nil
  }
  static func open(_ data: Data, of: URL) -> Opened { .json(data, legacy: false) }
  static func write(_ data: Data, to file: URL) -> Bool { (try? data.write(to: file)) != nil }
}
enum Diagnostics { static func recordUnreported(_: Error, place: String) {} }
enum ProductProblem: Equatable { case failed, notSent, noConnection, tooManyTries, serverUnreachable, waiting }
@MainActor final class Problems {
  static let shared = Problems()
  var told: [ProductProblem] = []
  func report(_ problem: ProductProblem, retry: (@MainActor () -> Void)? = nil) { told.append(problem) }
  func resolve(_ problem: ProductProblem) { told.removeAll { $0 == problem } }
  nonisolated static func problem(of error: Error) -> ProductProblem {
    switch error as? YoError {
    case .Network: .noConnection
    case .Refused(429): .tooManyTries
    case .Refused(503): .serverUnreachable
    default: .failed
    }
  }
}
@MainActor enum LeaveGroup { static func mediaOver(_: YoError, to: String, left: () async -> Bool) async -> Bool { false } }
enum Username { static func skeleton(_ name: String) -> String { name } }
enum ContactPages {
  static func contact(_: YoClient, where: (YoContact) -> Bool) throws -> YoContact? { nil }
  static func forEvents(_: [YoEvent], excluding: [String], client: YoClient) throws -> [YoContact] { [] }
}
SWIFT
cat > "$tmp/main.swift" <<'SWIFT'
import Foundation
import YoCore

func check(_ ok: Bool, _ what: String, line: Int = #line) {
  guard ok else { print("FAILED line \(line): \(what)"); exit(1) }
}
defer { try? FileManager.default.removeItem(at: folder) }

let client = YoClient(), accounts = AccountStore()
accounts.client = client
var bar: [String] = []
@MainActor func line() -> MediaOutbox {
  let outbox = MediaOutbox()
  outbox.waits = { _, words in bar.append(words) }
  outbox.wentLater = { _, _ in bar.append("sent") }
  return outbox
}
@MainActor func photo(_ name: String) -> MediaFile { MediaFile(kind: .photo, data: Data(name.utf8), width: 1, height: 1, durationMs: 0) }
@MainActor func camera(_ name: String, _ outbox: MediaOutbox) async -> SendEnd {
  await outbox.sendOnce(photo(name), to: "a", from: client, accounts: accounts, at: .now)
}
@MainActor func until(_ what: String, line: Int = #line, _ done: () -> Bool) async {
  for _ in 0..<500 where !done() { try? await Task.sleep(for: .milliseconds(10)) }
  check(done(), "\(what): \(bar) \(client.asked)", line: line)
}

DispatchQueue.main.setSpecific(key: onMain, value: true)
// Signed in just now: the key is not read yet, and the first photo goes all the same.
var outbox = line()
try? await Task.sleep(for: .milliseconds(100))
ManifestSeal.read = false
let first = await camera("0", outbox)
check(first == .sent && client.asked == ["0"], "the first photo after a sign-in: \(first)")
client.asked = []

// Whatever it is and however it was picked: its number of fetches is named once its Yo is with the hub, which only then
// names a friend's new device. Never uploaded for those known before.
check(await camera("n1", outbox) == .sent, "a photo of the camera")
let film = MediaFile(kind: .video, data: Data("n2".utf8), width: 1, height: 1, durationMs: 9)
check(await outbox.sendOnce(film, to: "a", from: client, accounts: accounts, at: .now) == .sent, "a video of the camera")
check(await outbox.sendOnce(photo("n3"), to: "group:g", from: client, accounts: accounts, at: .now) == .sent, "to a group")
check(await outbox.sendOnce(photo("n4"), to: "a", from: client, accounts: accounts, at: .now, share: "n") == .sent, "picked")
check(client.asked == ["n1", "n2", "n3", "n4"] && client.shares.count == 5, "each open, none shared: \(client.asked) \(client.shares.count)")
// Waited here until its number was named: a new upload, open as well.
client.sends = { if $0 == "n5" { throw YoError.MediaClosed } }
check(await camera("n5", outbox) == .sent && client.asked.last == "n5+", "again: \(client.asked)")
check(client.counted.isEmpty, "uploaded for a number of devices: \(client.counted)")
(client.asked, client.sends, client.shares) = ([], { _ in }, [:])

// One pick for three friends: uploaded once, and each one's Yo names that.
nonisolated(unsafe) var uploaded: [String] = []
client.uploads = { uploaded.append($0) }
outbox = line()
for (name, friend) in [("p1", "x"), ("p2", "y"), ("p3", "z")] {
  let kept = await outbox.send(photo(name), to: friend, from: client, accounts: accounts, share: "pick")
  check(kept, "kept")
}
await until("three went") { client.asked.count == 3 && outbox.waiting == 0 }
check(uploaded.count == 1 && Set(client.asked) == Set(uploaded), "one upload for all: \(uploaded) \(client.asked)")
// One that waited here until the upload was closed: its own, and nothing is said of it.
(client.asked, uploaded, bar) = ([], [], [])
client.sends = { if !$0.hasSuffix("+") { throw YoError.MediaClosed } }
let late = await outbox.sendOnce(photo("p4"), to: "w", from: client, accounts: accounts, at: .now, share: "pick")
check(late == .sent && uploaded == ["p4+"] && client.asked.last == "p4+", "\(late) \(uploaded) \(client.asked)")
check(bar.isEmpty && Problems.shared.told.isEmpty && outbox.waiting == 0, "nothing said: \(bar)")
(client.asked, client.uploads, client.sends) = ([], { _ in }, { _ in })

// From the camera, their key changed: the first is in the core's outbox, the second waits here, the third behind it.
nonisolated(unsafe) var confirmed = false
client.sends = { if !confirmed { throw $0 == "1" ? YoError.Held : YoError.Unconfirmed } }
outbox = line()
let ends = [await camera("1", outbox), await camera("2", outbox), await camera("3", outbox)]
check(ends == Array(repeating: .says("confirmNewKey"), count: 3), "said as it is: \(ends)")
check(outbox.waiting == 2 && outbox.unsentTo.isEmpty && Problems.shared.told.isEmpty, "nothing failed")
check(client.asked == ["1", "2"], "the third does not pass it: \(client.asked)")
// Confirmed (`Verification.resume`): both go, without a tap; the first is the core's, never sent again.
confirmed = true
outbox.retryNow()
await until("both went") { outbox.waiting == 0 }
check(client.asked == ["1", "2", "2", "3"] && bar == ["sent", "sent"], "once each: \(client.asked) \(bar)")

// Shared (nobody waits for its end): its bar says it once, however often it is looked at.
(bar, client.asked, confirmed) = ([], [], false)
check(await outbox.send(photo("s"), to: "a", from: client, accounts: accounts), "in line")
await until("told") { bar == ["confirmNewKey"] }
outbox.retryNow()
await until("looked at again") { client.asked.count == 2 }
try? await Task.sleep(for: .milliseconds(50))
check(bar == ["confirmNewKey"], "once: \(bar)")
confirmed = true
outbox.retryNow()
await until("went") { bar == ["confirmNewKey", "sent"] }

// Their app too old, said by the upload: nothing is in the core's outbox, so it stays here instead of being gone.
nonisolated(unsafe) var updated = false
(client.asked, client.sends) = ([], { _ in })
client.uploads = { _ in if !updated { throw YoError.Outdated } }
check(await camera("o", outbox) == .says("needsUpdate") && outbox.waiting == 1 && client.asked.isEmpty, "kept")
updated = true
outbox.retryNow()
await until("went") { outbox.waiting == 0 && client.asked == ["o"] }
// By its Yo: the core has it.
client.sends = { _ in throw YoError.Outdated }
check(await camera("q", outbox) == .says("needsUpdate") && outbox.waiting == 0, "the core's")

// Confirmed, but then no connection: it does not wait for a key any more, and says so; one behind it waits with it.
client.uploads = { _ in }
client.sends = { _ in throw YoError.Unconfirmed }
check(await camera("c", outbox) == .says("confirmNewKey"), "waits")
client.sends = { _ in throw YoError.Network }
(client.asked, bar) = ([], [])
outbox.retryNow()
await until("tried again") { client.asked == ["c"] && Problems.shared.told == [.waiting] }
check(bar == ["waitingToSend"], "for what it waits now: \(bar)")
check(await camera("d", outbox) == .says("waitingToSend"), "behind it")
client.sends = { _ in }
outbox.retryNow()
await until("both went") { outbox.waiting == 0 }
Problems.shared.told = []

// No connection: it waits, never "Not Sent", however often it is tried, and goes as a network comes.
nonisolated(unsafe) var tried = 0
client.uploads = { _ in tried += 1; throw YoError.Network }
bar = []
check(await camera("n", outbox) == .says("waitingToSend"), "no connection")
for tries in 2...(2 * Backoff.uploadTries) {
  outbox.connected()
  await until("try \(tries)") { tried == tries && Problems.shared.told.count == tries }
}
check(outbox.waiting == 1 && outbox.unsentTo.isEmpty && bar.isEmpty, "still waits: \(outbox.unsentTo) \(bar)")
client.uploads = { _ in }
outbox.connected()
await until("went as a network came") { outbox.waiting == 0 && bar == ["sent"] }

check(!Problems.shared.told.contains(.waiting), "its banner goes with it")

// Left while it goes: the background time asked for at its beginning lasts through its waits too, until it went.
var (begun, open) = (0, 0)
SendTime.shared.system = .init(begin: { _ in (begun, open) = (begun + 1, open + 1); return begun }, end: { _ in open -= 1 }, left: { 30 })
(tried, client.uploads) = (0, { _ in tried += 1; if tried < 2 { throw YoError.Network } })
check(await outbox.send(photo("w"), to: "a", from: client, accounts: accounts), "in line")
SendTime.shared.left()
await until("tried once") { tried == 1 }
for _ in 0..<20 {
  try? await Task.sleep(for: .milliseconds(10))
  check(begun == 1 && open == 1, "kept while it waits: \(begun) \(open)")
}
// It goes by itself after 5 s.
for _ in 0..<700 where outbox.waiting > 0 { try? await Task.sleep(for: .milliseconds(10)) }
try? await Task.sleep(for: .milliseconds(50))
check(outbox.waiting == 0 && tried == 2 && begun == 1 && open == 0, "one for all of it: \(tried) \(begun) \(open)")
(SendTime.shared.system, Problems.shared.told) = (nil, [])
SendTime.shared.back()

// Only the hub's word, no new network: tried again, but not over and over.
(tried, client.uploads) = (0, { _ in tried += 1; throw YoError.Network })
check(await camera("b", outbox) == .says("waitingToSend"), "no connection")
for _ in 0..<30 {
  outbox.connected(sure: false)
  try? await Task.sleep(for: .milliseconds(20))
}
check((2..<Backoff.uploadTries).contains(tried) && outbox.unsentTo.isEmpty, "bounded: \(tried)")
client.uploads = { _ in }
outbox.connected()
await until("went") { outbox.waiting == 0 }

// Yo ended while it waited: found at the next start it goes, and its bar says so, though nothing was told before.
client.uploads = { _ in throw YoError.Network }
check(await camera("r", outbox) == .says("waitingToSend"), "no connection, then Yo ends")
bar = []
client.uploads = { _ in }
outbox = line()
try? await Task.sleep(for: .milliseconds(100))
outbox.flush(accounts: accounts)
await until("told after a start") { outbox.waiting == 0 && bar == ["sent"] }

// A network comes while a try is still on the one before, its first or a later one, the upload or the Yo: that try's end
// says nothing, and it goes again at once, not after its wait.
for (yo, before) in [(false, 0), (false, 1), (true, 0), (true, 1)] {
  let over = DispatchSemaphore(value: 0)
  let answer: (String) throws -> Void = { _ in
    tried += 1
    if tried <= before { throw YoError.Network }
    if tried == before + 1 {
      over.wait()
      throw YoError.Network
    }
  }
  (tried, bar, client.uploads, client.sends) = (0, [], yo ? { _ in } : answer, yo ? answer : { _ in })
  let shown = Task { await camera("w", outbox) }
  if before > 0 {
    check(await shown.value == .says("waitingToSend"), "no connection at first")
    outbox.connected()
  }
  await until("on its way") { tried == before + 1 }
  outbox.connected()
  over.signal()
  await until("went on the new network, a Yo \(yo), \(before) before") { outbox.waiting == 0 && tried == before + 2 }
  check(before > 0 ? bar == ["sent"] : await shown.value == .sent && bar.isEmpty, "said: \(bar)")
}
(client.uploads, client.sends) = ({ _ in }, { _ in })
Problems.shared.told = []

// A hub that only answers errors: it waits up to the last try, over a restart, then for a tap.
client.uploads = { _ in tried += 1; throw YoError.Refused(status: 503) }
(bar, Problems.shared.told) = ([], [])
check(await camera("e", outbox) == .says("waitingToSend") && outbox.unsentTo.isEmpty, "the hub is busy")
let index = folder.appending(path: "outbox.json")
@MainActor func startedAgain(busy: Int) async throws -> MediaOutbox {
  var saved = try JSONSerialization.jsonObject(with: Data(contentsOf: index)) as! [[String: Any]]
  (saved[0]["busy"], saved[0]["next"]) = (busy, 0)
  try JSONSerialization.data(withJSONObject: saved).write(to: index)
  let outbox = line()
  try await Task.sleep(for: .milliseconds(100))
  outbox.flush(accounts: accounts)
  return outbox
}
tried = 0
outbox = try await startedAgain(busy: Backoff.uploadTries - 2)
await until("the last but one") { bar == ["waitingToSend"] && tried == 1 }
check(outbox.unsentTo.isEmpty, "tried again by itself")
outbox = try await startedAgain(busy: Backoff.uploadTries - 1)
await until("the last") { outbox.unsentTo == ["a"] && tried == 2 }
outbox.connected()
outbox.flush(accounts: accounts)
try? await Task.sleep(for: .milliseconds(100))
check(tried == 2 && bar == ["waitingToSend"], "waits for the tap: \(tried) \(bar)")
client.uploads = { _ in }
outbox.retryNow(to: "a")
await until("the tap sent it") { outbox.waiting == 0 && outbox.unsentTo.isEmpty && bar == ["waitingToSend", "sent"] }

// Past the hub's limit (429): it waits for the hub, also one that met no connection before, and says it once.
client.uploads = { _ in throw YoError.Network }
check(await camera("l", outbox) == .says("waitingToSend") && outbox.unsentTo.isEmpty, "no connection first")
client.uploads = { _ in throw YoError.Refused(status: 429) }
Problems.shared.told = []
bar = []
outbox.retryNow()
await until("limited") { Problems.shared.told == [.tooManyTries] }
check(outbox.unsentTo.isEmpty && bar.isEmpty, "waits: \(outbox.unsentTo) \(bar)")
check(await camera("m", outbox) == .says("waitingToSend") && outbox.unsentTo.isEmpty, "from the camera")
client.uploads = { _ in }
outbox.retryNow()
await until("went after the limit") { outbox.waiting == 0 && bar == ["sent", "sent"] }
Problems.shared.told = []

// Failures stay failures.
client.sends = { _ in throw YoError.Refused(status: 400) }
check(await camera("f", outbox) == .not && Problems.shared.told == [.notSent] && outbox.unsentTo == ["a"], "not sent")

// Kept by the build before as "Not Sent" after its last try without a network: it goes by itself after the update, and its
// bar says so; one the hub refused still waits for the tap.
@MainActor func fromBefore(tries: Int) async throws -> MediaOutbox {
  var saved = try JSONSerialization.jsonObject(with: Data(contentsOf: index)) as! [[String: Any]]
  check(saved[0]["failed"] as? Bool == true && saved[0]["missed"] as? Bool == true, "refused")
  saved[0]["tries"] = tries
  try JSONSerialization.data(withJSONObject: saved).write(to: index)
  let outbox = line()
  try await Task.sleep(for: .milliseconds(100))
  outbox.flush(accounts: accounts)
  outbox.connected()
  return outbox
}
(client.asked, client.sends, bar) = ([], { _ in }, [])
outbox = try await fromBefore(tries: 0)
try? await Task.sleep(for: .milliseconds(100))
check(outbox.unsentTo == ["a"] && client.asked.isEmpty, "a refusal waits for the tap")
outbox = try await fromBefore(tries: 8)
await until("the old one went") { client.asked == ["f"] && outbox.waiting == 0 && outbox.unsentTo.isEmpty && bar == ["sent"] }
// Noted at the tap (Makings.swift) while it is made: struck off before its upload begins, never both. Ended in between, the
// outbox's goes and the note is over; ended before, the note makes it again under its id.
let noted = folder.appending(path: "making.json")
nonisolated(unsafe) var together = false
(client.asked, client.sends) = ([], { _ in })
client.uploads = { _ in if FileManager.default.fileExists(atPath: noted.path) { together = true } }
let one = UUID()
await Makings.shared.begin(one, owner: "me", to: "a", kind: .photo, source: .data(Data("k".utf8)), created: .now)
check(outbox.unsentCount == 1 && outbox.unsentHere == [one.uuidString], "counted while it is made")
let note = try Data(contentsOf: noted)
check(await outbox.sendOnce(photo("k"), to: "a", from: client, accounts: accounts, id: one, at: .now) == .sent, "went")
check(!together && client.asked == ["k"] && Makings.shared.items.isEmpty, "one of the two: \(together) \(client.asked)")
await until("its file is gone, or the next under this id would lose its own") {
  !FileManager.default.fileExists(atPath: folder.appending(path: "\(one.uuidString).sealed").path)
}
client.uploads = { _ in throw YoError.Network }
check(await outbox.sendOnce(photo("k2"), to: "a", from: client, accounts: accounts, id: one, at: .now) == .says("waitingToSend"), "waits")
try note.write(to: noted)
try Data("k".utf8).write(to: folder.appending(path: "\(one.uuidString).sealed"))
Makings.shared.clear(wiping: false)
try note.write(to: noted)
try Data("k".utf8).write(to: folder.appending(path: "\(one.uuidString).sealed"))
(client.asked, client.uploads, bar) = ([], { _ in }, [])
outbox = line()
try? await Task.sleep(for: .milliseconds(100))
check(Makings.shared.items.isEmpty && !FileManager.default.fileExists(atPath: noted.path), "the outbox has it")
outbox.flush(accounts: accounts)
await until("only that") { client.asked == ["k2"] && outbox.waiting == 0 }
// Its group left, or signed out: the note goes with the rest.
await Makings.shared.begin(UUID(), owner: "me", to: "g", kind: .photo, source: .data(Data("g".utf8)), created: .now)
outbox.drop(to: ["g"])
check(outbox.unsentCount == 0, "the group's")
await Makings.shared.begin(UUID(), owner: "me", to: "a", kind: .photo, source: .data(Data("s".utf8)), created: .now)
outbox.clear(wiping: true)
check(outbox.unsentCount == 0 && !FileManager.default.fileExists(atPath: noted.path), "signed out")
outbox = line()
try? await Task.sleep(for: .milliseconds(100))
(Problems.shared.told, bar) = ([], [])

// "Yo Not Sent Yet": planned as Yo is left while a photo waits, also half way up; gone before its Yo is asked for; planned
// again after a clear failure, not once an answer was lost, nor for what waits for their new key.
nonisolated(unsafe) var planned = false, plans = 0
let notice = NotSentYet.shared
notice.system = .init(plan: { _ in (planned, plans) = (true, plans + 1) }, planned: { planned }, remove: { planned = false })
notice.waiting = [{ outbox.unsentHere }]
notice.back()
client.uploads = { _ in throw YoError.Network }
check(await camera("t", outbox) == .says("waitingToSend"), "no connection")
notice.left()
await until("planned") { planned }
nonisolated(unsafe) var during: [Bool] = []
(client.uploads, client.sends) = ({ _ in during.append(planned) }, { _ in during.append(planned); throw YoError.Network })
outbox.connected()
await until("planned again") { plans == 2 && planned }
check(during == [true, false], "an upload is no Yo, and none as its Yo is asked for: \(during)")
client.sends = { _ in HubTransport.lost += 1; throw YoError.Network }
let asked = client.asked.count
outbox.connected()
await until("tried") { client.asked.count > asked }
try? await Task.sleep(for: .milliseconds(200))
check(!planned && plans == 2, "a lost answer: nobody knows")
client.sends = { _ in }
outbox.connected()
await until("went") { outbox.waiting == 0 }
client.sends = { _ in throw YoError.Unconfirmed }
check(await camera("u", outbox) == .says("confirmNewKey"), "their new key")
try? await Task.sleep(for: .milliseconds(200))
check(!planned, "opening Yo does not send that")

// Three photos for eight friends on a slow line (the owner's, RC3): each Yo goes as its own upload is done.
final class Line: @unchecked Sendable {
  private let lock = NSLock()
  private var held: Set<String> = [], away: Set<String> = [], up = 0, yos: [String: Int] = [:]
  private(set) var uploads: [String] = [], got: [String: [String]] = [:], mostUp = 0, mostYos = 0, twoToOne = false
  func hold(_ what: String...) { lock.withLock { held.formUnion(what) } }
  /// All of it has left the phone; only its answer is still to come.
  func off(_ what: String) { lock.withLock { _ = away.insert(what) } }
  func free(_ what: String...) { lock.withLock { held.subtract(what) } }
  func photos(_ friend: String) -> [String] { lock.withLock { got[friend] ?? [] } }
  private func wait(_ what: String) { while lock.withLock({ held.contains(what) }) { usleep(2000) } }
  private func name(_ id: String) -> String { String(id.prefix { $0 != "@" }) }
  func upload(_ id: String) {
    lock.withLock { (up, uploads) = (up + 1, uploads + [id]); mostUp = max(mostUp, up) }
    while lock.withLock({ held.contains(name(id)) }) {
      if lock.withLock({ away.contains(name(id)) }) { UploadSent.current?() }
      usleep(2000)
    }
    lock.withLock { up -= 1 }
  }
  func yo(_ to: String, _ id: String) {
    lock.withLock {
      yos[to, default: 0] += 1
      if yos[to]! > 1 { twoToOne = true }
      mostYos = max(mostYos, yos.values.reduce(0, +))
    }
    usleep(3000)
    wait("yo " + to)
    lock.withLock { yos[to]! -= 1; got[to, default: []].append(name(id)) }
  }
}
NotSentYet.shared.back()
@MainActor func anew(_ slow: String...) async -> Line {
  outbox.clear(wiping: true)
  try? FileManager.default.removeItem(at: index)
  outbox = line()
  try? await Task.sleep(for: .milliseconds(100))
  let on = Line()
  for one in slow { on.hold(one) }
  (client.shares, client.uploads, client.yo, bar, Problems.shared.told) = ([:], { on.upload($0) }, { on.yo($0, $1) }, [], [])
  return on
}
@MainActor func pick(_ photos: [String], _ friend: String, _ n: Int = 0) async {
  for one in photos {
    let kept = await outbox.send(photo("\(one)@\(friend)\(n)"), to: friend, from: client, accounts: accounts, share: one)
    check(kept, "in line")
  }
}
let friends = (1...8).map { "f\($0)" }
var on = await anew("p3")
for friend in friends { await pick(["p1", "p2", "p3"], friend) }
await until("the first two are with everyone while the third goes up") { friends.allSatisfy { on.photos($0) == ["p1", "p2"] } }
check(on.uploads.count == 3 && outbox.waiting == 8, "each once: \(on.uploads)")
// Meanwhile another photo to someone else: it does not wait for the third either.
await pick(["q"], "f9")
await until("beside it") { on.photos("f9") == ["q"] }
on.free("p3")
await until("all") { outbox.waiting == 0 }
check(friends.allSatisfy { on.photos($0) == ["p1", "p2", "p3"] } && on.uploads.count == 4, "once, in order: \(on.got) \(on.uploads)")
check(on.mostUp <= 4 && !on.twoToOne && (2...3).contains(on.mostYos), "\(on.mostUp) uploads, \(on.mostYos) Yos, two to one \(on.twoToOne)")

// Friends waiting for one slow pick take no place from other photos: more of those than places.
on = await anew("s")
for friend in friends.prefix(4) { await pick(["s"], friend) }
for friend in friends.suffix(3) { await pick(["for \(friend)"], friend) }
await until("the others go") { friends.suffix(3).allSatisfy { on.photos($0).count == 1 } }
check(on.uploads.filter { $0.hasPrefix("s") }.count == 1 && on.photos("f1").isEmpty, "\(on.uploads)")
// The next to a friend whose first is on its way up could not go before it: it takes nothing from its line.
await pick(["t"], "f1")
try? await Task.sleep(for: .milliseconds(60))
check(!on.uploads.contains { $0.hasPrefix("t") }, "beside the one before it: \(on.uploads)")
on.free("s")
await until("all") { outbox.waiting == 0 }
check(on.photos("f1") == ["s", "t"], "\(on.got)")

// Three to one friend over a fast line with a long way: the next goes up as the one before has left the phone, not only
// once its answer is here; at most three at a time, and the Yos keep their order.
on = await anew("a", "b", "c", "d")
await pick(["a", "b", "c", "d"], "f1")
await pick(["a", "b"], "f2")
await until("the first alone") { on.uploads == ["a@f10"] }
try? await Task.sleep(for: .milliseconds(60))
check(on.uploads == ["a@f10"], "on a weak line it has all of it: \(on.uploads)")
on.off("a")
await until("the second beside its answer") { on.uploads == ["a@f10", "b@f10"] }
on.off("b")
await until("the third") { on.uploads.count == 3 }
on.off("c")
try? await Task.sleep(for: .milliseconds(60))
check(on.uploads == ["a@f10", "b@f10", "c@f10"] && on.mostUp == 3, "no more than three at a time: \(on.uploads)")
on.free("b", "c")
await until("the fourth has room") { on.uploads.last == "d@f10" }
try? await Task.sleep(for: .milliseconds(60))
check(on.photos("f1").isEmpty && on.photos("f2").isEmpty, "none before the first: \(on.got)")
on.free("a", "d")
await until("all") { outbox.waiting == 0 }
check(on.photos("f1") == ["a", "b", "c", "d"] && on.photos("f2") == ["a", "b"] && on.uploads.count == 4, "\(on.got) \(on.uploads)")

// One friend's Yo has no answer yet, another's key changed: the others go on; confirmed, theirs goes too, in order.
on = await anew("yo f1")
confirmed = false
client.yo = { @Sendable [on] to, id in if to == "f2", !confirmed { throw YoError.Unconfirmed }; on.yo(to, id) }
for friend in friends { await pick(["p1", "p2"], friend) }
await until("the others") { friends.dropFirst(2).allSatisfy { on.photos($0) == ["p1", "p2"] } }
check(on.photos("f1").isEmpty && on.photos("f2").isEmpty && outbox.waiting == 4 && bar.contains("confirmNewKey"), "\(on.got) \(bar)")
on.free("yo f1")
confirmed = true
outbox.retryNow()
await until("all") { outbox.waiting == 0 }
check(on.photos("f1") == ["p1", "p2"] && on.photos("f2") == ["p1", "p2"], "\(on.got)")

// The same photo twice to one friend is two Yos, the second an upload of its own.
on = await anew()
await pick(["p1"], "f1")
await pick(["p1"], "f1", 1)
await until("both") { outbox.waiting == 0 }
check(on.photos("f1") == ["p1", "p1"] && on.uploads == ["p1@f10", "p1@f11"], "\(on.got) \(on.uploads)")

// Yo ends between an upload and its Yo: the next start sends that Yo, naming the same upload, and uploads nothing again.
on = await anew("yo f1", "yo f2")
nonisolated(unsafe) var named: [String] = []
let naming = NSLock()
client.yo = { @Sendable [on] to, id in naming.withLock { named.append("\(to) \(id)") }; on.yo(to, id) }
await pick(["p1"], "f1")
await pick(["p1"], "f2")
await until("their Yos are asked for") { named.count == 2 }
let (ended, before) = (outbox, on)
outbox = line()
try? await Task.sleep(for: .milliseconds(100))
on = Line()
(client.uploads, client.yo) = ({ @Sendable [on] in on.upload($0) }, { @Sendable [on] to, id in naming.withLock { named.append("\(to) \(id)") }; on.yo(to, id) })
outbox.flush(accounts: accounts)
await until("sent by the next") { outbox.waiting == 0 }
check(on.uploads.isEmpty && named.count == 4 && Set(named) == ["f1 p1@f10", "f2 p1@f10"], "the core knows them by that: \(named)")
before.free("yo f1", "yo f2")
await until("the old process is over") { ended.waiting == 0 }

// Signed out with an upload that hangs: the next account's goes at once, and nothing of the first ever does.
on = await anew("old")
await pick(["old"], "f1")
await until("on its way") { on.uploads.count == 1 }
(begun, open) = (0, 0)
SendTime.shared.system = .init(begin: { _ in (begun, open) = (begun + 1, open + 1); return begun }, end: { _ in open -= 1 }, left: { 30 })
SendTime.shared.left()
check(open == 1, "goes on once Yo is left")
outbox.clear(wiping: true)
await until("the background time is given back") { open == 0 }
SendTime.shared.system = nil
SendTime.shared.back()
await pick(["new"], "f2")
await until("the new account's") { on.photos("f2") == ["new"] && outbox.waiting == 0 }
on.free("old")
try? await Task.sleep(for: .milliseconds(100))
check(on.photos("f1").isEmpty && outbox.waiting == 0, "\(on.got)")

// This build too old, said to one Yo while another is on its way: that one goes once, whatever comes meanwhile.
on = await anew("yo f1")
nonisolated(unsafe) var tooOld = true
client.yo = { @Sendable [on] to, id in if to == "f2", tooOld { throw YoError.Refused(status: 426) }; on.yo(to, id) }
await pick(["p1"], "f1")
await pick(["p1"], "f2")
await until("up") { on.uploads.count == 1 }
try? await Task.sleep(for: .milliseconds(100))
for _ in 0..<5 {
  outbox.connected()
  outbox.flush(accounts: accounts)
  try? await Task.sleep(for: .milliseconds(10))
}
// A tap before that one ended is not lost: another flush begins then.
tooOld = false
outbox.retryNow()
on.free("yo f1")
await until("both") { outbox.waiting == 0 }
check(on.photos("f1") == ["p1"] && on.photos("f2") == ["p1"], "once: \(on.got)")
print("media-outbox: ok")
SWIFT
{ echo 'import Foundation'; sed -n '/^enum UploadSent/,/^}/p' "$app/Shared/CoreThreads.swift"; } > "$tmp/sent.swift"
swiftc -module-cache-path "$tmp/modules" -swift-version 6 -I "$tmp" -L "$tmp" -lYoCore \
  "$app/Shared/Waits.swift" "$app/Shared/Backoff.swift" "$tmp/sent.swift" "$app/App/NotSentYet.swift" "$app/App/SendTime.swift" "$app/Media/Makings.swift" "$tmp/outbox.swift" "$tmp/stubs.swift" "$tmp/main.swift" -o "$tmp/check"
LD_LIBRARY_PATH="$tmp${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" "$tmp/check"
