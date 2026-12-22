// What this phone sent and nobody got: those bars say "Not Delivered" until the person decides. The rule, the words and
// what goes again are the core's (`YoUndelivered`), as on Android; here is the file, sealed as the other manifests.
import Foundation
import Observation
import Synchronization
import YoCore

@MainActor @Observable final class UndeliveredYos {
  /// The contacts (user ids) whose bar says so.
  private(set) var users: Set<String> = []
  /// The number of the look `users` is of: an older one that ends later says nothing any more.
  @ObservationIgnored private var look = 0
  @ObservationIgnored private var note = Note(after: nil)

  /// One account's, never on the main thread: the core writes the file under its lock.
  private final class Note: UndeliveredFile, Sendable {
    private let kept = Mutex<YoUndelivered?>(nil)
    private let looks = Mutex(0)
    private let over = Atomic(false)
    /// Held while the file is written, by threads of the core only. True: gone for good (`ended`).
    private let gone = Mutex(false)
    /// The account's before it, whose last write ends before this one reads.
    private let before: Mutex<Note?>
    private static var file: URL { MediaStorage.directory("Undelivered").appending(path: "undelivered.json") }

    init(after before: Note?) { self.before = Mutex(before) }

    /// Throws while the file is there and does not read (before the first unlock).
    func opened() throws -> YoUndelivered {
      try kept.withLock { kept in
        if let kept { return kept }
        before.withLock { $0?.ended(); $0 = nil }
        var saved: Data?
        if FileManager.default.fileExists(atPath: Self.file.path) {
          switch ManifestSeal.open(try Data(contentsOf: Self.file), of: Self.file) {
          case .json(let json, _): saved = json
          case .notNow: throw SharedAccess.unavailable
          case .unreadable: break
          }
        }
        let read = YoUndelivered(saved: saved, file: self, nowMs: UndeliveredYos.now)
        kept = read
        return read
      }
    }

    func users(_ kept: YoUndelivered) -> (Int, Set<String>) {
      looks.withLock { $0 += 1; return ($0, Set(kept.users())) }
    }

    func write(kept: Data) -> Bool {
      gone.withLock { _ in
        !over.load(ordering: .acquiring) && ManifestSeal.seal(kept).map { ManifestSeal.write($0, to: Self.file) } == true
      }
    }

    /// Its account signed out: the file goes at once, waiting for nobody, and nothing is written from now on.
    func end() {
      over.store(true, ordering: .releasing)
      try? FileManager.default.removeItem(at: Self.file)
    }

    /// After `end`: also what a write under way then left. Once: the file may be the next account's after it.
    func ended() {
      gone.withLock { gone in
        if !gone { try? FileManager.default.removeItem(at: Self.file) }
        gone = true
      }
      before.withLock { $0?.ended(); $0 = nil }
    }
  }
  private nonisolated static var now: UInt64 { UInt64(Date.now.timeIntervalSince1970 * 1000) }

  /// Nil: signed out meanwhile, or the file does not read now.
  @discardableResult
  private func ask<T: Sendable>(_ work: @escaping @Sendable (YoUndelivered) -> T) async -> T? {
    let note = note
    guard let (answer, look, users) = try? await Hub.run(reportErrors: false, { () throws -> (T, Int, Set<String>) in
      let kept = try note.opened()
      let answer = work(kept)
      let (look, users) = note.users(kept)
      return (answer, look, users)
    }), note === self.note else { return nil }
    if look > self.look { (self.look, self.users) = (look, users) }
    return answer
  }

  func load() async { await ask { _ in } }

  /// Every batch of events, before the core may forget them; also none: what waited may have gone. False: a Yo that
  /// went nowhere could not be noted, its event is to come again.
  func took(_ events: [YoEvent], client: YoClient) async -> Bool {
    let ended = events.contains { if case .notSent = $0 { true } else { false } }
    return await ask { kept in
      !ended && !kept.due() || kept.took(events: events, client: client, nowMs: Self.now)
    } ?? !ended
  }

  /// Something else went to `user` (at least into the core's outbox): once the hub has it, the line goes (`took`).
  func sent(_ user: String) async { await ask { $0.sent(user: user) } }

  /// Removed or blocked.
  func forget(_ user: String) { Task { await ask { $0.forget(user: user) } } }

  /// What nobody got goes into the outbox of `client` and off here, before anything goes to the hub. Nil: nothing is
  /// kept for `user` any more, nothing goes.
  func queueAgain(_ user: String, client: YoClient) async -> QueuedAgain? {
    await ask { $0.queueAgain(user: user, client: client) } ?? nil
  }

  /// Signed out, or the account deleted.
  func clear() {
    let old = note
    old.end()
    note = Note(after: old)
    (look, users) = (0, [])
    Task { try? await Hub.run(reportErrors: false) { old.ended() } }
  }
}
