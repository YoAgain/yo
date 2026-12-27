#!/usr/bin/env bash
# What was tapped to go and is not made yet as iOS ends Yo (Makings.swift, SealedCopy.swift) on Linux: the next start makes
# it again and gives it to the outbox once, under its id; what does not go is said; a full phone says so at once and the
# recording stays; undone, signed out: nothing of it stays, and nothing readable while it is there. The cipher is a
# stand-in where swift-crypto is not at hand (SWIFT_CRYPTO: the folder of its Crypto.swiftmodule and library).
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
app="$here/../YoApp/Sources/YoApp"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cat > "$tmp/Crypto.swift" <<'SWIFT'
import Foundation
// Not a cipher: every byte changed by key, nonce and place, and a tag over all of them.
public struct SymmetricKeySize: Sendable { public static let bits256 = SymmetricKeySize() }
public struct SymmetricKey: Sendable {
  let bytes: Data
  public init(size: SymmetricKeySize) { bytes = Data((0..<32).map { _ in UInt8.random(in: 0...255) }) }
  public init(data: Data) { bytes = Data(data) }
  public func withUnsafeBytes<R>(_ body: (UnsafeRawBufferPointer) throws -> R) rethrows -> R { try bytes.withUnsafeBytes(body) }
}
public enum ChaChaPoly {
  public struct Nonce: Sendable {
    let bytes: Data
    public init(data: Data) throws { bytes = Data(data) }
  }
  public struct SealedBox {
    public let nonce: Nonce, ciphertext: Data, tag: Data
    public init(nonce: Nonce, ciphertext: Data, tag: Data) throws { (self.nonce, self.ciphertext, self.tag) = (nonce, Data(ciphertext), Data(tag)) }
  }
  private static func mix(_ data: Data, _ key: SymmetricKey, _ nonce: Nonce) -> Data {
    let pad = [UInt8](key.bytes), salt = [UInt8](nonce.bytes)
    var out = [UInt8](data)
    for i in out.indices { out[i] ^= pad[i & 31] &+ salt[i % 12] &+ UInt8(truncatingIfNeeded: i >> 5) | 1 }
    return Data(out)
  }
  private static func sum(_ data: Data, _ key: SymmetricKey, _ nonce: Nonce) -> Data {
    var hash: UInt64 = 0xcbf2_9ce4_8422_2325
    for part in [key.bytes, nonce.bytes, data] { for byte in [UInt8](part) { hash = (hash ^ UInt64(byte)) &* 0x100_0000_01b3 } }
    return withUnsafeBytes(of: hash) { Data($0) + Data($0) }
  }
  public static func seal(_ data: Data, using key: SymmetricKey, nonce: Nonce) throws -> SealedBox {
    let made = mix(data, key, nonce)
    return try SealedBox(nonce: nonce, ciphertext: made, tag: sum(made, key, nonce))
  }
  public static func open(_ box: SealedBox, using key: SymmetricKey) throws -> Data {
    guard sum(box.ciphertext, key, box.nonce) == box.tag else { throw CocoaError(.fileReadCorruptFile) }
    return mix(box.ciphertext, key, box.nonce)
  }
}
SWIFT
if [ -n "${SWIFT_CRYPTO:-}" ]; then
  crypto=(-I "$SWIFT_CRYPTO" -L "$SWIFT_CRYPTO" ${SWIFT_CRYPTO_LINK:-})
else
  swiftc -module-cache-path "$tmp/modules" -swift-version 6 -emit-library -emit-module -module-name Crypto "$tmp/Crypto.swift" -o "$tmp/libCrypto.so"
  crypto=(-I "$tmp" -L "$tmp" -lCrypto)
fi
cat > "$tmp/stubs.swift" <<'SWIFT'
import Foundation

struct MediaFile: Sendable {
  enum Kind: String, Codable { case photo, video }
  let kind: Kind, data: Data
}
let folder = FileManager.default.temporaryDirectory.appendingPathComponent("makings-\(UUID().uuidString)")
enum MediaStorage {
  nonisolated(unsafe) static var isFull = false, said = 0, waits = false, little = false
  static func crowded(_ some: Bool) { waits = some }
  static var isRoomy: Bool { !waits || !little }
  static var kept: [FileAttributeKey: Any] { [:] }
  static func directory(_ name: String) -> URL {
    let dir = folder.appendingPathComponent(name)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
  }
  static func full(after _: (any Error)?) -> Bool {
    if isFull { said += 1 }
    return isFull
  }
  static func quarantine(_ url: URL) -> Bool { (try? FileManager.default.removeItem(at: url)) != nil }
}
enum ManifestSeal {
  enum Opened { case json(Data, legacy: Bool), notNow, unreadable }
  nonisolated(unsafe) static var locked = false, read = false
  static func ready() async { read = true }
  static func seal(_ json: Data) -> Data? { read ? Data(json.reversed()) : nil }
  static func open(_ data: Data, of: URL) -> Opened { locked ? .notNow : .json(Data(data.reversed()), legacy: false) }
  static func write(_ data: Data, to file: URL) -> Bool { !MediaStorage.isFull && (try? data.write(to: file, options: .atomic)) != nil }
}
@MainActor final class NotSentYet {
  static let shared = NotSentYet()
  func changed() {}
}
SWIFT
cat > "$tmp/main.swift" <<'SWIFT'
import Foundation

