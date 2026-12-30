// Photos and videos (spec 3.2, 4.3): sealed by the core, kept in an outbox until the hub has the blob, only then their
// Yo goes. What arrives is fetched at once, kept until seen once, then deleted.
import AVFoundation
import CryptoKit
import Foundation
import ImageIO
import Observation
import Synchronization
import UIKit
import UniformTypeIdentifiers
import YoCore

/// Never in the backup: a photo seen once must not live on there.
enum MediaStorage {
  static func directory(_ name: String) -> URL {
    var dir = URL.applicationSupportDirectory.appending(path: name, directoryHint: .isDirectory)
    Diagnostics.attempt({ try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) })
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    Diagnostics.attempt({ try dir.setResourceValues(values) })
    return dir
  }

  /// A damaged manifest is moved aside, never read as empty and written over; what it named stays on disk. False
  /// when it could not be moved: then nothing is read or written over it.
  static func quarantine(_ url: URL) -> Bool {
    let aside = url.deletingLastPathComponent().appending(
      path: url.lastPathComponent + ".unreadable-\(Int(Date.now.timeIntervalSince1970))")
    guard (Diagnostics.attempt({ try FileManager.default.moveItem(at: url, to: aside) })) != nil else { return false }
    Perf.mark("media manifest unreadable: \(url.lastPathComponent) kept as \(aside.lastPathComponent)")
    return true
  }

  static func isQuarantined(_ name: String) -> Bool { name.contains(".unreadable-") }

  private static let storageFull = Mutex(StorageFullGate())
  /// A write found no room (a photo or video here, a received Yo in `Inbox.listen`): said until there is.
  static func noRoom() {
    if storageFull.withLock({ $0.failed() }) { Task { @MainActor in Problems.shared.report(.storageFull) } }
  }
  /// Whether the core could not read or save for want of room. SQLite does not always say that it was the room
  /// (`Io/4618`): its folder is asked, unless the hint shows already.
  static func isFull(for error: any Error) async -> Bool {
    guard let error = error as? YoError, storageInTheWay(error: error) else { return false }
    if productProblemOf(error: error) == .storageFull || storageFull.withLock({ $0.told }) { return true }
    return await Task.detached { StorageFullGate.noRoom(in: folder) }.value
  }
  static func noRoom(for error: any Error) async {
    if await isFull(for: error) { noRoom() }
  }
  static func hasRoom() {
    // One small write may still fit on a full phone.
    guard storageFull.withLock({ $0.told }), !StorageFullGate.noRoom(in: folder) else { return }
    guard isRoomy else {
      if storageFull.withLock({ $0.little() }) { Task { @MainActor in again() } }
      return
    }
    guard storageFull.withLock({ $0.written() }) else { return }
    Task { @MainActor in
      Problems.shared.resolve(.storageFull)
      again()
    }
  }
  /// Photos or videos found no room (`Makings`): not made again and again while only a little is free.
  static func crowded(_ waits: Bool) { crowd.withLock { $0 = waits } }
  private static let crowd = Mutex(false)
  static var isRoomy: Bool {
    guard crowd.withLock({ $0 }) else { return true }
    let free = (try? FileManager.default.attributesOfFileSystem(forPath: folder.path))?[.systemFreeSize] as? Int64
    return free.map { $0 >= 3 * Int64(MediaFile.largestVideo) } ?? true
  }
  private static var folder: URL { SharedStateFile.container ?? StateFile.folder }

  /// What goes on by itself once there is room again (`Inbox.listen`).
  @MainActor static var again: () -> Void = {}
  @MainActor private static var looking: Task<Void, Never>?
  /// The hint shows: it stays while there is no room, and what waited for that goes by itself then, with no write of its
  /// own to begin it.
  @MainActor static func look() {
    _ = storageFull.withLock { $0.failed() }
    guard looking == nil else { return }
    looking = Task {
      while storageFull.withLock({ $0.told }) {
        try? await Task.sleep(for: .seconds(5))
        await Task.detached(priority: .utility) { hasRoom() }.value
      }
      looking = nil
    }
  }

  /// How a file here is kept that Yo must read before the phone is unlocked again.
  static var kept: [FileAttributeKey: Any] { [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication] }

  /// Whether a write failed for want of room (`error`, where there is one to ask): then said, once.
  static func full(after error: (any Error)?) -> Bool {
    guard error.map(StorageFullGate.isFull) == true || StorageFullGate.noRoom(in: folder) else { return false }
    noRoom()
    return true
  }

  /// Photos and videos a Yo that was ended left in the temporary folder, unencrypted: looked for before this one writes any.
  static func sweepTemporary() {
    let dir = FileManager.default.temporaryDirectory
    let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
    let old = names.filter { UUID(uuidString: String($0.prefix { $0 != "." })) != nil }.map { dir.appending(path: $0) }
    guard !old.isEmpty else { return }
    Task.detached(priority: .utility) { for file in old { try? FileManager.default.removeItem(at: file) } }
  }

  static func write(_ data: Data, to url: URL, _ protection: Data.WritingOptions) async -> Bool {
    await Task.detached(priority: .utility) {
      do {
        try data.write(to: url, options: [.atomic, protection])
        hasRoom()
        return true
      } catch where StorageFullGate.isFull(error) {
        // The phone's storage full: its state, counted only. Said once ("iPhone Storage Full"), instead of a banner
        // that names no cause; gone when a write goes through again.
        CountedErrors.record(domain: (error as NSError).domain, place: "Media.swift write",
          code: String((error as NSError).code), expected: true)
        noRoom()
        return false
      } catch let error as NSError
        where error.domain == NSCocoaErrorDomain && error.code == NSFileWriteNoPermissionError
        && protection.contains(.completeFileProtection)
      {
        // The phone locked while it came: a file under complete protection waits for the unlock (the caller keeps
        // the data and writes it again). Counted, not a problem.
        CountedErrors.record(domain: error.domain, place: "Media.swift write", code: String(error.code), expected: true)
        return false
      } catch {
        Diagnostics.record(error)
        return false
      }
    }.value
  }

  static func clearAll() async {
    await ReceivedMedia.shared.forgetAll()
    ReceivedMedia.drainWrites()
    for name in ["Outbox", "Making", "Received", "Undelivered"] {
      try? FileManager.default.removeItem(at: URL.applicationSupportDirectory.appending(path: name))
    }
    Prefetch.clear()
    ManifestSeal.forget()
  }
}

/// The manifests hold media keys, so they are sealed (spec 3): ChaCha20-Poly1305 under HKDF-SHA256("yo media
/// manifest v1") of the state key. On disk: "YOM1" || nonce || ciphertext || tag. Older plain JSON is read once and
/// written again sealed.
enum ManifestSeal {
  private static let magic = Data("YOM1".utf8)
  private static let cache = Mutex<(key: SymmetricKey?, generation: Int)>((nil, 0))
  private static let reader = NSLock()

  enum Opened {
    /// `legacy`: plain JSON, to be written again sealed.
    case json(Data, legacy: Bool)
    /// The keychain does not answer before the first unlock: read later.
    case notNow
    /// Damaged, or sealed under a key that is gone.
    case unreadable
  }

