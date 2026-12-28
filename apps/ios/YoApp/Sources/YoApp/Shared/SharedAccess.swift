import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import YoCore
#if canImport(os)
import os
#endif

/// A cancellable turn in the shared container. Only short disk operations run under `gate`; never a network wait.
/// Expiry takes the same gate, releases the flock and cancels the request. A late answer cannot save stale state.
final class SharedAccess: @unchecked Sendable {
  static let unavailableMessage = "shared storage is not available now"
  static var unavailable: YoError { .Network(message: unavailableMessage) }
  /// Installed by the app; extensions instead revoke their turns before completing their request.
  nonisolated(unsafe) static var hold: (@Sendable (@escaping @Sendable () -> Void) -> (@Sendable () -> Void)?)?
  nonisolated(unsafe) static var foreground: (@Sendable () -> Bool)?
  private static let contentionGate = NSLock()
  nonisolated(unsafe) private static var blockedSince: [String: Double] = [:]
  static func resetContention() {
    contentionGate.withLock { blockedSince.removeAll() }
  }
  /// `expected`: counted, marked so the admin page leaves it out (iOS took the time back, not a fault of the turn).
  private static func log(_ reason: String, _ code: Int32, report: Bool = true, expected: Bool = false,
    file: String = #fileID, line: Int = #line, place: String = #function, details: String? = nil) {
    #if os(iOS)
    if let details, report, !expected {
      CountedErrors.record(domain: "SharedAccess", place: "\(file):\(line) \(place)", code: String(code), details: details)
    } else if expected {
      CountedErrors.record(domain: "SharedAccess", place: "\(file):\(line) \(place)", code: String(code), expected: true)
    } else if report {
      Diagnostics.record(NSError(domain: "SharedAccess", code: Int(code)), place: place, file: file, line: line)
    }
    #endif
    #if canImport(os)
    Logger(subsystem: "app.justyo", category: "shared-lock").error("\(reason, privacy: .public); errno=\(code, privacy: .public)")
    #endif
  }
  private static let threadKey = "yo.sharedAccess"
  private static let lifetimeKey = "yo.sharedLifetime"
  /// Rust and its Swift callbacks are synchronous on one OS thread; no Swift task suspension occurs in a turn.
  static var current: SharedAccess? { Thread.current.threadDictionary[threadKey] as? SharedAccess }
  private static var lifetime: Lifetime? { Thread.current.threadDictionary[lifetimeKey] as? Lifetime }
  /// Within a request's lifetime (an extension's, an App Intent's): the request keeps the process up until its end.
  static var inRequest: Bool { lifetime != nil }
  /// That request's time is over: its turns are taken back, and it gets no more.
  static var requestEnded: Bool { lifetime?.ended ?? false }
  static func isUnavailable(_ error: YoError) -> Bool {
    if case .Network(let message) = error { message == unavailableMessage } else { false }
  }
  /// What a request of a turn taken back answers.
  static let endedMessage = "shared storage time ended"
  /// The app cut the request off itself, as after a return to the front (`HubTransport.reconnect`), or iOS took its turn back
  /// (`HubAnswer.told`, `turnEnded`).
  static func isCut(_ error: YoError) -> Bool {
    if case .Network(let message) = error { message.contains("cut: ") } else { false }
  }
  /// A step failed as its turn was not to be had or was taken back, or its request was cut off here: nothing is wrong
  /// with the hub or the connection.
  static func interrupted(_ error: YoError) -> Bool {
    if case .Network(let message) = error { isUnavailable(error) || isCut(error) || message.contains(endedMessage) } else { false }
  }

  /// Each extension request has its own lifetime: the system may reuse the process for another request.
  final class Lifetime: @unchecked Sendable {
    private let gate = NSLock()
    private var stopped = false
    private var turns: [SharedAccess] = []

    fileprivate func add(_ turn: SharedAccess) -> Bool {
      gate.withLock {
        guard !stopped else { return false }
        turns.append(turn)
        return true
      }
    }