func check(_ ok: Bool, _ what: String, line: Int = #line) {
  guard ok else { print("FAILED line \(line): \(what)"); exit(1) }
}
let files = FileManager.default
let dir = folder.appendingPathComponent("Making")
func names() -> [String] { ((try? files.contentsOfDirectory(atPath: dir.path)) ?? []).sorted() }
/// Longer than two pieces of a copy.
let film = Data((0..<2_500_000).map { UInt8(truncatingIfNeeded: $0 &* 31 >> 3) })
func recording(_ bytes: Data = film) -> URL {
  try? files.createDirectory(at: folder, withIntermediateDirectories: true)
  let url = folder.appendingPathComponent("\(UUID().uuidString).mov")
  try! bytes.write(to: url)
  return url
}
/// What the outbox got, and what was made of what.
var queued: [UUID] = [], made: [Data] = []
@MainActor func resume(
  _ makings: Makings, front: Bool = true, converts: Bool = true, takes: Bool = true, owner: String = "me"
) async -> [Bool] {
  await makings.resume(owner: owner, front: { front }, convert: { url, kind in
    made.append((try? Data(contentsOf: url)) ?? Data())
    try? await Task.sleep(for: .milliseconds(20))
    return converts ? MediaFile(kind: kind, data: Data([1])) : nil
  }, queue: { _, item in
    guard takes else { return false }
    // As `MediaOutbox.send`: on the disk, then struck off here.
    queued.append(item.id)
    makings.strike([item.id])
    return true
  })
}
@MainActor func begin(_ makings: Makings, _ source: Makings.Source, to: String = "a", kind: MediaFile.Kind = .video) async -> UUID {
  let id = UUID()
  await makings.begin(id, owner: "me", to: to, kind: kind, source: source, created: .now)
  return id
}
@MainActor func fresh() -> Makings {
  try? files.removeItem(at: folder)
  (queued, made, MediaStorage.isFull, MediaStorage.said) = ([], [], false, 0)
  return Makings()
}
defer { try? files.removeItem(at: folder) }

// Made and taken by the outbox: note, copy and recording go. Until then all three are there.
var makings = fresh()
var taken = recording()
var id = await begin(makings, .file(taken))
check(names() == ["\(id.uuidString).sealed", "making.json"] && files.fileExists(atPath: taken.path), "noted: \(names())")
check(makings.unsent == [id.uuidString], "counted as not sent")
let copy = try Data(contentsOf: dir.appendingPathComponent("\(id.uuidString).sealed"))
check(copy.count == film.count + 3 * 16 && copy.range(of: film[1_000..<1_032]) == nil, "encrypted")
makings.strike([id])
check(names().isEmpty && !files.fileExists(atPath: taken.path) && makings.unsent.isEmpty, "nothing stays: \(names())")

// Yo ended while it was made: the next start makes it of its copy, once, under its id; the one after that finds nothing.
makings = fresh()
taken = recording()
id = await begin(makings, .file(taken))
try files.removeItem(at: taken)  // the next start clears it away
makings = Makings()
async let one = resume(makings)
async let two = resume(makings)
let both = await (one, two)
check(both.0.isEmpty && both.1.isEmpty && queued == [id] && made == [film], "once: \(queued) \(made.map(\.count))")
_ = await resume(Makings())
check(queued == [id] && names().isEmpty, "nothing left: \(names())")

// Ended after the outbox had it, before it was struck off: the outbox's, not made again. And the other way round: its
// copy gone, its note still there.
makings = fresh()
id = await begin(makings, .file(recording()))
makings = Makings()
check(makings.taken([id]) && names().isEmpty, "the outbox has it")
id = await begin(makings, .file(recording()))
try files.removeItem(at: dir.appendingPathComponent("\(id.uuidString).sealed"))
let none = await resume(Makings())
check(none.isEmpty && queued.isEmpty, "over: \(queued)")

// A photo, from memory. Several, in the order taken; another account's stays.
makings = fresh()
let photo = await begin(makings, .data(Data("photo".utf8)), kind: .photo)
let second = await begin(makings, .file(recording()))
makings = Makings()
_ = await resume(makings, owner: "other")
check(queued.isEmpty && makings.unsent.count == 2, "not this account's")
_ = await resume(makings)
check(queued == [photo, second] && made.first == Data("photo".utf8), "in order")

