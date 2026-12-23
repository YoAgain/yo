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
  @ObservationIgnored private var note: Note?
  /// The client of the account signed in.
  @ObservationIgnored var signedIn: @MainActor () -> YoClient? = { nil }

  /// It belongs to one client, as on Android: work still running for an account signed out meanwhile finds none and
  /// writes none, and the file says whose it is, so one left behind is never the next account's. Never on the main
  /// thread: the core writes the file under its locks, so nothing here asks the core under one of its own.
  private final class Note: UndeliveredFile, Sendable {
    let client: YoClient
    private let kept = Mutex<YoUndelivered?>(nil)
    private let looks = Atomic(0)
    private let over = Atomic(false)
    private let wiped = Atomic(false)
    /// Held while the file is written. True: gone for good (`leave`).
    private let gone = Mutex(false)
    /// The one before it, whose last write ends before this one reads.
    private let before: Mutex<Note?>
    /// Only named here, made by the write.
    private static var file: URL { .applicationSupportDirectory.appending(path: "Undelivered/undelivered.json") }

    init(of client: YoClient, after before: Note?) {
      self.client = client
      self.before = Mutex(before)
    }

    /// Throws while the file is there and does not read (before the first unlock).
    func opened() throws -> YoUndelivered {
      if let kept = kept.withLock({ $0 }) { return kept }
      before.withLock { $0?.leave(); $0 = nil }
      var saved: Data?
      if FileManager.default.fileExists(atPath: Self.file.path) {
        switch ManifestSeal.open(try Data(contentsOf: Self.file), of: Self.file) {
        case .json(let json, _): saved = json
        case .notNow: throw SharedAccess.unavailable
        case .unreadable: break
        }
      }
      let read = YoUndelivered(saved: saved, of: client.userId(), file: self, nowMs: UndeliveredYos.now)
      // Two at once: the first one here is the one, nothing was written before it.
      return kept.withLock { kept in
        let one = kept ?? read
        kept = one
        return one
      }
    }

    /// Its number first: the look of the highest one has all that was done before any other's.
    func users(_ kept: YoUndelivered) -> (Int, Set<String>) {
      let look = looks.wrappingAdd(1, ordering: .sequentiallyConsistent).newValue
      return (look, Set(kept.users()))
    }

    func write(kept: Data) -> Bool {
      gone.withLock { _ in
        guard !over.load(ordering: .acquiring), let sealed = ManifestSeal.seal(kept) else { return false }
        _ = MediaStorage.directory("Undelivered")
        return ManifestSeal.write(sealed, to: Self.file)
      }
    }

    /// Nothing is written from now on. Waits for nobody.
    func end(wiped: Bool) {
      if wiped { self.wiped.store(true, ordering: .releasing) }
      over.store(true, ordering: .releasing)
    }

    /// After `end`, and what was under way: signed out, the file goes. Once: it may be the next one's after it.
    func leave() {
      gone.withLock { gone in
        if !gone, wiped.load(ordering: .acquiring) { try? FileManager.default.removeItem(at: Self.file) }
        gone = true
      }
      before.withLock { $0?.leave(); $0 = nil }
    }
  }
  private nonisolated static var now: UInt64 { UInt64(Date.now.timeIntervalSince1970 * 1000) }

  /// Nil: `client` is signed out.
  private func of(_ client: YoClient?) -> Note? {
    guard let client, client === signedIn() else { return nil }
    if let note, note.client === client { return note }
    let old = note
    old?.end(wiped: false)
    note = Note(of: client, after: old)
    (look, users) = (0, [])
    return note
  }

  /// Nil: signed out, also meanwhile, or the file does not read now.
  @discardableResult
  private func ask<T: Sendable>(_ client: YoClient?, _ work: @escaping @Sendable (YoUndelivered) -> T) async -> T? {
    guard let note = of(client) else { return nil }
    guard let (answer, look, users) = try? await Hub.run(reportErrors: false, { () throws -> (T, Int, Set<String>) in
      let kept = try note.opened()
      let answer = work(kept)
      let (look, users) = note.users(kept)
      return (answer, look, users)
    }), note === self.note, note.client === signedIn() else { return nil }
    if look > self.look { (self.look, self.users) = (look, users) }
    return answer
  }

  func load() async { await ask(signedIn()) { _ in } }

  /// Every batch of events, before the core may forget them; also none: what waited may have gone. False: a Yo that
  /// went nowhere could not be noted, its event is to come again.
  func took(_ events: [YoEvent], client: YoClient) async -> Bool {
    let ended = events.contains { if case .notSent = $0 { true } else { false } }
    return await ask(client) { kept in
      !ended && !kept.due() || kept.took(events: events, client: client, nowMs: Self.now)
    } ?? !ended
  }

  /// Something else went to `user` (at least into the outbox of `client`): once the hub has it, the line goes (`took`).
  func sent(_ user: String, client: YoClient) async { await ask(client) { $0.sent(user: user) } }

  /// The same from outside the app, heard of late: its sending began at `from`, only what is older goes.
  func sent(_ user: String, from: Date, client: YoClient) async {
    let at = UInt64(max(0, from.timeIntervalSince1970 * 1000))
    _ = await took([.sent(user: user, sentAtMs: at, kind: .yo)], client: client)
  }

  /// The core's part, to send a Yo under a number (`sendNumbered`). Nil: signed out, or its file does not read now.
  func numbers(_ client: YoClient) async -> YoUndelivered? { await ask(client) { $0 } }

  /// Removed or blocked.
  func forget(_ user: String) {
    let client = signedIn()
    Task { await ask(client) { $0.forget(user: user) } }
  }

  /// What nobody got goes into the outbox of `client` and off here, before anything goes to the hub. Nil: nothing is
  /// kept for `user` any more, nothing goes.
  func queueAgain(_ user: String, client: YoClient) async -> QueuedAgain? {
    await ask(client) { $0.queueAgain(user: user, client: client) } ?? nil
  }

  /// Signed out, or the account deleted. Heard of late, it is not the next account's.
  func clear() {
    guard let old = note, old.client !== signedIn() else { return }
    old.end(wiped: true)
    (look, users) = (0, [])
    Task { try? await Hub.run(reportErrors: false) { old.leave() } }
  }
}
