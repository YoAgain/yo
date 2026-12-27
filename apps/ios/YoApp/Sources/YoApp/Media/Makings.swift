// What was tapped to go and is still made into what goes (a video converted, a photo made smaller): noted at the tap,
// so that it goes also if iOS ends Yo before `MediaOutbox` has it. Each has a copy as it was, encrypted under a key of its
// own (`SealedCopy`) that only the sealed list of them holds. The outbox takes it under the same id, so none goes twice.
import Foundation

@MainActor
final class Makings {
  static let shared = Makings()

  struct Item: Codable, Sendable {
    let id: UUID
    /// The sending account's user id: only that one sends it.
    let owner: String
    let to: String
    let kind: MediaFile.Kind
    /// Of its file.
    let ending: String
    let key: Data
    let created: Date
    let share: String?
    /// All of its copy is there.
    var whole = false
    /// The times a later start began it.
    var tries = 0
  }
  /// As it was taken or picked.
  enum Source: Sendable {
    /// A file of its own, from here on this one's.
    case file(URL)
    case data(Data)
  }

  /// So often a start begins one: should it be what ends Yo, it is not tried for ever.
  static let most = 3

  private(set) var items: [Item] = []
  private var loaded = false
  /// Those this process is at, and what it has of them.
  private var underway: Set<UUID> = []
  private var here: [UUID: Source] = [:]
  private var resuming = false
  /// Those the phone had no room for (`MediaStorage.isRoomy`).
  private var crowded: Set<UUID> = [] { didSet { MediaStorage.crowded(!crowded.isEmpty) } }

  private static var directory: URL { MediaStorage.directory("Making") }
  private static var index: URL { directory.appending(path: "making.json") }
  private static func copy(_ id: UUID) -> URL { directory.appending(path: "\(id.uuidString).sealed") }

  /// False while it is there and cannot be read (before the first unlock).
  private func load() -> Bool {
    if loaded { return true }
    let files = FileManager.default
    var read: [Item] = []
    if files.fileExists(atPath: Self.index.path) {
      guard let data = try? Data(contentsOf: Self.index) else { return false }
      switch ManifestSeal.open(data, of: Self.index) {
      case .notNow: return false
      case .json(let json, _):
        if let found = try? JSONDecoder().decode([Item].self, from: json) { read = found } else { fallthrough }
      case .unreadable: guard MediaStorage.quarantine(Self.index) else { return false }
      }
    }
    // No copy: over already (it goes first, `strike`). No note: nobody's.
    items = read.filter { files.fileExists(atPath: Self.copy($0.id).path) }
    let known = Set(items.map { Self.copy($0.id).lastPathComponent })
    for name in (try? files.contentsOfDirectory(atPath: Self.directory.path)) ?? []
    where name.hasSuffix(".sealed") && !known.contains(name) {
      try? files.removeItem(at: Self.directory.appending(path: name))
    }
    loaded = true
    if items.count != read.count { save() }
    return true
  }

  @discardableResult
  private func save() -> Bool {
    NotSentYet.shared.changed()
    guard loaded else { return false }
    if items.isEmpty {
      try? FileManager.default.removeItem(at: Self.index)
      return true
    }
    guard let json = try? JSONEncoder().encode(items), let sealed = ManifestSeal.seal(json) else { return false }
    return ManifestSeal.write(sealed, to: Self.index)
  }

  /// Tapped: from here on it goes, also if Yo is left or ended before it is made. A phone too full for the copy says so at
  /// once; it goes on from `source`, which stays until the outbox has it or nobody wants it.
  func begin(
    _ id: UUID, owner: String, to: String, kind: MediaFile.Kind, source: Source, created: Date, share: String? = nil
  ) async {
    here[id] = source
    underway.insert(id)
    // Signed in just now, the main thread does not have the key yet.
    await ManifestSeal.ready()
    // Undone meanwhile.
    guard here[id] != nil, load() else { return }
    let ending = if case .file(let url) = source, !url.pathExtension.isEmpty { url.pathExtension } else { "heic" }
    let item = Item(
      id: id, owner: owner, to: to, kind: kind, ending: ending, key: SealedCopy.key(), created: created, share: share)
    let copy = Self.copy(id)
    items.append(item)
    // The copy before its note, empty: a note without one is over.
    guard FileManager.default.createFile(atPath: copy.path, contents: nil, attributes: MediaStorage.kept), save() else {
      if MediaStorage.full(after: nil) { crowded.insert(id) }
      return
    }
    let failure = await Task.detached(priority: .userInitiated) { () -> (any Error)? in
      do {
        try SealedCopy.write(source, to: copy, key: item.key)
        return nil
      } catch { return error }
    }.value
    // Undone meanwhile, signed out, or its group left.
    guard let at = items.firstIndex(where: { $0.id == id }) else {
      try? FileManager.default.removeItem(at: copy)
      return
    }
    if let failure {
      if MediaStorage.full(after: failure) { crowded.insert(id) }
      try? Data().write(to: copy)  // its beginning helps nobody, and takes room
    } else {
      items[at].whole = true
      if !save() { _ = MediaStorage.full(after: nil) }
    }
  }