// It cannot be made: with Yo in front it is said, and over. Behind it stays; after some starts it is said.
makings = fresh()
_ = await begin(makings, .file(recording()))
let failed = await resume(Makings(), converts: false)
check(failed == [true] && names().isEmpty, "said: \(failed)")
makings = fresh()
id = await begin(makings, .file(recording()))
check(makings.failed(id, front: false) && makings.unsent == [id.uuidString], "behind: it stays")
_ = await resume(makings, front: false)
check(queued.isEmpty, "nothing behind")
_ = await resume(makings)
check(queued == [id], "in front again: it goes")
id = await begin(makings, .file(recording()))
let index = dir.appendingPathComponent("making.json")
var said: [Bool] = []
for _ in 0...Makings.most {
  // Each ends in the middle: as it is on the disk then.
  let start = Makings()
  let during = Task { await start.resume(owner: "me", front: { true }, convert: { _, _ in nil }, queue: { _, _ in false }) }
  let before = try Data(contentsOf: index)
  var items = try JSONSerialization.jsonObject(with: Data(before.reversed())) as! [[String: Any]]
  let copyThere = dir.appendingPathComponent("\(id.uuidString).sealed"), kept = try Data(contentsOf: copyThere)
  said = await during.value
  items[0]["tries"] = (items[0]["tries"] as! Int) + 1
  try Data(JSONSerialization.data(withJSONObject: items).reversed()).write(to: index)
  try kept.write(to: copyThere)
}
made = []
said = await resume(Makings())
check(said == [true] && made.isEmpty && names().isEmpty, "not for ever: \(said) \(made.count) \(names())")

// Its copy was not finished: said, never dropped without a word.
makings = fresh()
_ = await begin(makings, .file(folder.appendingPathComponent("not there.mov")))
said = await resume(Makings())
check(said == [true] && queued.isEmpty && names().isEmpty, "said: \(said)")

// The phone is full as it is noted: said at once, the recording stays; once there is room it goes, of the recording.
makings = fresh()
taken = recording()
MediaStorage.isFull = true
id = await begin(makings, .file(taken))
check(MediaStorage.said > 0 && files.fileExists(atPath: taken.path), "said at once, and there")
check(makings.failed(id, front: true) && files.fileExists(atPath: taken.path), "kept while there is no room")
check(makings.unsent == [id.uuidString], "counted")
said = await resume(makings, takes: false)
check(said.isEmpty && files.fileExists(atPath: taken.path), "still none: \(said)")
check(MediaStorage.waits, "waits for room")
// Only a little is free: not made again and again for nothing.
(MediaStorage.isFull, MediaStorage.little, made) = (false, true, [])
_ = await resume(makings)
check(made.isEmpty && makings.unsent == [id.uuidString], "a little room is none")
MediaStorage.little = false
_ = await resume(makings)
check(!MediaStorage.waits, "waits no more")
check(queued == [id] && made.last == film && !files.fileExists(atPath: taken.path) && names().isEmpty, "went: \(names())")

// Undone, its group left, signed out, also while its copy is written: nothing of it stays or comes back.
makings = fresh()
for way in 0..<4 {
  taken = recording()
  id = UUID()
  let noting = Task { [id, taken] in await makings.begin(id, owner: "me", to: "g", kind: .video, source: .file(taken), created: .now) }
  if way < 3 { await noting.value } else { while names().isEmpty { await Task.yield() } }
  switch way {
  case 0: makings.strike([id])
  case 1: makings.drop(to: ["g"])
  default: makings.clear(wiping: true)
  }
  await noting.value
  check(names().isEmpty && !files.fileExists(atPath: taken.path), "way \(way): \(names())")
  _ = await resume(Makings())
  check(queued.isEmpty, "way \(way): \(queued)")
}

// Before the first unlock nothing is read, and nothing written over.
makings = fresh()
id = await begin(makings, .file(recording()))
ManifestSeal.locked = true
let early = Makings()
check(!early.taken([]) && early.unsent.isEmpty, "not now")
ManifestSeal.locked = false
check(early.taken([]) && early.unsent == [id.uuidString], "after it")

// A copy cut short or changed never passes for whole.
let (sealed, plain, key) = (folder.appendingPathComponent("x"), folder.appendingPathComponent("y"), SealedCopy.key())
for size in [0, 1, 1 << 20, (1 << 20) + 1, film.count] {
  _ = files.createFile(atPath: sealed.path, contents: nil)
  try SealedCopy.write(.data(film.prefix(size)), to: sealed, key: key)
  try SealedCopy.read(sealed, to: plain, key: key)
  check(try Data(contentsOf: plain) == film.prefix(size), "\(size) bytes")
}
let whole = try Data(contentsOf: sealed)
var changed = whole
changed[5] ^= 1
for bytes in [whole.prefix((1 << 20) + 16), whole.dropLast(), changed, Data()] {
  try bytes.write(to: sealed)
  check((try? SealedCopy.read(sealed, to: plain, key: key)) == nil, "\(bytes.count) bytes pass")
}
print("makings: ok")
SWIFT
swiftc -module-cache-path "$tmp/modules" -swift-version 6 "${crypto[@]}" "$app/Media/Makings.swift" "$app/Media/SealedCopy.swift" \
  "$tmp/stubs.swift" "$tmp/main.swift" -o "$tmp/check"
LD_LIBRARY_PATH="$tmp${SWIFT_CRYPTO:+:$SWIFT_CRYPTO}${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" "$tmp/check"