  /// Throws while the keychain is locked; nil when there is no account.
  fileprivate static func key() throws -> SymmetricKey? {
    if let cached = cache.withLock({ $0.key }) { return cached }
    // Cache reads never wait behind securityd. Only worker threads take the reader lock.
    guard !Thread.isMainThread else {
      Task.detached(priority: .utility) { _ = try? key() }
      throw SharedAccess.unavailable
    }
    reader.lock()
    defer { reader.unlock() }
    if let cached = cache.withLock({ $0.key }) { return cached }
    let generation = cache.withLock { $0.generation }
    return try Perf.timed("media.manifest.key") {
      // The group's key only, where there is a group (issue #20: one copy); a build without one, its own.
      let state = SharedStateFile.available ? try StateKey.shared() : try StateKey.load()
      guard let state else { return nil }
      let key = HKDF<SHA256>.deriveKey(
        inputKeyMaterial: SymmetricKey(data: state), info: Data("yo media manifest v1".utf8), outputByteCount: 32)
      return cache.withLock {
        guard $0.generation == generation else { return nil }
        $0.key = key
        return key
      }
    }
  }

  /// The main thread has the key from here on, if there is one now.
  static func ready() async { _ = try? await Hub.run { try key() } }

  /// Signed out: an in-flight keychain read cannot repopulate the old account's cache.
  static func forget() { cache.withLock { $0 = (nil, $0.generation + 1) } }

  /// Nil when there is no key now: the manifest is not written.
  static func seal(_ json: Data) -> Data? {
    guard let key = try? key() else { return nil }
    return seal(json, key: key)
  }

  static func seal(_ json: Data, key: SymmetricKey) -> Data? {
    Diagnostics.attempt({ try ChaChaPoly.seal(json, using: key) }).map { magic + $0.combined }
  }

  /// Writes a sealed manifest. Once a file was written sealed, a plain one there can only have been planted (it
  /// could name media keys of its choice) and is not taken; tracked per file.
  static func write(_ sealed: Data, to file: URL) -> Bool {
    guard Diagnostics.attempt({
      try sealed.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }) != nil else { return false }
    UserDefaults.standard.set(true, forKey: sealedKey(file))
    return true
  }

  private static func sealedKey(_ file: URL) -> String { "manifests.sealed." + file.lastPathComponent }

  static func open(_ data: Data, of file: URL) -> Opened {
    guard data.starts(with: magic) else {
      let plain = data.first == UInt8(ascii: "[") || data.first == UInt8(ascii: "{")
      let migrated = UserDefaults.standard.bool(forKey: sealedKey(file))
      return plain && !migrated ? .json(data, legacy: true) : .unreadable
    }
    let key: SymmetricKey?
    do { key = try Self.key() } catch { return .notNow }
    guard let key, let box = Diagnostics.attempt({ try ChaChaPoly.SealedBox(combined: data.dropFirst(magic.count)) }),
      let json = Diagnostics.attempt({ try ChaChaPoly.open(box, using: key) })
    else { return .unreadable }
    return .json(json, legacy: false)
  }
}

struct StoredMedia: Codable, Sendable {
  let id: Data
  let key: Data
  let sha256: Data
  let size: UInt32
  let width: UInt16
  let height: UInt16

  init(_ media: YoMedia) {
    (id, key, sha256, size, width, height) = (media.id, media.key, media.sha256, media.size, media.width, media.height)
  }

  var media: YoMedia { YoMedia(id: id, key: key, sha256: sha256, size: size, width: width, height: height) }
}

/// Outgoing media, kept on disk until the hub has the blob and the Yo is sent; none is given up, also not one from the
/// camera: a try that failed keeps it (across restarts too), the banner says why (`Problems`). "Not now" tries again by
/// itself, its bar says "Waiting to Send"; a refusal waits for the tap ("Not Sent · Tap to Retry", `unsentTo`). Uploads
/// run a few side by side without holding the core; the Yos to each friend go in the order taken, each once its upload and
/// those before it are done. A Yo resent after a crash goes once: the core knows its blob's id.
@MainActor @Observable
final class MediaOutbox {
  private struct Item: Codable {
    let id: UUID
    /// The sending account's user id: only that one sends it.
    let owner: String
    /// User id, or name before the first Yo.
    let to: String
    let kind: MediaFile.Kind
    var media: StoredMedia
    let durationMs: UInt32
    let created: Date
    /// What was picked, when it can go to several friends: the core uploads it once for all of them.
    var share: String?
    /// What its Yo names once uploaded, if not its own `media`: the upload it shares.
    var via: StoredMedia?
    var tries = 0
    var next = Date.distantPast
    var uploaded: Bool?
    /// Builds before this one held an item until its undo ended; one found after a restart is discarded.
    var held: Bool?
    /// Builds before this one dropped a camera photo after one failed try; it is kept now like any other.
    var singleAttempt: Bool?
    /// Refused for good once: waits for a tap (`retryNow`), never dropped.
    var failed: Bool?
    /// Refused, and not tried since the tap to an end: its bar says "Not Sent · Tap to Retry".
    var missed: Bool?
    /// Tries in a row the hub answered with an error of its own: after the last (`Backoff`) it waits for a tap.
    var busy: Int?
    /// Its last try met no connection: it goes as a network comes (`connected`).
    var offline: Bool?
  }

  private(set) var waiting = 0
  /// Recipients (user id, or name before the first Yo) with something that did not go at its last try.
  private(set) var unsentTo: Set<String> = []
  /// The core has this one for `to`, on its way or waiting: a later Yo than what nobody got.
  @ObservationIgnored var passedOn: (@MainActor (String) -> Void)?
  /// A photo or video that did not go at first went now (`to`, its kind): its bar tells it.
  @ObservationIgnored var wentLater: (@MainActor (String, MediaFile.Kind) -> Void)?
  /// A photo or video nobody waits for here (shared, or kept over a restart) waits: its bar says for what, once.
  @ObservationIgnored var waits: (@MainActor (String, String) -> Void)?
  /// Those in line that wait for the person to do something, told already, and for what (`ProductWait`).
  @ObservationIgnored private var waitsFor: [UUID: String] = [:]
  /// Those a start found waiting after a failed try: told when they went, though this run told nothing of them yet.
  @ObservationIgnored private var delayed: Set<UUID> = []
  /// Counts the networks that came (`connected`): a try begun before one and failed after it says nothing of it.
  @ObservationIgnored private var networks = 0
  /// A photo or video was dropped, its group (`to`) has nobody else in it.
  @ObservationIgnored var groupEmpty: (@MainActor (String) -> Void)?
  /// Events the core returned while sending go to the inbox; awaited before the next core call.
  @ObservationIgnored var received: (@MainActor ([YoEvent], [YoContact], YoClient) async -> Void)?
  /// Counts sign-outs.
  @ObservationIgnored private var generation = 0
  @ObservationIgnored private var items: [Item] = []
  @ObservationIgnored private var running: Run?
  /// `nextChange`: something changed since the last look, and who waits for it.
  @ObservationIgnored private var news = false
  @ObservationIgnored private var looking: CheckedContinuation<Void, Never>?
  /// Picks (`Item.share`) this process brought to the hub: the other friends' need no upload any more.
  @ObservationIgnored private var picksThere: Set<String> = []
  @ObservationIgnored private var oneShot: [UUID: CheckedContinuation<SendEnd, Never>] = [:]
  @ObservationIgnored private var wake: Task<Void, Never>?
  @ObservationIgnored private weak var accounts: AccountStore?
  /// Being sealed and written: a second send of the same id meanwhile adds nothing (one blob per id) and is not taken.
  @ObservationIgnored private var adding: Set<UUID> = []
  /// Gone from the line, their blobs deleted once the queue without them is on disk: never a queue on disk naming a
  /// blob that is gone (a crash or a failed write in between left one that could never upload).
  @ObservationIgnored private var unlinked: Set<UUID> = []

  private static var directory: URL { MediaStorage.directory("Outbox") }
  private static func blob(_ id: UUID) -> URL { directory.appending(path: "\(id.uuidString).blob") }
  private static var index: URL { directory.appending(path: "outbox.json") }

  /// A group's "LEO left" waits for it.
  func isWaiting(_ id: UUID) -> Bool { items.contains { $0.id == id } }