    fileprivate func remove(_ turn: SharedAccess) {
      gate.withLock { turns.removeAll { $0 === turn } }
    }

    var ended: Bool { gate.withLock { stopped } }

    func stop() {
      let active = gate.withLock {
        stopped = true
        return turns
      }
      for turn in active { turn.revoke() }
    }

    func run<T>(_ work: () -> T) -> T {
      Thread.current.threadDictionary[SharedAccess.lifetimeKey] = self
      defer { Thread.current.threadDictionary.removeObject(forKey: SharedAccess.lifetimeKey) }
      return work()
    }
  }

  /// How long the requests of one turn may stand idle in all. The notification service waits 10 s for the turn
  /// (`NotificationService.lockWait`), the app as long: a request on a dead connection (after a suspension, a network
  /// change) waited out its full timeout (70 s in the app) under the turn, and the other process gave up (SharedAccess
  /// 35, the push shown unread, YoSend "open busy"). Cut off, it fails as the network's and goes in a later turn.
  static let requestBudget: TimeInterval = 6
  /// A sign-in's: about ten requests in a row in one turn, then three for its keychain door, which on a slow hub ran out
  /// of `requestBudget`. The account is not set up yet, so no other process waits for these turns. They go on in the
  /// background for the time iOS gives, and end with it (`revoke`).
  static let signInBudget: TimeInterval = 60
  /// Set by the turn's own thread before its first request.
  var budget = requestBudget
  /// How long a process coming for the lock lets another one already waiting go first (it then waits as well).
  static let yieldMost: TimeInterval = 1
  /// A turn held longer than this is counted with what it did, to find what keeps the other process waiting.
  static let heldLong: TimeInterval = 5

  private let gate = NSLock()
  /// Which lock, for `finish`'s count: never a blob's id (a media ack's lock is named by it).
  private let kind: String
  private let lifetime = SharedAccess.lifetime
  private var began = ProcessInfo.processInfo.systemUptime
  private let valid: @Sendable () -> Bool
  private let fd: Int32
  private var revoked = false
  private var request: URLSessionTask?
  private var end: (@Sendable () -> Void)?
  private var acquired = false
  private var requests = 0
  private var slowest: (place: String, seconds: Double) = ("", 0)
  private var places: [String: Int] = [:]
  /// The core's step under way and since when; the longest so far.
  private var step: (name: String, since: Double)?
  private var longest: (name: String, seconds: Double) = ("", 0)
  /// The lock file names this turn (`doing`).
  private var marked = false
  private var cpuBegan = SharedAccess.cpu()
  private let thread = Thread.current

  /// This thread's time at work: a turn held long with hardly any waited (for a lock, the disk) or was suspended.
  private static func cpu() -> Double {
    var time = timespec()
    clock_gettime(CLOCK_THREAD_CPUTIME_ID, &time)
    return Double(time.tv_sec) + Double(time.tv_nsec) / 1e9
  }

  /// The core's step in this turn from now on (`StateLock.doing`: places in the code only). It stands in the lock's
  /// file with the process's name while the turn is held: one that waits in vain names who kept it, and the next to
  /// take the lock sees what a process was at that ended in its turn.
  func doing(_ name: String) {
    gate.withLock {
      guard !revoked else { return }
      let now = ProcessInfo.processInfo.systemUptime
      endStep(now)
      (step, marked) = ((name, now), true)
      let mark = "\(ProcessInfo.processInfo.processName) \(Int(began)) \(name)"
      ftruncate(fd, 0)
      _ = mark.withCString { pwrite(fd, $0, strlen($0), 0) }
    }
  }

  private func endStep(_ now: Double) {
    if let step, now - step.since > longest.seconds { longest = (step.name, now - step.since) }
    step = nil
  }