  /// The outbox has these for good, or nobody wants them any more. The copy first: without it the note is nothing.
  func strike(_ ids: some Collection<UUID>) {
    let gone = Set(ids)
    guard !gone.isEmpty else { return }
    crowded.subtract(gone)
    for id in gone {
      if case .file(let url) = here.removeValue(forKey: id) { try? FileManager.default.removeItem(at: url) }
      underway.remove(id)
    }
    guard load(), items.contains(where: { gone.contains($0.id) }) else { return }
    for id in gone { try? FileManager.default.removeItem(at: Self.copy(id)) }
    items.removeAll { gone.contains($0.id) }
    save()
  }

  /// Groups this account is out of.
  func drop(to targets: Set<String>) {
    guard load() else { return }
    strike(items.filter { targets.contains($0.to) }.map(\.id))
  }

  /// The outbox as a start finds it: what it has is not made a second time. False: not to be told now.
  func taken(_ ids: [UUID]) -> Bool {
    guard load() else { return false }
    strike(ids)
    return true
  }

  /// It did not come to the outbox. True: it stays, for the next time Yo is in front or there is room (`resume`); iOS may
  /// take the encoder from an app nobody sees. False: it is over, and to be said.
  func failed(_ id: UUID, front: Bool) -> Bool {
    let known = items.contains { $0.id == id } || here[id] != nil
    let full = known && MediaStorage.full(after: nil)
    guard known, full || !front else {
      strike([id])
      return false
    }
    if full { crowded.insert(id) }
    underway.remove(id)
    return true
  }

  /// Those that are not with the outbox yet.
  var unsent: Set<String> { load() ? Set(items.map(\.id.uuidString)) : [] }

  /// What an earlier Yo began and did not finish, or what a full phone kept back. `convert` may delete the file it gets.
  /// `queue`: false, the outbox did not take it. Returned: what does not go, and whether each is a video.
  func resume(
    owner: String, front: () -> Bool, convert: (URL, MediaFile.Kind) async -> MediaFile?,
    queue: (MediaFile, Item) async -> Bool
  ) async -> [Bool] {
    guard !resuming, load() else { return [] }
    resuming = true
    defer { resuming = false }
    var lost: [Bool] = []
    var had: Set<UUID> = []
    while front(), let at = items.firstIndex(where: { $0.owner == owner && !underway.contains($0.id) && !had.contains($0.id)
      && (!crowded.contains($0.id) || MediaStorage.isRoomy) }) {
      items[at].tries += 1
      let item = items[at]
      had.insert(item.id)
      underway.insert(item.id)
      save()
      let work = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).\(item.ending)")
      defer { try? FileManager.default.removeItem(at: work) }
      var file: MediaFile?
      if item.tries <= Self.most, await open(item, to: work) { file = await convert(work, item.kind) }
      // Signed out, or its group left meanwhile.
      guard items.contains(where: { $0.id == item.id }) else { continue }
      if let file, await queue(file, item) { continue }
      guard items.contains(where: { $0.id == item.id }) else { continue }
      if failed(item.id, front: front()) {
        // Neither the room nor the encoder is its fault.
        if let at = items.firstIndex(where: { $0.id == item.id }) { items[at].tries -= 1 }
        break
      }
      lost.append(item.kind == .video)
    }
    return lost
  }

  private func open(_ item: Item, to work: URL) async -> Bool {
    let (source, copy) = (here[item.id], Self.copy(item.id))
    guard source != nil || item.whole else { return false }
    return await Task.detached(priority: .userInitiated) {
      do {
        switch source {
        case .file(let url): try FileManager.default.copyItem(at: url, to: work)
        case .data(let data): try data.write(to: work)
        case nil: try SealedCopy.read(copy, to: work, key: item.key)
        }
        return true
      } catch {
        _ = MediaStorage.full(after: error)
        return false
      }
    }.value
  }

  /// Signed out or the account deleted: nothing of it stays. `wiping`, as `MediaOutbox.clear`.
  func clear(wiping: Bool) {
    for case .file(let url) in here.values { try? FileManager.default.removeItem(at: url) }
    for item in items { try? FileManager.default.removeItem(at: Self.copy(item.id)) }
    (items, here, underway, crowded, loaded) = ([], [:], [], [], wiping)
    try? FileManager.default.removeItem(at: Self.index)
  }
}