  /// Until the queue on disk was read nothing writes over it.
  @ObservationIgnored private var loaded = false

  init() {
    Task {
      _ = try? await Hub.run { try ManifestSeal.key() }
      load()
    }
  }

  /// False while it is there and does not read (before the first unlock): read as empty, the next save would drop
  /// what waits.
  @discardableResult
  private func load() -> Bool {
    if loaded { return true }
    var data: Data?
    if FileManager.default.fileExists(atPath: Self.index.path) {
      guard let read = try? Data(contentsOf: Self.index) else { return false }
      data = read
    }
    var read: [Item] = []
    var legacy = false
    var named = false  // the queue read whole: a blob it does not name is no item's
    if let data {
      var json: Data?
      switch ManifestSeal.open(data, of: Self.index) {
      case .notNow: return false
      case .unreadable: break
      case .json(let opened, let plain): (json, legacy) = (opened, plain)
      }
      if let decoded = json.flatMap({ try? JSONDecoder().decode([Item].self, from: $0) }) {
        read = decoded
        named = true
      } else {
        guard MediaStorage.quarantine(Self.index) else { return false }
      }
    }
    // Ended after this had it on the disk and before it was struck off there: not made a second time.
    guard Makings.shared.taken(read.filter { $0.held != true }.map(\.id)) else { return false }
    items = read.filter { $0.held != true }.map(Self.again)
    for at in items.indices where items[at].offline == true { items[at].next = .distantPast }
    delayed = Set(items.filter { $0.tries > 0 }.map(\.id))
    for gone in read where gone.held == true { try? FileManager.default.removeItem(at: Self.blob(gone.id)) }
    if named { Self.sweep(keeping: Set(items.map(\.id)).union(adding)) }
    loaded = true
    note()
    if legacy { save() }
    return true
  }

  /// Builds before this one said "Not Sent" for want of a network, and after their last try waited for a tap: it waits as
  /// any other now.
  private static func again(_ item: Item) -> Item {
    guard item.missed == true, item.failed != true || item.tries >= Backoff.uploadTries else { return item }
    var item = item
    (item.missed, item.failed, item.offline) = (nil, nil, true)
    item.tries = 1  // tried before: told when it went (`delayed`)
    return item
  }

  /// False when it did not write: it stays in memory, written with the next change.
  @discardableResult
  private func save() -> Bool {
    guard loaded else { return false }
    note()
    guard let json = try? JSONEncoder().encode(items), let data = ManifestSeal.seal(json),
      ManifestSeal.write(data, to: Self.index)
    else { return false }
    let gone = unlinked.subtracting(items.map(\.id))
    unlinked = []
    if !gone.isEmpty {
      let blobs = gone.map(Self.blob)
      Task.detached(priority: .utility) { for blob in blobs { try? FileManager.default.removeItem(at: blob) } }
    }
    return true
  }

  /// Blobs no item names: left by a crash after the queue was written without them, before they were deleted. One
  /// written since the queue was read belongs to a send under way and stays, as does any of the minute before: a file's
  /// time may be a little early (Linux). The next start takes those.
  private static func sweep(keeping: Set<UUID>) {
    let dir = directory
    let old = Date.now.addingTimeInterval(-60)
    Task.detached(priority: .utility) {
      let files = FileManager.default
      guard let names = try? files.contentsOfDirectory(atPath: dir.path) else { return }
      for name in names where name.hasSuffix(".blob") {
        guard let id = UUID(uuidString: String(name.dropLast(5))), !keeping.contains(id) else { continue }
        let blob = dir.appending(path: name)
        guard let written = (try? files.attributesOfItem(atPath: blob.path))?[.modificationDate] as? Date,
          written < old
        else { continue }
        try? files.removeItem(at: blob)
      }
    }
  }

  /// Those whose Yo is not on its way, for sure (`NotSentYet`): not uploaded yet, or failed since. Not what waits for the
  /// person or the friend to do something.
  var unsentHere: Set<String>? {
    guard loaded else { return nil }
    return Makings.shared.unsent.union(items.filter { item in
      NotSentYet.shared.isSure(item.id.uuidString, untried: item.uploaded != true) && !held.contains(item.id)
        && waitsFor[item.id].map { $0 == productText(text: .waitingToSend, lang: .english) } ?? true
    }.map(\.id.uuidString))
  }
  /// Their last try said that they wait for something else than a connection.
  @ObservationIgnored private var held: Set<UUID> = []

  /// What waits, and for whom something did not go.
  private func note() {
    NotSentYet.shared.changed()
    waiting = items.count
    let unsent = Set(items.filter { $0.missed == true }.map(\.to))
    if unsent != unsentTo { unsentTo = unsent }
  }

  /// From `client`, the account the gesture began in. True once blob and queue are on disk. An `id` already in line
  /// is not added again; `at` orders the Yos to each friend. `share` names what was picked, if it can go to several.
  func send(
    _ file: MediaFile, to friend: String, from client: YoClient?, accounts: AccountStore, id: UUID = UUID(),
    at: Date = .now, share: String? = nil
  ) async -> Bool {
    // Signed in just now, the main thread does not have the key yet: read first, or the first photo was "Not Sent".
    _ = try? await Hub.run { try ManifestSeal.key() }
    guard let client, client === accounts.client, load() else { return false }
    guard !items.contains(where: { $0.id == id }) else { return true }
    guard !adding.contains(id) else { return false }
    adding.insert(id)
    defer { adding.remove(id) }
    let width = UInt16(clamping: file.width)
    let height = UInt16(clamping: file.height)
    guard
      let (sealed, owner) = try? await Hub.run({
        (try sealMedia(plain: file.data, width: width, height: height), client.userId())
      })
    else { return false }
    let item = Item(
      id: id, owner: owner, to: friend, kind: file.kind, media: StoredMedia(sealed.media),
      durationMs: file.durationMs, created: at, share: share)
    let blob = Self.blob(item.id)
    guard await MediaStorage.write(sealed.ciphertext, to: blob, .completeFileProtectionUntilFirstUserAuthentication)
    else {
      try? FileManager.default.removeItem(at: blob)
      return false
    }
    guard client === accounts.client else {
      try? FileManager.default.removeItem(at: blob)
      return false
    }
    items.insert(item, at: items.firstIndex { $0.created > item.created } ?? items.endIndex)
    guard save() else {
      items.removeAll { $0.id == item.id }
      waiting = items.count
      try? FileManager.default.removeItem(at: blob)
      return false
    }
    Makings.shared.strike([id])
    flush(accounts: accounts)
    return true
  }

  /// Camera stacks enter only after undo ends. How its first try ended: one that did not go stays in line and goes
  /// later, or at a tap, never dropped.
  func sendOnce(
    _ file: MediaFile, to friend: String, from client: YoClient, accounts: AccountStore, id: UUID = UUID(), at: Date,
    share: String? = nil
  ) async -> SendEnd {
    guard !HubTransport.unsupported else { return .not }
    return await withCheckedContinuation { continuation in
      oneShot[id] = continuation
      Task {
        if !(await send(file, to: friend, from: client, accounts: accounts, id: id, at: at, share: share)) {
          oneShot.removeValue(forKey: id)?.resume(returning: .not)
        }
      }
    }
  }


  /// Photos and videos not with the core yet.
  var unsentCount: Int { load() ? items.count + Makings.shared.unsent.count : 0 }