  /// Who holds the lock of `fd`, or ended while holding it: the process, for how long, and at which step.
  private static func holder(_ fd: Int32) -> (process: String, seconds: Int, step: String)? {
    var bytes = [UInt8](repeating: 0, count: 200)
    let count = pread(fd, &bytes, bytes.count, 0)
    guard count > 0 else { return nil }
    let parts = String(decoding: bytes.prefix(count), as: UTF8.self).split(separator: " ", maxSplits: 2).map(String.init)
    guard parts.count == 3, let began = Int(parts[1]) else { return nil }
    return (parts[0], max(0, Int(ProcessInfo.processInfo.systemUptime) - began), parts[2])
  }
  /// Where the processes that ended in their turn are kept, app and extensions alike, until MetricKit told of that
  /// time. No fault by itself (the person may have closed Yo just then), so no report of its own: `AppExits` tells it
  /// with a fault.
  static let endedKey = "exit.inTurn"
  static func endedNote(_ who: String, at: Int) -> String { "\(at) \(who)" }

  /// When the file of `fd` was written last: the last step of the turn it names (seconds since 1970).
  private static func written(_ fd: Int32) -> Int? {
    var file = stat()
    guard fstat(fd, &file) == 0 else { return nil }
    #if canImport(Darwin)
    return Int(file.st_mtimespec.tv_sec)
    #else
    return Int(file.st_mtim.tv_sec)
    #endif
  }
  /// The last process that ended in its turn and its step, as this one found it; what a waiter that gave up was told.
  private(set) var endedInTurn: String?
  private(set) var endedAt: Int?
  nonisolated(unsafe) private(set) static var keptBy: String?

  /// What the turn was at, for the report of one held long.
  var story: String {
    let now = ProcessInfo.processInfo.systemUptime
    let (longest, cpu) = gate.withLock {
      endStep(now)
      return (self.longest, Thread.current === thread ? String(format: "%.1f", Self.cpu() - cpuBegan) : "-")
    }
    return "cpu \(cpu) s, front \(Self.foreground.map { $0() ? "yes" : "no" } ?? "-")"
      + (longest.name.isEmpty ? "" : ", \(Int(longest.seconds)) s at \(longest.name)")
  }

  /// A request this turn made and how long it took, for `finish`'s count of a turn held long.
  func note(_ place: String, seconds: Double) {
    gate.withLock {
      requests += 1
      places[place, default: 0] += 1
      if seconds > slowest.seconds { slowest = (place, seconds) }
    }
  }
  /// The requests this turn made, by route (never an id), the most first: which of the core's steps it was.
  var made: String {
    gate.withLock { places }.sorted { ($1.value, $0.key) < ($0.value, $1.key) }.prefix(6)
      .map { "\($0.value) " + $0.key.replacingOccurrences(of: "HubTransport.request ", with: "") }.joined(separator: ", ")
  }
  var expired: Bool { gate.withLock { revoked } }
  /// Still this process's turn: not taken back, its lock generation current.
  var holds: Bool { gate.withLock { !revoked && valid() } }

  /// The timeout for a request started in this turn: what is left of its `budget`, at least a second, at most
  /// `wanted`.
  func requestTimeout(_ wanted: TimeInterval) -> TimeInterval {
    let left = gate.withLock { began } + budget - ProcessInfo.processInfo.systemUptime
    return min(wanted, max(1, left))
  }

  private init(fd: Int32, kind: String, valid: @escaping @Sendable () -> Bool) {
    (self.fd, self.kind, self.valid) = (fd, kind, valid)
  }

  /// The lock's file name without its generation or blob id: `yo-state.lock`, `.claims.lock`, `.acks.lock`, `acklock`.
  private static func lockKind(_ url: URL) -> String {
    let name = url.lastPathComponent
    if name.hasSuffix(".acklock") { return "acklock" }
    return name.components(separatedBy: ".lock").first.map { $0 + ".lock" } ?? ""
  }

