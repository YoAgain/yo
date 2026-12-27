// The hub's two lines' URLSessions (signed, anonymous: spec 1, never one connection for both), replaced by
// `HubTransport.reconnect` after a suspension or on another network, and by the hub's probe (`HubProbe`) once it proved
// that their connections are dead.
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Synchronization

/// A task is made only under the lock, and a session is invalidated only under it, as it is replaced: no task is ever
/// made on an invalidated session. One made there throws (CFNetwork; Linux's Foundation traps): the app ended when a
/// request on its way back to the front read the old session just before `reconnect` invalidated it (RC6).
final class HubSessions: Sendable {
  private let sessions: Mutex<(signed: URLSession, anonymous: URLSession, generation: Int)>
  /// What runs on the current sessions, for `renew`, and the lines (anonymous or not) on which anything ever came.
  private let running = Mutex<(tasks: [Asked], heard: Set<Bool>)>(([], []))
  private struct Asked {
    let task: URLSessionTask, anonymous: Bool, began = ContinuousClock.now
    var heard: Bool { task.response != nil || task.countOfBytesReceived > 0 }
  }
  private let configuration: @Sendable () -> URLSessionConfiguration

  init(_ configuration: @escaping @Sendable () -> URLSessionConfiguration) {
    self.configuration = configuration
    sessions = Mutex((URLSession(configuration: configuration()), URLSession(configuration: configuration()), 1))
  }

  /// A task on the line's current session (resumed by the caller).
  func task(_ request: URLRequest, anonymous: Bool) -> URLSessionDataTask {
    sessions.withLock { sessions in
      let task = (anonymous ? sessions.anonymous : sessions.signed).dataTask(with: request)
      running.withLock { running in
        for one in running.tasks where one.heard { running.heard.insert(one.anonymous) }
        running.tasks.removeAll { $0.task.state == .completed }
        running.tasks.append(Asked(task: task, anonymous: anonymous))
      }
      return task
    }
  }

  /// One account-free request on the anonymous line, its answer awaited; cancelling the caller cancels it.
  func anonymousData(for request: URLRequest) async throws -> (Data, URLResponse) {
    let asked = generation
    let answer = try await Self.data { done in
      self.sessions.withLock { $0.anonymous.dataTask(with: request, completionHandler: done) }
    }
    sessions.withLock { sessions in
      if sessions.generation == asked { running.withLock { _ = $0.heard.insert(true) } }
    }
    return answer
  }

  /// The same on a connection nobody had before, its session gone with the answer.
  func freshData(for request: URLRequest) async throws -> (Data, URLResponse) {
    let session = URLSession(configuration: configuration())
    defer { session.finishTasksAndInvalidate() }
    return try await Self.data { session.dataTask(with: request, completionHandler: $0) }
  }

