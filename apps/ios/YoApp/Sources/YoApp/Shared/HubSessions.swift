// The hub's two lines' URLSessions (signed, anonymous: spec 1, never one connection for both), replaced by
// `HubTransport.reconnect` after a suspension or on another network.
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
  private let configuration: @Sendable () -> URLSessionConfiguration

  init(_ configuration: @escaping @Sendable () -> URLSessionConfiguration) {
    self.configuration = configuration
    sessions = Mutex((URLSession(configuration: configuration()), URLSession(configuration: configuration()), 1))
  }

  /// A task on the line's current session (resumed by the caller).
  func task(_ request: URLRequest, anonymous: Bool) -> URLSessionDataTask {
    sessions.withLock { (anonymous ? $0.anonymous : $0.signed).dataTask(with: request) }
  }

  /// One account-free request on the anonymous line, its answer awaited; cancelling the caller cancels it.
  func anonymousData(for request: URLRequest) async throws -> (Data, URLResponse) {
    let running = Running()
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { done in
        let task = sessions.withLock {
          $0.anonymous.dataTask(with: request) { data, response, error in
            // A HEAD's answer may come without data at all.
            if error == nil, let response { done.resume(returning: (data ?? Data(), response)) }
            else { done.resume(throwing: error ?? URLError(.badServerResponse)) }
          }
        }
        running.start(task)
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
      return sessions.generation
    }
  }

  /// The current sessions' generation.
  var generation: Int { sessions.withLock { $0.generation } }
}