  /// Signed out (the files went with MediaStorage.clearAll). `wiping`: they go with it after this, so the queue
  /// counts as read (empty) and is not read back from the disk before they went.
  func clear(wiping: Bool = false) {
    generation += 1
    Makings.shared.clear(wiping: wiping)
    let pending = oneShot.values
    oneShot = [:]
    for continuation in pending { continuation.resume(returning: .not) }
    items = []
    waitsFor = [:]
    delayed = []
    loaded = wiping
    waiting = 0
    unsentTo = []
    picksThere = []
    wake?.cancel()
    changed()
  }

  /// What waits for these recipients goes: groups this account is out of.
  func drop(to gone: Set<String>) {
    guard load() else { return }
    Makings.shared.drop(to: gone)
    let over = items.filter { gone.contains($0.to) }.map(\.id)
    guard !over.isEmpty else { return }
    items.removeAll { over.contains($0.id) }
    unlinked.formUnion(over)
    delayed.subtract(over)
    for id in over {
      waitsFor[id] = nil
      oneShot.removeValue(forKey: id)?.resume(returning: .not)
    }
    save()
  }

  /// What one `flush` has on its way.
  @MainActor private final class Run {
    /// Uploads, with what each was picked as.
    var uploads: [UUID: String?] = [:]
    /// Those of them that have left the phone: only their answer is still to come.
    var off: Set<UUID> = []
    /// One whose pick is at the hub already: nothing is uploaded, so it takes no place from one that is.
    var there: UUID?
    var sends: Set<String> = []
    var stopped = false
    /// Asked for once stopped, by a tap maybe: another begins as this one ends.
    var again = false
    var isEmpty: Bool { uploads.isEmpty && there == nil && sends.isEmpty }
  }

  /// Uploads side by side (`together`), and beside them each Yo as soon as its own upload is done and those before it to
  /// the same friend went (`releasable`): a slow photo holds up only what comes after it to the same friend. "Not now"
  /// waits 30 s, doubling to half an hour. After a 426 nothing more is sent.
  func flush(accounts: AccountStore) {
    self.accounts = accounts
    guard load() else { return }
    if let running {
      running.again = running.stopped
      return changed()
    }
    let run = Run()
    running = run
    let generation = generation
    let over = SendTime.shared.keep()
    Task {
      defer {
        over()
        running = nil
        // A stopped flush leaves no caller waiting: what it did not send stays in line.
        for item in items where oneShot[item.id] != nil {
          // Behind one that waits for their key: it waits with it.
          let words = items.first { $0.to == item.to && waitsFor[$0.id] != nil }.flatMap { waitsFor[$0.id] }
          waitsFor[item.id] = words
          oneShot.removeValue(forKey: item.id)?.resume(returning: words.map(SendEnd.says) ?? .not)
        }
        // Signed out and in meanwhile: the new account's queue goes now.
        if (generation != self.generation || run.again) && !items.isEmpty { flush(accounts: accounts) }
      }
      while generation == self.generation {
        if !run.stopped, let client = accounts.client, !HubTransport.unsupported {
          beginUploads(run, client: client, accounts: accounts, generation: generation)
          beginSends(run, client: client, accounts: accounts, generation: generation)
        }
        if run.isEmpty { break }
        // One that waits comes due beside a long upload too.
        if !run.stopped { scheduleWake() }
        await nextChange()
      }
      if generation == self.generation, !run.stopped { scheduleWake() }
    }
  }

  private func beginUploads(_ run: Run, client: YoClient, accounts: AccountStore, generation: Int) {
    // Friends with one that has not left the phone yet: the next to them could not go before it, and would only take from
    // its line. Once it has, the next goes up while its answer is on the way.
    var under: Set<String> = []
    for item in items where item.uploaded != true && item.failed != true && item.next <= .now {
      guard !under.contains(item.to), run.there != item.id else { continue }
      if run.uploads[item.id] != nil {
        if !run.off.contains(item.id) { under.insert(item.to) }
        continue
      }
      if let share = item.share, picksThere.contains(share) {
        guard run.there == nil else { continue }
        run.there = item.id
      } else {
        // Its pick is on its way for another friend: it goes once that is there, and takes no place meanwhile.
        if let share = item.share, let first = run.uploads.first(where: { $0.value == share })?.key {
          if !run.off.contains(first) { under.insert(item.to) }
          continue
        }
        guard run.uploads.count < Self.together else { continue }
        run.uploads[item.id] = .some(item.share)
        under.insert(item.to)
      }
      let network = networks
      Task {
        let outcome = await upload(item, client: client, generation: generation) {
          Task { @MainActor in
            guard run.uploads[item.id] != nil, run.off.insert(item.id).inserted else { return }
            self.changed()
          }
        }
        run.uploads[item.id] = nil
        run.off.remove(item.id)
        if run.there == item.id { run.there = nil }
        if outcome == .uploaded, let share = item.share, generation == self.generation { picksThere.insert(share) }
        ended(item, outcome, of: run, network: network, client: client, accounts: accounts, generation: generation)
      }
    }
  }

  private func beginSends(_ run: Run, client: YoClient, accounts: AccountStore, generation: Int) {
    for item in releasable() where run.sends.count < Self.sendsTogether && !run.sends.contains(item.to) {
      run.sends.insert(item.to)
      let network = networks
      Task {
        // No "Yo Not Sent Yet" can come from here on.
        await NotSentYet.shared.before(item.id.uuidString)
        let lost = HubTransport.lost
        let outcome = await send(item, client: client, generation: generation)
        let failed: Bool? = switch outcome {
        case .later, .refused, .held, .stopped: lost == HubTransport.lost
        default: nil
        }
        NotSentYet.shared.tried(item.id.uuidString, failed: failed)
        run.sends.remove(item.to)
        ended(item, outcome, of: run, network: network, client: client, accounts: accounts, generation: generation)
      }
    }
  }

  private func ended(
    _ item: Item, _ outcome: Outcome, of run: Run, network: Int, client: YoClient, accounts: AccountStore, generation: Int
  ) {
    if generation == self.generation, !settle(item, outcome, network: network, client: client, accounts: accounts) {
      run.stopped = true
    }
    changed()
  }

  /// Something ended, or came into the line: the running flush looks again.
  private func changed() {
    news = true
    looking?.resume()
    looking = nil
  }
  private func nextChange() async {
    if !news { await withCheckedContinuation { looking = $0 } }
    news = false
  }

  /// The hub takes 4 uploads of one user at once.
  private static let together = 3
  /// Yos to different friends at once.
  private static let sendsTogether = 3

  /// Per friend in order taken, up to the first whose upload is not done or that waits.
  private func releasable() -> [Item] {
    var blocked: Set<String> = []
    return items.filter { item in
      guard !blocked.contains(item.to) else { return false }
      guard item.uploaded == true, item.failed != true, item.next <= .now else {
        blocked.insert(item.to)
        return false
      }
      return true
    }
  }