  private static func data(
    _ make: (@escaping @Sendable (Data?, URLResponse?, Error?) -> Void) -> URLSessionDataTask
  ) async throws -> (Data, URLResponse) {
    let running = Running()
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { done in
        running.start(make { data, response, error in
          // A HEAD's answer may come without data at all.
          if error == nil, let response { done.resume(returning: (data ?? Data(), response)) }
          else { done.resume(throwing: error ?? URLError(.badServerResponse)) }
        })
      }
    } onCancel: {
      running.cancel()
    }
  }

  /// The task of `anonymousData`, cancelled also when the caller was cancelled before it was made.
  private final class Running: Sendable {
    private let state = Mutex<(task: URLSessionDataTask?, cancelled: Bool)>((nil, false))
    func start(_ task: URLSessionDataTask) {
      let cancelled = state.withLock { state in
        state.task = task
        return state.cancelled
      }
      task.resume()
      if cancelled { task.cancel() }
    }
    func cancel() {
      state.withLock { state in
        state.cancelled = true
        return state.task
      }?.cancel()
    }
  }

  /// New sessions; the old ones' tasks are cancelled (each caller gets its failure and tries again on a new one). The
  /// new sessions' generation (the first ones are 1).
  @discardableResult
  func replace() -> Int {
    sessions.withLock { sessions in
      sessions.signed.invalidateAndCancel()
      sessions.anonymous.invalidateAndCancel()
      sessions = (URLSession(configuration: configuration()), URLSession(configuration: configuration()),
        sessions.generation + 1)
      running.withLock { $0 = ([], []) }
      return sessions.generation
    }
  }

  /// New sessions for what is asked from now on, instead of `generation`'s; what runs on those goes on there: a Yo, a
  /// photo half way up. Only what gets no further is cut off (`Stalled`), and goes again as after `replace`. False:
  /// others are there already.
  ///
  /// `answered`: when a fresh connection was asked that answered since. What is small and was asked before it, on a line
  /// on which nothing ever came, goes again now: it had waited 5 s more.
  func renew(
    from generation: Int, answered: ContinuousClock.Instant? = nil, small: Double = 5, large: Double = 20
  ) -> Bool {
    let left: (tasks: [Asked], heard: Set<Bool>)? = sessions.withLock { sessions in
      guard sessions.generation == generation else { return nil }
      sessions.signed.finishTasksAndInvalidate()
      sessions.anonymous.finishTasksAndInvalidate()
      sessions = (URLSession(configuration: configuration()), URLSession(configuration: configuration()), generation + 1)
      return running.withLock { running in
        defer { running = ([], []) }
        return (running.tasks.filter { $0.task.state != .completed },
          running.heard.union(running.tasks.filter(\.heard).map(\.anonymous)))
      }
    }
    guard let left else { return false }
    for one in left.tasks {
      if let answered, one.began < answered, !left.heard.contains(one.anonymous), !Stalled.much(one.task) {
        one.task.cancel()
      } else {
        Stalled.watch(one.task, small: small, large: large)
      }
    }
    return true
  }

  /// Nothing ever came on `generation`'s anonymous line.
  func silent(_ generation: Int) -> Bool {
    sessions.withLock { sessions in
      sessions.generation == generation && running.withLock { running in
        !running.heard.contains(true) && !running.tasks.contains { $0.anonymous && $0.heard }
      }
    }
  }

  /// The current sessions' generation.
  var generation: Int { sessions.withLock { $0.generation } }
}

/// A request left on a session that `renew` replaced: cut off once not a byte went or came for a while. Soon for a small
/// one; later for a photo or video, whose last part may be on its way in the phone's own buffer without counting.
private enum Stalled {
  static func much(_ task: URLSessionTask) -> Bool {
    max(task.countOfBytesExpectedToSend, task.countOfBytesExpectedToReceive) > 65_536
  }
  static func watch(_ task: URLSessionTask, small: Double, large: Double) {
    let (sent, received) = (task.countOfBytesSent, task.countOfBytesReceived)
    let much = much(task)
    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + (much ? large : small)) {
      guard task.state == .running else { return }
      if task.countOfBytesSent == sent, task.countOfBytesReceived == received { return task.cancel() }
      watch(task, small: small, large: large)
    }
  }
}

/// Whether the hub can be reached, asked in front again and again ("Offline" goes with its answer). On the anonymous line;
/// without an answer for a while also on a connection nobody had before: one made while the network was away may stay
/// silent for good, and each request on its session waited there for its whole time.
///
/// New sessions (`HubSessions.renew`) only once both are certain: the old line said nothing for its whole time, and the
/// hub answers the fresh one. A network that is gone or slow never comes to that. A line on which nothing ever came (Yo
/// opened before the network was there) is given up with the fresh one's answer: that one was asked later.
final class HubProbe: Sendable {
  typealias Answer = Result<URLResponse, Error>
  private let sessions: HubSessions
  /// The sessions whose line said nothing for its whole time, and nothing since.
  private let silent = Mutex<Int?>(nil)

  /// Whether an answer on the fresh connection is the hub's; its or the proxy's failing (5xx) counts as none, or an outage
  /// had every phone take new sessions and ask anew, again and again.
  private let there: @Sendable (URLResponse) -> Bool

  init(_ sessions: HubSessions, there: @escaping @Sendable (URLResponse) -> Bool) {
    (self.sessions, self.there) = (sessions, there)
  }

  /// Seconds until the fresh connection is asked. Never at once, also while requests fail: a hub that is down answers the
  /// old line soon (5xx, the proxy's 520 and 530 too), and each phone opened one more every 3 s.
  static func fresh(failed: Bool) -> Double { failed ? 1 : 5 }