  static func take(_ url: URL, within seconds: Double = 10,
    valid: @escaping @Sendable () -> Bool = { true }, repair: (@Sendable () -> Void)? = nil
  ) -> SharedAccess? {
    let fd = open(url.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
    guard fd >= 0 else {
      let code = errno
      log("lock open failed", code)
      // A new generation creates a fresh empty file on the caller's next attempt.
      if code != EWOULDBLOCK { repair?() }
      return nil
    }
    let turn = SharedAccess(fd: fd, kind: lockKind(url), valid: valid)
    // Every turn must be revocable (`hold` or a `Lifetime`): an unrevocable lock would stay held when iOS suspends the
    // process (0xdead10cc).
    guard hold != nil || turn.lifetime != nil else { log("no revocable lock lifetime", ECANCELED); close(fd); return nil }
    // The request ended first (the share sheet closed while it sent): what is left waits for the app. Expected.
    guard turn.lifetime?.add(turn) != false else {
      log("extension lifetime ended", ECANCELED, expected: true)
      close(fd)
      return nil
    }
    if let hold {
      // No background time left: expected, logged only. A turn within a request's lifetime (an App Intent, YoSend)
      // needs none of its own: the request keeps the process up and its end revokes the turn.
      let end = hold({ turn.revoke() })
      if let end {
        turn.end = end
      } else if turn.lifetime == nil {
        log("background time refused", ECANCELED, report: false)
        turn.finish()
        return nil
      }
    }
    let deadline = ProcessInfo.processInfo.systemUptime + min(seconds, 10)
    // flock queues nobody: a waiter polls every 10 ms, and the app's next step took the lock again within
    // microseconds of the last one, so in a burst of the app's steps the notification service waited out its 10 s
    // (SharedAccess 35 on RC9, with no request under the turn longer than its budget). Who waits says so with a shared
    // lock on `.waiting`; who comes for the lock lets one waiting go first.
    let waiting = seconds > 0 ? open(url.path + ".waiting", O_RDWR | O_CREAT | O_CLOEXEC, 0o600) : -1
    defer { if waiting >= 0 { close(waiting) } }
    if waiting >= 0 {
      let until = min(deadline, ProcessInfo.processInfo.systemUptime + Self.yieldMost)
      while flock(waiting, LOCK_EX | LOCK_NB) != 0, ProcessInfo.processInfo.systemUptime < until, !turn.expired {
        usleep(2_000)
      }
      flock(waiting, LOCK_UN)
    }
    var announced = false
    while true {
      let (result, code): (Int32, Int32) = turn.gate.withLock {
        guard !turn.revoked else { return (-1, ECANCELED) }
        let result = flock(fd, LOCK_EX | LOCK_NB)
        return (result, errno)
      }
      if result == 0 {
        if announced { flock(waiting, LOCK_UN) }
        _ = contentionGate.withLock { blockedSince.removeValue(forKey: url.path) }
        guard valid() else { log("lock generation retired", ECANCELED); turn.finish(); return nil }
        turn.gate.withLock { (turn.began, turn.acquired) = (ProcessInfo.processInfo.systemUptime, true) }
        turn.cpuBegan = cpu()
        // Ended by iOS or the person in the middle of its turn: nothing half written, only noted (`AppExits`).
        let left = turn.gate.withLock { () -> (process: String, seconds: Int, step: String)? in
          guard !turn.revoked, let left = holder(fd) else { return nil }
          turn.endedAt = written(fd)  // before it is emptied: found perhaps days later
          ftruncate(fd, 0)
          return left
        }
        if let left {
          turn.endedInTurn = "\(left.process) at \(left.step)"
          #if os(iOS)
          if let at = turn.endedAt, let kept = UserDefaults(suiteName: ShareBridge.group) {
            let notes = (kept.stringArray(forKey: endedKey) ?? []) + [endedNote("\(left.process) at \(left.step)", at: at)]
            kept.set(Array(notes.suffix(20)), forKey: endedKey)
          }
          #endif
        }
        break
      }
      if code == EWOULDBLOCK, !announced, waiting >= 0 {
        announced = flock(waiting, LOCK_SH | LOCK_NB) == 0
      }
      if code == EWOULDBLOCK {
        let now = ProcessInfo.processInfo.systemUptime
        let stuck = contentionGate.withLock {
          guard foreground?() == true else { blockedSince.removeValue(forKey: url.path); return false }
          let since = blockedSince[url.path] ?? now
          blockedSince[url.path] = since
          return now - since > 15
        }
        if stuck {
          log("foreground lock contention exceeded 15 seconds; retiring lock", code)
          repair?()
          _ = contentionGate.withLock { blockedSince.removeValue(forKey: url.path) }
          turn.finish()
          return nil
        }
      }
      guard !turn.expired, ProcessInfo.processInfo.systemUptime < deadline, code == EWOULDBLOCK || code == EINTR else {
        // Taken back while waiting (ECANCELED): the background time ended, or the extension's request did. A single
        // try (`within` 0: the media journals' locks) finds another process at work: it goes later, nothing to report.
        // Which lock, without its generation: the account state's turn is not a media journal's.
        let kept = code == EWOULDBLOCK && seconds > 0
          ? holder(fd).map { "kept by \($0.process) for \($0.seconds) s, at \($0.step)" } : nil
        contentionGate.withLock { keptBy = kept }
        log("lock acquisition failed or timed out", code, report: seconds > 0, expected: code == ECANCELED,
          place: "take \(turn.kind)", details: kept)
        turn.finish()
        return nil
      }
      usleep(10_000)
    }
    Thread.current.threadDictionary[threadKey] = turn
    return turn
  }

  /// Disk access and starting a request are serialized against revocation, not against the network's answer.
  func perform<T>(_ work: () throws -> T) throws -> T {
    try gate.withLock {
      guard !revoked, valid() else { throw Self.unavailable }
      return try work()
    }
  }

  func start(_ task: URLSessionTask) throws {
    try perform {
      request = task
      task.resume()
    }
  }

  func revoke() {
    gate.withLock {
      guard !revoked else { return }
      revoked = true
      if marked { ftruncate(fd, 0) }
      flock(fd, LOCK_UN)
      request?.cancel()
      request = nil
    }
  }

  struct Held: Equatable { let place: String, code: String, expected: Bool }

  /// The report of a turn held long: one problem per step of the core, as each keeps only its newest text (an older
  /// build's took a newer one's). A sign-in's is expected: about ten requests in a row, and nobody waits for it yet.
  static func heldReport(budget: TimeInterval, requests: Int, step: String) -> Held {
    Held(place: "held over \(Int(heldLong)) s" + (step.isEmpty ? "" : " at \(step)"),
      code: requests == 0 ? "no request" : "many requests", expected: budget > requestBudget)
  }

  func finish() {
    let (held, requests, slowest) = gate.withLock {
      (acquired ? ProcessInfo.processInfo.systemUptime - began : 0, self.requests, self.slowest)
    }
    if !expired, held > Self.heldLong {
      // The step itself is the core's; what it asked the hub and the longest of it tell where the time went.
      Self.log("turn held long", 0, report: false)
      #if os(iOS)
      if slowest.seconds <= Self.heldLong / 2 {
        let story = story  // ends the step under way: `longest` counts it
        let report = Self.heldReport(budget: budget, requests: requests, step: gate.withLock { longest.name })
        CountedErrors.record(domain: "SharedAccess", place: report.place, code: report.code, expected: report.expected,
          details: "held \(Int(held)) s on \(kind), \(story), \(requests) requests, slowest \(Int(slowest.seconds)) s "
            + slowest.place + (made.isEmpty ? "" : ": " + made))
      }
      #endif
    }
    revoke()
    end?()
    end = nil
    lifetime?.remove(self)
    if Self.current === self { Thread.current.threadDictionary.removeObject(forKey: Self.threadKey) }
    close(fd)
  }
}