  /// False: stop (this phone was replaced, or this build is too old). `network`: `networks` as the try began.
  private func settle(
    _ item: Item, _ outcome: Outcome, network: Int, client: YoClient, accounts: AccountStore
  ) -> Bool {
    guard let at = items.firstIndex(where: { $0.id == item.id }) else { return true }
    // Its connection was of the network before: it is still due, and goes again at once on the new one.
    if case .later(.noConnection, _) = outcome, network != networks { return true }
    let told = waitsFor[item.id]
    if case .held = outcome { held.insert(item.id) } else { held.remove(item.id) }
    var outcome = outcome
    if case .later(let problem, _) = outcome {
      // No connection and the hub's limit say nothing against it: tried for as long as it takes.
      items[at].offline = problem == .noConnection
      items[at].busy = problem == .noConnection || problem == .tooManyTries ? nil : (items[at].busy ?? 0) + 1
      if Backoff.upload(tries: items[at].busy ?? 0) == nil { outcome = .refused(problem) }
    }
    // What it waits for is what this try said, nothing older; one uploaded only, or to be uploaded again, is told by
    // its Yo.
    let under = outcome == .uploaded || outcome == .again
    if !under {
      waitsFor[item.id] = switch outcome {
      case .held(let words): words
      case .later(_, let words): words
      default: nil
      }
    }
    let end: SendEnd = switch outcome {
    case .sent: .sent
    case .outbox(let words), .held(let words?), .later(_, let words): .says(words)
    default: .not
    }
    // The camera's caller hears of the first try that ends: sent, or not (then it stays in line all the same).
    if !under, let caller = oneShot.removeValue(forKey: item.id) {
      caller.resume(returning: end)
    } else if case .says(let words) = end, told != words {
      waits?(item.to, words)
    }
    let retry: @MainActor () -> Void = { [weak self] in self?.retryNow() }
    switch outcome {
    case .later(let problem, _):
      // Without a network the banner says what the bar does, as for a Yo.
      Problems.shared.report(problem == .noConnection ? .waiting : problem, retry: retry)
    case .refused(let problem):
      Problems.shared.report(problem == .failed ? .notSent : problem, retry: retry)
    case .sent:
      if items[at].missed == true || told != nil || delayed.contains(item.id) { wentLater?(item.to, item.kind) }
    default:
      break
    }
    switch outcome {
    case .sent, .outbox, .dropped:
      if outcome != .dropped { passedOn?(item.to) }
      items.remove(at: at)
      delayed.remove(item.id)
      unlinked.insert(item.id)  // its blob goes once the queue without it is written (`save`)
    case .refused:
      // Never dropped: kept until a tap on its bar (or the banner) tries it again.
      items[at].failed = true
      items[at].missed = true
    case .uploaded:
      items[at].uploaded = true
      items[at].tries = 0
      (items[at].busy, items[at].offline) = (nil, nil)
      items[at].next = .distantPast
    case .again:
      guard let own = try? mediaAgain(media: item.media.media) else { break }
      (items[at].media, items[at].share, items[at].via, items[at].uploaded) = (StoredMedia(own), nil, nil, nil)
    case .held:
      items[at].next = .now + Self.heldSeconds
    case .later:
      // It waits longer each time and goes by itself, never "Not Sent" nor for a tap.
      items[at].missed = nil
      items[at].tries = Backoff.limitedTries(items[at].tries)
      items[at].next = .now + (items[at].offline == true
        ? Backoff.offline(tries: items[at].tries) : Backoff.upload(tries: items[at].tries) ?? 1800)
    case .replaced:
      accounts.replaced(client)  // clears this outbox too
      return false
    case .stopped:
      return false
    }
    save()
    if outcome == .sent, !items.contains(where: { $0.offline == true }) { Problems.shared.resolve(.waiting) }
    return true
  }

  private static let kept: TimeInterval = 20
  private func scheduleWake() {
    wake?.cancel()
    guard let next = items.filter({ $0.failed != true }).map(\.next).filter({ $0 > .now }).min() else { return }
    let wait = max(1, next.timeIntervalSinceNow)
    // A short one keeps the background time: given back in between, iOS stops Yo and there is no next try.
    let over = wait <= Self.kept ? SendTime.shared.keep() : nil
    wake = Task { [weak self] in
      defer { over?() }
      try? await Task.sleep(for: .seconds(wait))
      guard !Task.isCancelled, let self, let accounts = self.accounts else { return }
      self.flush(accounts: accounts)
    }
  }

  /// `held`: friend blocked, or it waits (`ProductWait`, its words) and the core did not queue it; goes after
  /// `retryNow`, as the core's outbox does. `outbox`: it waits in there, never sent from here again.
  /// `later`: it failed only for now (its words) and goes by itself.
  /// `again`: it waited here until the upload it shares was closed; one of its own now, the person hears nothing of it.
  /// `dropped`: not this account's any more (signed out, another account), or its group is over; `refused`: kept until a tap.
  private enum Outcome: Equatable {
    case uploaded, sent, again, dropped, replaced, stopped
    case held(String?)
    case outbox(String)
    case later(ProductProblem, String)
    case refused(ProductProblem)
  }

  /// A local re-check only; nothing goes to the hub.
  private static let heldSeconds: TimeInterval = 60

  /// A network came, or Yo is back in front: what met no connection goes now, not after its wait. `sure`: false when only
  /// the hub answered something again; then its waits go on growing, so one that never gets through is not sent over and
  /// over.
  func connected(sure: Bool = true) {
    if sure { networks += 1 }
    let offline = items.indices.filter {
      items[$0].offline == true && items[$0].failed != true && (sure || items[$0].tries < Backoff.uploadTries - 1)
    }
    guard !offline.isEmpty else { return }
    for at in offline {
      items[at].next = .distantPast
      if sure { items[at].tries = 0 }
    }
    if let accounts { flush(accounts: accounts) }
  }

  /// A friend unblocked or their new key confirmed, or a tap on a bar that says "Not Sent · Tap to Retry" (`to`: only
  /// that recipient's).
  func retryNow(to: String? = nil) {
    for at in items.indices where to == nil || items[at].to == to {
      items[at].next = .distantPast
      items[at].failed = nil
      items[at].busy = nil
      items[at].tries = 0
    }
    save()
    if let accounts { flush(accounts: accounts) }
  }

  /// Whether something for `to` waits after a failed try.
  func hasUnsent(to: String) -> Bool { unsentTo.contains(to) }

  /// Contacts for `events` plus the recipient `to` (falling back to a handle-skeleton scan for a typed-only username).
  /// Nil on a database read error: the events are shown all the same, without their contacts' names.
  nonisolated private static func contacts(for events: [YoEvent], to: String, client: YoClient) -> [YoContact]? {
    do {
      let targetContact: YoContact?
      if to.hasPrefix("group:") {
        targetContact = nil
      } else if let direct = try client.contact(user: to) {
        targetContact = direct
      } else {
        let skeleton = Username.skeleton(to)
        targetContact = try ContactPages.contact(client) { contact in
          contact.handles.contains { Username.skeleton($0) == skeleton }
        }
      }
      var contacts = try ContactPages.forEvents(
        events, excluding: targetContact.map { [$0.user] } ?? [], client: client)
      if let targetContact { contacts.append(targetContact) }
      return contacts
    } catch {
      return nil
    }
  }

  /// The chat first (a new friend's opens now), then the upload outside the client's lock.
  private func upload(_ item: Item, client: YoClient, generation: Int, off: @escaping @Sendable () -> Void) async -> Outcome {
    let media = item.media.media
    let blob = Self.blob(item.id)
    return await outcome(to: item.to, client: client) {
      guard try await Hub.run({ client.userId() }) == item.owner else { return .dropped }
      guard let ciphertext = try await Self.ciphertext(blob) else { return .dropped }
      let (via, events, contacts) = try await Hub.run {
        let target = sendTarget(to: item.to)
        var via: StoredMedia?
        let events: [YoEvent] = try UploadSent.during(off) {
          // Also one for a single friend: how many fetches it is for is named once its Yo is there. A new device of theirs
          // is only heard of then, and would find an upload for those known before gone.
          let share = item.share ?? item.id.uuidString
          let shared = try client.uploadMediaShared(target: target, share: share, media: media, ciphertext: ciphertext)
          via = StoredMedia(shared.media)
          return shared.events
        }
        return (via, events, Self.contacts(for: events, to: item.to, client: client))
      }
      await received?(events, contacts ?? [], client)
      guard generation == self.generation else { return .dropped }
      if let at = items.firstIndex(where: { $0.id == item.id }) { items[at].via = via }  // saved as uploaded (`settle`)
      return .uploaded
    }
  }