  /// `told`: the old line's answer or failure; of the fresh one only an answer (it failed: nothing new). `fresh`: seconds
  /// until that one is asked. True: there are new sessions now.
  func ask(
    _ request: URLRequest, fresh: Double, told: @escaping @Sendable (Answer, ContinuousClock.Instant) -> Void
  ) async -> Bool {
    let generation = sessions.generation
    let began = ContinuousClock.now
    return await withTaskGroup(of: (fresh: Bool, answer: Answer, started: ContinuousClock.Instant)?.self) { group in
      group.addTask { [sessions] in
        do { return (false, .success(try await sessions.anonymousData(for: request).1), began) }
        catch { return (false, .failure(error), began) }
      }
      group.addTask { [sessions, there] in
        guard (try? await Task.sleep(for: .seconds(fresh))) != nil else { return nil }
        let started = ContinuousClock.now
        guard let answer = try? await sessions.freshData(for: request).1, there(answer) else { return nil }
        return (true, .success(answer), started)
      }
      defer { group.cancelAll() }
      var answered: ContinuousClock.Instant?
      for await one in group {
        guard let one else { continue }
        if one.fresh {
          answered = one.started
          if sessions.silent(generation) { silent.withLock { $0 = generation } }
        } else if case .failure(let error) = one.answer, (error as? URLError)?.code == .timedOut {
          silent.withLock { $0 = generation }
        } else {
          // An answer, or a failure that was told at once: the line is no silent one.
          silent.withLock { $0 = nil }
          told(one.answer, one.started)
          return false
        }
        told(one.answer, one.started)
        if let answered, !Task.isCancelled, silent.withLock({ $0 }) == generation {
          return sessions.renew(from: generation, answered: answered)
        }
      }
      return false
    }
  }
}

/// A photo or video on its way up with nothing leaving any more and no answer: at a silent node or on a dead connection it
/// hung for its whole time (70 s and more). What tells it from a slow one is `left`, the bytes that really left the phone,
/// not those the session counts: a slow line has them wait in the phone's own buffer. Less than `quiet` in all for `after`
/// seconds (at the nearest node; twice that at the hub's shared name, which may only take its time), the hub answers on a
/// fresh connection, and still nothing for `again` seconds (a network just back sends on by itself): it ends as lost and
/// goes again as after any lost connection; put twice, the hub keeps the one it has (409). Whatever else the phone sends
/// only puts that off.
final class StuckUploads: Sendable {
  /// None of an upload's: pings, acknowledgements, a question or two. One that slow (1.6 kB/s) never ends in time.
  static let quiet: UInt64 = 16_384
  final class Asked: Sendable {
    fileprivate let ended = Atomic(false), over = Atomic(false)
    /// Ended here: for the core a lost request, not one the app cut off (`HubAnswer.told`).
    var lost: Bool { ended.load(ordering: .acquiring) }
  }
  private let after: Double, again: Double
  private let left: @Sendable () -> UInt64?
  private let there: @Sendable () async -> Bool

  init(after: Double = 10, again: Double = 3, left: @escaping @Sendable () -> UInt64? = StuckUploads.bytesOut,
    there: @escaping @Sendable () async -> Bool
  ) {
    (self.after, self.again, self.left, self.there) = (after, again, left, there)
  }

  func begin(_ task: URLSessionTask, node: Bool) -> Asked {
    let one = Asked()
    let window = Duration.seconds(node ? after : 2 * after)
    Task.detached { [after, again, left, there] in
      var looks: [(at: ContinuousClock.Instant, left: UInt64, counted: Int64)] = []
      func over() -> Bool { one.over.load(ordering: .acquiring) || task.state != .running }
      while true {
        // Not told by this system: nothing is known, nothing is done.
        guard let now = left() else { return }
        looks.append((.now, now, task.countOfBytesSent))
        while looks.count > 1, looks[looks.count - 1].at - looks[1].at >= window { looks.removeFirst() }
        let (first, last) = (looks[0], looks[looks.count - 1])
        if last.at - first.at >= window, last.left &- first.left < Self.quiet, task.countOfBytesReceived == 0,
          await there(), !over(), let asked = left()
        {
          try? await Task.sleep(for: .seconds(again))
          guard !over() else { return }
          if let then = left(), then &- asked < Self.quiet / 4, task.countOfBytesReceived == 0 {
            one.ended.store(true, ordering: .releasing)
            return task.cancel()
          }
          looks = []
        }
        try? await Task.sleep(for: .seconds(after / 5))
        if over() { return }
      }
    }
    return one
  }
  func end(_ one: Asked) { one.over.store(true, ordering: .releasing) }

