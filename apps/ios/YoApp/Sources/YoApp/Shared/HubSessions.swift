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
  /// What runs on the current sessions, for `renew`.
  private let running = Mutex<[URLSessionTask]>([])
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
        running.removeAll { $0.state == .completed }
        running.append(task)
      }
      return task
    }
  }

  /// One account-free request on the anonymous line, its answer awaited; cancelling the caller cancels it.
  func anonymousData(for request: URLRequest) async throws -> (Data, URLResponse) {
    try await Self.data { done in self.sessions.withLock { $0.anonymous.dataTask(with: request, completionHandler: done) } }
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
      running.withLock { $0 = [] }
      return sessions.generation
    }
  }

  /// New sessions for what is asked from now on, instead of `generation`'s; what runs on those goes on there: a Yo, a
  /// photo half way up. Only what gets no further is cut off (`Stalled`), and goes again as after `replace`. False:
  /// others are there already.
  func renew(from generation: Int, small: Double = 5, large: Double = 20) -> Bool {
    let left: [URLSessionTask]? = sessions.withLock { sessions in
      guard sessions.generation == generation else { return nil }
      sessions.signed.finishTasksAndInvalidate()
      sessions.anonymous.finishTasksAndInvalidate()
      sessions = (URLSession(configuration: configuration()), URLSession(configuration: configuration()), generation + 1)
      return running.withLock { running in
        defer { running = [] }
        return running.filter { $0.state != .completed }
      }
    }
    guard let left else { return false }
    for task in left { Stalled.watch(task, small: small, large: large) }
    return true
  }

  /// The current sessions' generation.
  var generation: Int { sessions.withLock { $0.generation } }
}

/// A request left on a session that `renew` replaced: cut off once not a byte went or came for a while. Soon for a small
/// one; later for a photo or video, whose last part may be on its way in the phone's own buffer without counting.
private enum Stalled {
  static func watch(_ task: URLSessionTask, small: Double, large: Double) {
    let (sent, received) = (task.countOfBytesSent, task.countOfBytesReceived)
    let much = max(task.countOfBytesExpectedToSend, task.countOfBytesExpectedToReceive) > 65_536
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
/// hub answers the fresh one. A network that is gone or slow never comes to that.
final class HubProbe: Sendable {
  typealias Answer = Result<URLResponse, Error>
  private let sessions: HubSessions
  /// The sessions whose line said nothing for its whole time, and nothing since.
  private let silent = Mutex<Int?>(nil)

  init(_ sessions: HubSessions) { self.sessions = sessions }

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
      group.addTask { [sessions] in
        guard (try? await Task.sleep(for: .seconds(fresh))) != nil else { return nil }
        let started = ContinuousClock.now
        guard let answer = try? await sessions.freshData(for: request).1 else { return nil }
        return (true, .success(answer), started)
      }
      defer { group.cancelAll() }
      var answered = false
      for await one in group {
        guard let one else { continue }
        if one.fresh {
          answered = true
        } else if case .failure(let error) = one.answer, (error as? URLError)?.code == .timedOut {
          silent.withLock { $0 = generation }
        } else {
          // An answer, or a failure that was told at once: the line is no silent one.
          silent.withLock { $0 = nil }
          told(one.answer, one.started)
          return false
        }
        told(one.answer, one.started)
        if answered, !Task.isCancelled, silent.withLock({ $0 }) == generation { return sessions.renew(from: generation) }
      }
      return false
    }
  }
}