  /// Nil when its file is gone: it can never go, so it leaves the line instead of waiting for a tap that cannot send
  /// it. Reported once, as it should not happen.
  nonisolated private static func ciphertext(_ blob: URL) async throws -> Data? {
    try await Task.detached(priority: .userInitiated) {
      do {
        return try Data(contentsOf: blob)
      } catch {
        Diagnostics.recordUnreported(error, place: "upload(_:client:generation:)")
        if let error = error as? CocoaError, error.code == .fileReadNoSuchFile { return nil }
        throw error
      }
    }.value
  }

  private func send(_ item: Item, client: YoClient, generation: Int) async -> Outcome {
    guard generation == self.generation else { return .dropped }
    let media = (item.via ?? item.media).media
    return await outcome(to: item.to, client: client, queues: true) {
      guard try await Hub.run({ client.userId() }) == item.owner else { return .dropped }
      let (events, after) = try await Hub.run {
        let events: [YoEvent] = switch item.kind {
        case .photo: try client.send(target: sendTarget(to: item.to), kind: .photo(media: media))
        case .video: try client.send(target: sendTarget(to: item.to), kind: .video(media: media, durationMs: item.durationMs))
        }
        return (events, Self.contacts(for: events, to: item.to, client: client))
      }
      await received?(events, after ?? [], client)
      return .sent
    }
  }

  /// `queues`: `work` is the Yo's own send, whose core may have it in its outbox; an upload's never has.
  private func outcome(
    to: String, client: YoClient, queues: Bool = false, _ work: () async throws -> Outcome
  ) async -> Outcome {
    do {
      return try await work()
    } catch YoError.Replaced {
      return .replaced
    } catch YoError.MediaClosed {
      return .again
    } catch where ProductWait.of(error) != nil {
      let wait = ProductWait.of(error)
      return queues && wait?.queued == true ? .outbox(wait?.words ?? "") : .held(wait?.words)
    } catch YoError.Refused(let status) where status == 426 {
      return .stopped  // this build too old: kept, for the build after it
    } catch YoError.Blocked {
      return .held(nil)  // kept until they are unblocked, never dropped
    } catch where ProductWait.media(error) != nil {
      return .later(Problems.problem(of: error), ProductWait.media(error)?.words ?? "")
    } catch let error as YoError {
      let left = {
        let groups = try? await Hub.run { try client.groups() }
        return groups?.first { "group:" + $0.id == to }?.left ?? false
      }
      if await LeaveGroup.mediaOver(error, to: to, left: left) {
        if case .GroupEmpty = error { groupEmpty?(to) }
        return .dropped
      }
      return .refused(Problems.problem(of: error))  // not on Yo, or refused for good: kept for a tap
    } catch {
      return .refused(Problems.problem(of: error))  // not on Yo, or refused for good: kept for a tap
    }
  }
}