  /// `told` once `size` bytes more have left the phone, until cancelled. Not by the session's count, which has a small
  /// photo sent at once: on a slow line it waits in the phone's own buffer. Whatever else the phone sends only has it
  /// told sooner; not told by this system: never.
  static func onceLeft(
    _ size: Int, left: @escaping @Sendable () -> UInt64? = StuckUploads.bytesOut, _ told: @escaping @Sendable () -> Void
  ) -> Task<Void, Never> {
    let before = left()
    return Task.detached {
      while let before, (try? await Task.sleep(for: .milliseconds(50))) != nil, let now = left() {
        if now &- before >= UInt64(size) { return told() }
      }
    }
  }

  /// What left by every interface but the phone's own loop, since it started.
  static func bytesOut() -> UInt64? {
    #if canImport(Darwin)
    var all: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&all) == 0 else { return nil }
    defer { freeifaddrs(all) }
    var sum: UInt64 = 0, next = all
    while let one = next {
      if one.pointee.ifa_addr?.pointee.sa_family == UInt8(AF_LINK), one.pointee.ifa_flags & UInt32(IFF_LOOPBACK) == 0,
        let data = one.pointee.ifa_data?.assumingMemoryBound(to: if_data.self)
      {
        sum += UInt64(data.pointee.ifi_obytes)
      }
      next = one.pointee.ifa_next
    }
    return sum
    #else
    return nil
    #endif
  }
}

/// The nearest node silent while the hub's shared name answers (Oy spec 4.1 Relay): what is asked there waited its whole
/// time, 60 s and more. One whose answer is due and that has not a byte after `after` seconds has the shared name asked,
/// on a connection nobody had before. That answers: the request ends as lost, and with it all else that is as silent at
/// this node, the inbox's long wait too, whose own silence says nothing. The core leaves the node (10 s at first, up to
/// five minutes) and asks the shared name. That does not answer: the network, not the node; nothing is done.
final class SilentNodes: Sendable {
  final class Asked: Sendable {
    fileprivate let task: URLSessionTask, node: String, due: Bool, wait: Bool, began = ContinuousClock.now
    fileprivate let ended = Atomic(false)
    /// Ended here: for the core a lost request, not one the app cut off (`HubAnswer.told`).
    var lost: Bool { ended.load(ordering: .acquiring) }
    fileprivate init(_ task: URLSessionTask, _ node: String, due: Bool, wait: Bool) {
      (self.task, self.node, self.due, self.wait) = (task, node, due, wait)
    }
    fileprivate var silent: Bool { task.state == .running && task.countOfBytesReceived == 0 }
  }
  private let after: Double
  private let there: @Sendable () async -> Bool
  private let asked = Mutex<[Asked]>([])

  init(after: Double = 5, there: @escaping @Sendable () async -> Bool) { (self.after, self.there) = (after, there) }

  /// `due`: its answer comes at once, and it may be asked twice. `wait`: the inbox's long wait. Neither: never ended here.
  func begin(_ task: URLSessionTask, node: String, due: Bool, wait: Bool) -> Asked {
    let one = Asked(task, node, due: due, wait: wait)
    asked.withLock { $0.append(one) }
    if due {
      Task.detached { [self] in
        try? await Task.sleep(for: .seconds(after))
        guard one.silent, await there(), one.silent else { return }
        // A younger one that is due has a look of its own; the long wait has none.
        let latest = one.began + .seconds(after / 2)
        for other in asked.withLock({ $0 }) where other.node == node && other.silent {
          guard other.wait || other.due && other.began <= latest else { continue }
          other.ended.store(true, ordering: .releasing)
          other.task.cancel()
        }
      }
    }
    return one
  }
  func end(_ one: Asked) { asked.withLock { $0.removeAll { $0 === one } } }
}
