// What this phone sent and nobody got: those bars say "Not Delivered" until the person decides. The rule, the words and
// what goes again are the core's (`YoUndelivered`), as on Android; here is the file, sealed as the other manifests.
import Foundation
import Observation
import Synchronization
import YoCore

@MainActor @Observable final class UndeliveredYos {
  /// The contacts (user ids) whose bar says so.
  private(set) var users: Set<String> = []
  @ObservationIgnored private var kept: YoUndelivered?
  /// Counts sign-outs: what was read or asked before one is not the next account's.
  @ObservationIgnored private var generation = 0
  /// Asked before the file was read.
  @ObservationIgnored private var early: [(YoUndelivered) -> Void] = []
  @ObservationIgnored private var paper = Paper()

  private nonisolated static var file: URL { MediaStorage.directory("Undelivered").appending(path: "undelivered.json") }

  /// The file, written by the core with every change; nothing any more once its account signed out.
  private final class Paper: UndeliveredFile, Sendable {
    private let over = Mutex(false)
    func write(kept: Data) -> Bool {
      over.withLock { !$0 && ManifestSeal.seal(kept).map { ManifestSeal.write($0, to: UndeliveredYos.file) } == true }
    }
    func end() {
      over.withLock {
        $0 = true
        try? FileManager.default.removeItem(at: UndeliveredYos.file)
      }
    }
  }
  private nonisolated static var now: UInt64 { UInt64(Date.now.timeIntervalSince1970 * 1000) }

  /// Nil while the file is there and does not read (before the first unlock).
  private func opened() async -> YoUndelivered? {
    if let kept { return kept }
    let generation = generation
    let paper = paper
    let read = try? await Hub.run { () throws -> YoUndelivered in
      _ = ManifestSeal.seal(Data())  // the key read here, off the main thread, for the writes
      let file = Self.file
      guard FileManager.default.fileExists(atPath: file.path) else {
        return YoUndelivered(saved: nil, file: paper, nowMs: Self.now)
      }
      switch ManifestSeal.open(try Data(contentsOf: file), of: file) {
      case .json(let json, _): return YoUndelivered(saved: json, file: paper, nowMs: Self.now)
      case .notNow: throw SharedAccess.unavailable
      case .unreadable: return YoUndelivered(saved: nil, file: paper, nowMs: Self.now)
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

  private func change(_ step: @escaping (YoUndelivered) -> Void) {
    guard let kept else { return early.append(step) }
    step(kept)
    users = Set(kept.users())
  }

  /// Every batch of events, before the core may forget them; also none: what waited may have gone. False: a Yo that
  /// went nowhere could not be noted, its event is to come again.
  func took(_ events: [YoEvent], client: YoClient) async -> Bool {
    let ended = events.contains { if case .notSent = $0 { true } else { false } }
    let generation = generation
    guard let kept = await opened() else { return !ended }
    guard ended || kept.due() else { return true }
    let noted = (try? await Hub.run { kept.took(events: events, client: client, nowMs: Self.now) }) ?? false
    guard generation == self.generation else { return false }
    users = Set(kept.users())
    return noted
  }

  /// Something else went to `user` (at least into the core's outbox): once the hub has it, the line goes (`took`).
  func sent(_ user: String) { change { $0.sent(user: user) } }

  /// Removed or blocked.
  func forget(_ user: String) { change { $0.forget(user: user) } }

  /// What nobody got goes into the outbox of `client` and off here, before anything goes to the hub. Nil: nothing is
  /// kept for `user` any more, nothing goes.
  func queueAgain(_ user: String, client: YoClient) async -> QueuedAgain? {
    let generation = generation
    guard let kept = await opened() else { return nil }
    let again = try? await Hub.run { kept.queueAgain(user: user, client: client) }
    guard generation == self.generation else { return nil }
    users = Set(kept.users())
    return again
  }

  /// Signed out, or the account deleted.
  func clear() {
    generation += 1
    kept = nil
    early = []
    users = []
    paper.end()
    paper = Paper()
  }
}
