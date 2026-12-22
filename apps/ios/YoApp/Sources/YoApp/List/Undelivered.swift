// What this phone sent and nobody got: those bars say "Not Delivered" until the person decides. The rule, the words and
// what goes again are the core's (`YoUndelivered`), as on Android; here is the file, sealed as the other manifests.
import Foundation
import Observation
import YoCore

@MainActor @Observable final class UndeliveredYos {
  /// The contacts (user ids) whose bar says so.
  private(set) var users: Set<String> = []
  @ObservationIgnored private var kept: YoUndelivered?
  /// Counts sign-outs: what was read or asked before one is not the next account's.
  @ObservationIgnored private var generation = 0
  /// Asked before the file was read.
  @ObservationIgnored private var early: [(YoUndelivered) -> Bool] = []
  /// The last write failed: the next round writes again.
  @ObservationIgnored private var unsaved = false

  private nonisolated static var file: URL { MediaStorage.directory("Undelivered").appending(path: "undelivered.json") }
  private nonisolated static var now: UInt64 { UInt64(Date.now.timeIntervalSince1970 * 1000) }

  /// Nil while the file is there and does not read (before the first unlock).
  private func opened() async -> YoUndelivered? {
    if let kept { return kept }
    let generation = generation
    let read = try? await Hub.run { () throws -> YoUndelivered in
      _ = ManifestSeal.seal(Data())  // the key read here, off the main thread, for `save`
      let file = Self.file
      guard FileManager.default.fileExists(atPath: file.path) else { return YoUndelivered(saved: nil, nowMs: Self.now) }
      switch ManifestSeal.open(try Data(contentsOf: file), of: file) {
      case .json(let json, _): return YoUndelivered(saved: json, nowMs: Self.now)
      case .notNow: throw SharedAccess.unavailable
      case .unreadable: return YoUndelivered(saved: nil, nowMs: Self.now)
      }
    }
    guard let read, generation == self.generation else { return nil }
    if let kept { return kept }  // read meanwhile
    kept = read
    users = Set(read.users())
    let steps = early
    early = []
    for step in steps { change(step) }
    return read
  }

  func load() async { _ = await opened() }

  /// False: not saved; the core must not forget its events then.
  private func save(_ kept: YoUndelivered) -> Bool {
    users = Set(kept.users())
    let json = kept.save()
    unsaved = ManifestSeal.seal(json).map { ManifestSeal.write($0, to: Self.file) } != true
    if !unsaved { kept.saved(saved: json) }
    return !unsaved
  }

  private func change(_ step: @escaping (YoUndelivered) -> Bool) {
    guard let kept else { return early.append(step) }
    if step(kept) { _ = save(kept) }
  }

  /// Every batch of events, before the core may forget them; also none: what waited may have gone. False: a Yo that
  /// went nowhere could not be noted, its event is to come again.
  func took(_ events: [YoEvent], client: YoClient) async -> Bool {
    let ended = events.contains { if case .notSent = $0 { true } else { false } }
    guard ended || kept == nil || unsaved || !users.isEmpty else { return true }
    let generation = generation
    guard let kept = await opened() else { return !ended }
    guard ended || unsaved || !users.isEmpty else { return true }
    let changed = (try? await Hub.run { kept.took(events: events, client: client, nowMs: Self.now) }) ?? false
    guard generation == self.generation else { return false }
    return !changed || save(kept)
  }

  /// Something else went to `user` (at least into the core's outbox): once the hub has it, the line goes (`took`).
  func sent(_ user: String) { change { $0.sent(user: user) } }

  /// Removed or blocked.
  func forget(_ user: String) { change { $0.forget(user: user) } }

  /// What nobody got goes into the outbox of `client` and off here, saved before anything goes to the hub: cut off
  /// there, it is not sent a second time. Nil: nothing is kept for `user` any more, nothing goes.
  func queueAgain(_ user: String, client: YoClient) async -> QueuedAgain? {
    let generation = generation
    guard let kept = await opened() else { return nil }
    let again = try? await Hub.run { kept.queueAgain(user: user, client: client) }
    guard generation == self.generation else { return nil }
    if again != nil { _ = save(kept) }
    return again
  }

  /// Signed out, or the account deleted.
  func clear() {
    generation += 1
    kept = nil
    (early, unsaved) = ([], false)
    users = []
    try? FileManager.default.removeItem(at: Self.file)
  }
}