/// Received media, kept until seen once. Each is noted (with its key) in `media.json` before the core may forget its
/// Yo, then fetched a few at a time (each fetch counts at the hub), kept with complete protection, deleted once seen.
/// Broken fetches retry soon and at the next Yo, then rest (a minute, doubling to half an hour). A download that does
/// not write stays in memory and is never fetched again. Until the manifest reads (locked since boot) nothing is
/// written or deleted and the core keeps the Yo.
actor ReceivedMedia {
  static let shared = ReceivedMedia()

  private struct Pending: Codable, Sendable {
    let id: String
    let from: String
    let kind: MediaFile.Kind
    let media: StoredMedia
  }

  private struct Saved: Codable, Sendable {
    let id: String
    let from: String
    let kind: MediaFile.Kind
  }

  /// One file, written whole: an item is noted or kept, never neither.
  private struct Manifest: Codable, Sendable {
    var pending: [Pending] = []
    var saved: [Saved] = []
  }

  private var manifestRevision = 0
  private var pending: [Pending] = [] {
    didSet { manifestRevision += 1 }
  }
  private var saved: [Saved] = [] {
    didSet { manifestRevision += 1 }
  }
  private var loaded = false
  private var fetching: Set<String> = []
  /// Cancelled, a waiting retry tries now.
  private var pauses: [String: Task<Void, Never>] = [:]
  /// Fetches that used up their tries, so they do not hold the others' turns.
  private var resting: [String: (until: Date, rests: Int)] = [:]
  /// Opened downloads waiting for disk space; no acknowledgement until written.
  private var unwritten: [String: Data] = [:]
  private var client: YoClient?
  private var arrived: (@MainActor (Arrival) -> Void)?
  /// The hub no longer has it: off its bar.
  private var dropped: (@MainActor (String) -> Void)?
  /// Swiped away before its download finished: still fetched and acknowledged (spec 4.3), then deleted.
  private var unwanted: Set<String> = []
  /// Counts sign-outs: a fetch begun before one keeps nothing.
  private var generation = 0

  /// A backlog never holds every thread and all the memory.
  private static let together = 3
  nonisolated private static let thumbnailPixels = 300

  private lazy var directory = MediaStorage.directory("Received")
  private var manifest: URL { directory.appending(path: "media.json") }
  /// Older builds' indexes, read once into the manifest.
  private var oldIndexes: [URL] { [directory.appending(path: "pending.json"), directory.appending(path: "received.json")] }

  private init() {
    for name in [UIApplication.didBecomeActiveNotification, UIApplication.protectedDataDidBecomeAvailableNotification] {
      _ = NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in
        Task { await ReceivedMedia.shared.wake() }
      }
    }
  }

  private func wake() {
    resting = [:]
    if let client { retryAcks(client: client) }
    startMore()
  }

  /// Nil when it is not there; throws when it is there and does not read now (locked).
  nonisolated private static func contents(_ url: URL) throws -> Data? {
    guard FileManager.default.fileExists(atPath: url.path) else { return nil }
    return try Data(contentsOf: url)
  }

  /// Once; false while it cannot be read. A written file only noted (the app ended in between) is kept; what no note
  /// names is deleted.
  @discardableResult
  private func load() -> Bool {
    Perf.timed("media.manifest.load") { loadNow() }
  }

  private func loadNow() -> Bool {
    if loaded { return true }
    let decoder = JSONDecoder()
    let found: Manifest
    var migrated = false
    do {
      if let data = try Self.contents(manifest) {
        var json: Data?
        switch ManifestSeal.open(data, of: manifest) {
        case .notNow: return false
        case .unreadable: break
        case .json(let opened, let plain): (json, migrated) = (opened, plain)
        }
        if let decoded = json.flatMap({ try? decoder.decode(Manifest.self, from: $0) }) {
          found = decoded
        } else {
          guard MediaStorage.quarantine(manifest) else { return false }
          found = Manifest()
        }
      } else {
        let (old, kept) = (try Self.contents(oldIndexes[0]), try Self.contents(oldIndexes[1]))
        found = Manifest(
          pending: old.flatMap { try? decoder.decode([Pending].self, from: $0) } ?? [],
          saved: kept.flatMap { try? decoder.decode([Saved].self, from: $0) } ?? [])
        migrated = old != nil || kept != nil
      }
    } catch {
      Diagnostics.record(error)
      return false
    }
    loaded = true
    Prefetch.sweep()
    (pending, saved) = (found.pending, found.saved)
    let written = pending.filter { FileManager.default.fileExists(atPath: file($0.id, $0.kind).path) }
    pending.removeAll { one in written.contains { $0.id == one.id } }
    saved += written.map { Saved(id: $0.id, from: $0.from, kind: $0.kind) }
    // Kept with its file gone: seen, and the manifest did not write before the app ended.
    let seen = saved.filter { !FileManager.default.fileExists(atPath: file($0.id, $0.kind).path) }
    saved.removeAll { one in seen.contains { $0.id == one.id } }
    if (migrated || !written.isEmpty || !seen.isEmpty) && storeNow() {
      oldIndexes.forEach { try? FileManager.default.removeItem(at: $0) }
    }
    // Unless a damaged manifest was kept aside: its files may be what it named.
    let keep = Set(saved.map { file($0.id, $0.kind).lastPathComponent } + ([manifest] + oldIndexes).map(\.lastPathComponent))
    let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
    if !files.contains(where: { MediaStorage.isQuarantined($0.lastPathComponent) }) {
      for url in files where !keep.contains(url.lastPathComponent) {
        try? FileManager.default.removeItem(at: url)
      }
    }
    return true
  }

  private func file(_ id: String, _ kind: MediaFile.Kind) -> URL {
    let safe = String(id.map { $0.isLetter || $0.isNumber ? $0 : "-" })
    // ".jpg" kept for older files; ImageIO reads HEIC or JPEG by their bytes.
    return directory.appending(path: safe + (kind == .photo ? ".jpg" : ".mp4"))
  }

  /// Serial writes; migration and sign-out drain the queue before their synchronous work. Protection until first
  /// unlock, so a Yo that comes while locked is still noted (the media files have complete protection).
  private static let writes = DispatchQueue(label: "yo.received.manifest", qos: .utility)
  static func drainWrites() { writes.sync {} }

  /// False when it did not write (or was never read).
  private func store() async -> Bool {
    guard loaded, let key = Diagnostics.attempt({ try ManifestSeal.key() }).flatMap({ $0 }) else { return false }
    let snapshot = Manifest(pending: pending, saved: saved)
    let url = manifest
    return await withCheckedContinuation { continuation in
      Self.writes.async {
        let written = Perf.timed("media.manifest.save") {
          _ = MediaStorage.directory("Received")  // recreate after sign-out, off the main actor
          guard let json = Diagnostics.attempt({ try JSONEncoder().encode(snapshot) }),
            let data = ManifestSeal.seal(json, key: key)
          else { return false }
          return ManifestSeal.write(data, to: url)
        }
        continuation.resume(returning: written)
      }
    }
  }

  private func storeNow() -> Bool {
    Perf.timed("media.manifest.migrate") {
      Self.drainWrites()
      guard loaded, let json = try? JSONEncoder().encode(Manifest(pending: pending, saved: saved)),
        let data = ManifestSeal.seal(json)
      else { return false }
      return ManifestSeal.write(data, to: manifest)
    }
  }

  private var expecting: [String: Task<Bool, Never>] = [:]

  /// Each note is durable before its event is acknowledged; ids not written stay with the core (`Inbox.take`).
  func expectBatch(_ notes: [(YoMedia, String, String, MediaFile.Kind)]) async -> Set<String> {
    var written: Set<String> = []
    for (media, id, from, kind) in notes {
      if await expect(media, id: id, from: from, kind: kind) { written.insert(id) }
    }
    return written
  }

  func expect(_ media: YoMedia, id: String, from: String, kind: MediaFile.Kind) async -> Bool {
    guard load() else { return false }
    if let writing = expecting[id] { return await writing.value }
    guard !pending.contains(where: { $0.id == id }), !saved.contains(where: { $0.id == id }) else { return true }
    pending.append(Pending(id: id, from: from, kind: kind, media: StoredMedia(media)))
    let generation = generation
    let writing = Task {
      guard generation == self.generation else { return false }
      let stored = await store()
      return generation == self.generation && stored
    }
    expecting[id] = writing
    let written = await writing.value
    guard generation == self.generation else { return false }
    expecting[id] = nil
    if !written { pending.removeAll { $0.id == id } }
    return written
  }

  /// A waiting retry tries now: the next Yo came, so the network is back.
  func fetchWaiting(
    client: YoClient, arrived: @escaping @MainActor (Arrival) -> Void,
    dropped: @escaping @MainActor (String) -> Void = { _ in }
  ) {
    retryAcks(client: client)
    self.client = client
    self.arrived = arrived
    self.dropped = dropped
    for one in pending where fetching.contains(one.id) { pauses[one.id]?.cancel() }
    startMore()
  }

  private var acknowledging: Task<Void, Never>?
  private var ackRevision = 0

  private func retryAcks(client: YoClient) {
    ackRevision += 1
    guard acknowledging == nil else { return }
    let generation = generation
    acknowledging = Task {
      while generation == self.generation && !Task.isCancelled {
        let revision = ackRevision
        let pending = (try? await Hub.run { Prefetch.retryAcks(client: client) }) ?? true
        if revision != ackRevision { continue }  // a new file arrived during the scan
        if !pending { break }
        try? await Task.sleep(for: .seconds(30))
      }
      if generation == self.generation { acknowledging = nil }
    }
  }

  private func startMore() {
    Perf.timed("media.fetch.start") {
      guard let client, let arrived, !HubTransport.unsupported, load() else { return }
      // While a download is not written (full disk) only what is held in memory is retried: bounded memory, spared
      // GET budget.
      let holding = !unwritten.isEmpty
      for one in pending
      where !fetching.contains(one.id) && fetching.count < Self.together && (resting[one.id]?.until ?? .distantPast) <= .now
        && (!holding || unwritten[one.id] != nil)
      {
        fetching.insert(one.id)
        Task { await fetch(one, client: client, arrived: arrived) }
      }
    }
  }

  /// Seconds before each try; then it rests (`rest`).
  private static let retries = [0, 1, 3, 10, 30]

  private func fetch(_ one: Pending, client: YoClient, arrived: @MainActor (Arrival) -> Void) async {
    defer {
      fetching.remove(one.id)
      startMore()
    }
    let generation = generation
    let media = one.media.media
    for wait in Self.retries {
      if wait > 0 {
        let pause = Task<Void, Never> { _ = try? await Task.sleep(for: .seconds(wait)) }
        pauses[one.id] = pause
        await pause.value
        pauses[one.id] = nil
        guard generation == self.generation else { return }
      }
      var data = unwritten[one.id] ?? Prefetch.take(media)  // the notification service may have fetched it
      // Locked, or the service still fetching: wait for its file to spare the GET budget.
      if data == nil && (Prefetch.has(media) || Prefetch.underWay(media)) { continue }
      // Held until written and noted: given back earlier, the service could fetch it again.
      var claimed: String?
      defer { if let claimed { Prefetch.unclaim(media, token: claimed) } }
      if data == nil {
        // Its file may have arrived just before the claim.
        guard let token = Prefetch.claim(media, again: true) else { continue }
        claimed = token
        data = Prefetch.take(media)
        do {
          if data == nil { data = try await Hub.run { try client.fetchMedia(media: media) } }
          // "No longer there": the service's file may have been written meanwhile.
          if data == nil { data = Prefetch.take(media) }
          if data == nil && Prefetch.has(media) { continue }
        } catch YoError.Refused(let status) where status == 426 {
          return  // this build too old: stays noted
        } catch let error as YoError where retryLater(error: error) {
          continue
        } catch {
          data = nil
        }
        guard generation == self.generation else { return }
      }
      guard let data else {
        // Gone at the hub or does not open: its Yo came without it.
        Prefetch.done(media)
        pending.removeAll { $0.id == one.id }
        resting[one.id] = nil
        unwanted.remove(one.id)
        _ = await store()
        if generation == self.generation, let dropped { await dropped(one.id) }
        return
      }
      // Kept meanwhile from the same blob in another conversation (below).
      guard !saved.contains(where: { $0.id == one.id }) else { return }
      // The file, then the manifest (`load` keeps a written file that is only noted).
      let url = file(one.id, one.kind)
      guard Prefetch.prepareAck(media, file: url) else { unwritten[one.id] = data; continue }
      let written = await MediaStorage.write(data, to: url, .completeFileProtection)
      // Signed out meanwhile: not even kept in memory (it would hold back the next account's downloads).
      guard generation == self.generation else {
        if written { try? FileManager.default.removeItem(at: url) }
        return
      }
      guard written else {
        unwritten[one.id] = data
        continue
      }
      Prefetch.stored(media)
      let kept = Saved(id: one.id, from: one.from, kind: one.kind)
      saved.append(kept)
      pending.removeAll { $0.id == one.id }
      let stored = await store()
      guard generation == self.generation else { return }
      guard stored else {
        saved.removeAll { $0.id == one.id }
        pending.append(one)
        unwritten[one.id] = data
        continue
      }
      unwritten[one.id] = nil
      resting[one.id] = nil
      retryAcks(client: client)
      Prefetch.done(media)
      if unwanted.remove(one.id) != nil {
        forget(one.id)  // swiped away while it downloaded
      } else if let arrival = await arrival(kept) {
        if generation == self.generation { await arrived(arrival) }
      } else if generation == self.generation, let dropped {
        await dropped(one.id)  // nothing to show: not left loading on its bar
      }
      // The same blob waiting in other conversations (a photo to two groups) comes from this one fetch.
      for other in pending where other.id != one.id && other.media.media.id == media.id {
        let url = file(other.id, other.kind)
        guard await MediaStorage.write(data, to: url, .completeFileProtection), generation == self.generation else {
          continue
        }
        let also = Saved(id: other.id, from: other.from, kind: other.kind)
        saved.append(also)
        pending.removeAll { $0.id == other.id }
        let stored = await store()
        guard generation == self.generation else { return }
        guard stored else {
          saved.removeAll { $0.id == other.id }
          pending.append(other)
          continue
        }
        if unwanted.remove(other.id) != nil {
          forget(other.id)
        } else if let shown = await self.arrival(also), generation == self.generation {
          await arrived(shown)
        }
      }
      return
    }
    rest(one.id)
  }

  /// A minute, doubling to half an hour; the others go meanwhile.
  private func rest(_ id: String) {
    let rests = (resting[id]?.rests ?? 0) + 1
    let seconds = min(1800, 60 * pow(2, Double(min(rests - 1, 5))))
    resting[id] = (Date.now + seconds, rests)
    let generation = generation
    Task { [weak self] in
      try? await Task.sleep(for: .seconds(seconds))
      await self?.resumeFetches(generation: generation)
    }
  }

  private func resumeFetches(generation: Int) {
    guard generation == self.generation else { return }
    startMore()
  }

  /// After a restart, oldest first; waits for an unlock.
  func waiting() async -> [Arrival] {
    while !(await MainActor.run { UIApplication.shared.isProtectedDataAvailable }) || !load() {
      try? await Task.sleep(for: .seconds(5))
    }
    let generation = generation
    var arrivals: [Arrival] = []
    for one in saved {
      if let arrival = await arrival(one) { arrivals.append(arrival) }
      guard generation == self.generation else { return [] }
    }
    // Noted, not downloaded yet: shown loading.
    arrivals += pending.filter { !unwanted.contains($0.id) }.map { Arrival(id: $0.id, from: $0.from, pending: $0.kind) }
    return arrivals.sorted(by: Arrival.older)
  }

  /// Shown: never again, even if the app ends before the viewer closes (the file goes then or at the next start).
  func consumed(_ id: String) {
    Perf.timed("media.consumed") {
      if pending.contains(where: { $0.id == id }) { unwanted.insert(id) }
      saved.removeAll { $0.id == id }
      storeUntilWritten()
    }
  }

  /// The file first (what makes it seen for good, see `load`), then the manifest.
  func forget(_ id: String) {
    Perf.timed("media.forget") {
      if pending.contains(where: { $0.id == id }) { unwanted.insert(id) }
      for kind in [MediaFile.Kind.photo, .video] {
        try? FileManager.default.removeItem(at: file(id, kind))
      }
      saved.removeAll { $0.id == id }
      storeUntilWritten()
    }
  }

  /// Retries 1 s doubling to 30 s until it writes or the account signs out.
  private var rewriting: Task<Void, Never>?

  private func storeUntilWritten() {
    guard rewriting == nil else { return }
    let generation = generation
    rewriting = Task {
      var pause = 1.0
      while generation == self.generation {
        let revision = manifestRevision
        let written = await store()
        guard generation == self.generation else { return }
        if written {
          if revision == manifestRevision { break }
          continue  // changed during the write: needs a newer snapshot
        }
        try? await Task.sleep(for: .seconds(pause))
        pause = min(pause * 2, 30)
      }
      if generation == self.generation { rewriting = nil }
    }
  }

  /// Signed out (the files went with MediaStorage.clearAll).
  func forgetAll() {
    generation += 1
    expecting.values.forEach { $0.cancel() }
    expecting = [:]
    acknowledging?.cancel()
    acknowledging = nil
    pending = []
    saved = []
    loaded = true
    resting = [:]
    unwritten = [:]
    client = nil
    arrived = nil
    dropped = nil
    unwanted = []
    pauses.values.forEach { $0.cancel() }
    pauses = [:]
    rewriting?.cancel()
    rewriting = nil
  }

  /// The bar's thumbnail; the viewer reads the file itself.
  private func arrival(_ one: Saved) async -> Arrival? {
    let url = file(one.id, one.kind)
    switch one.kind {
    case .photo:
      let image = await Task.detached(priority: .userInitiated) { Perf.timed("media.thumbnail.decode") { Self.thumbnail(url) } }.value
      return image.map { Arrival(id: one.id, from: one.from, photo: $0, file: url) }
    case .video:
      guard FileManager.default.fileExists(atPath: url.path) else { return nil }
      let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
      generator.appliesPreferredTrackTransform = true
      let side = CGFloat(Self.thumbnailPixels)
      generator.maximumSize = CGSize(width: side, height: side)
      let frame = (try? await generator.image(at: .zero)).map { UIImage(cgImage: $0.image) }
      return Arrival(id: one.id, from: one.from, photo: frame ?? UIImage(), video: url)
    }
  }

  /// Without the whole image in memory.
  nonisolated private static func thumbnail(_ url: URL) -> UIImage? {
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
    let options: [CFString: Any] = [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceShouldCacheImmediately: true,
      kCGImageSourceThumbnailMaxPixelSize: thumbnailPixels,
    ]
    return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary).map { image in
      Perf.timed("media.thumbnail.image") {
        let image = UIImage(cgImage: image)
        return image.preparingForDisplay() ?? image
      }
    }
  }
}

extension MediaOutbox {
  /// What an earlier Yo was still making as it ended, or what a full phone kept back, goes now (`Makings`).
  func remake(accounts: AccountStore) {
    guard let client = accounts.client, load() else { return }
    Task { await SendTime.shared.during {
      guard let owner = try? await Hub.run({ client.userId() }) else { return }
      let lost = await Makings.shared.resume(
        owner: owner, front: { client === accounts.client && UIApplication.shared.applicationState != .background },
        convert: { url, kind in
          if kind == .video { return await MediaFile.video(url) }
          return await PhotoEncoding.encode { (try? Data(contentsOf: url, options: .alwaysMapped)).flatMap(MediaFile.photo) }
        },
        queue: { [self] file, item in
          await send(file, to: item.to, from: client, accounts: accounts, id: item.id, at: item.created, share: item.share)
        })
      guard !lost.isEmpty else { return }
      // Until it is tapped: nobody may be looking in the first seconds.
      let words = PickWords.unsent(videos: lost)
      Problems.shared.say(words, stays: true) { Problems.shared.unsay(words) }
    } }
  }
}
