import Foundation
import Synchronization

// The watch's way to the iPhone, without WatchConnectivity's types (apps/ios/tests/watch-send.sh runs it on Linux).
@MainActor protocol WatchSession {
  var isActivated: Bool { get }
  var isReachable: Bool { get }
  func sendMessage(_ message: [String: Any], replyHandler: (([String: Any]) -> Void)?,
                   errorHandler: ((any Error) -> Void)?)
}

/// What a tap on a friend came to. "Sent Yo!" only once the iPhone said it went.
enum WatchSendOutcome: Equatable, Sendable {
  /// The iPhone sent it.
  case sent
  /// It waits, for their new key or their update: the iPhone's words.
  case waits(String)
  /// The iPhone tried and could not.
  case notSent
  /// No iPhone answered (not near, not reachable, an error or no reply in time): nothing went.
  case noPhone

  var text: String {
    switch self {
    case .sent: "Sent Yo!"
    case .waits(let words): words
    case .notSent: "Not Sent"
    case .noPhone: "Couldn't Yo"
    }
  }
}

// A reply, an error or the deadline, whichever comes first.
private final class Once: Sendable {
  private let continuation: Mutex<CheckedContinuation<WatchSendOutcome, Never>?>
  init(_ continuation: CheckedContinuation<WatchSendOutcome, Never>) { self.continuation = Mutex(continuation) }
  func resume(_ value: WatchSendOutcome) { continuation.withLock { $0.take() }?.resume(returning: value) }
}

@MainActor enum WatchDelivery {
  static func deliver(to: String, back: Bool, over session: some WatchSession, reachableWait: Duration,
                      replyWait: Duration) async -> WatchSendOutcome {
    // Just opened (a complication, a notification action, Siri), the session says unreachable for a moment: a few
    // seconds for a live link first.
    let reachableDeadline = ContinuousClock.now + reachableWait
    while session.isActivated, !session.isReachable, ContinuousClock.now < reachableDeadline {
      do { try await Task.sleep(for: .milliseconds(50)) } catch { return .noPhone }
    }
    // Only a live message the iPhone answers: a queued transfer would say "sent" for a Yo that goes hours later or
    // never (#31).
    guard session.isActivated, session.isReachable else { return .noPhone }
    let message: [String: Any] = ["yo": to, "back": back, "id": UUID().uuidString, "at": Date().timeIntervalSince1970]
    return await withCheckedContinuation { continuation in
      let once = Once(continuation)
      session.sendMessage(message, replyHandler: { @Sendable reply in
        once.resume(reply["ok"] as? Bool == true ? .sent : (reply["waits"] as? String).map { .waits($0) } ?? .notSent)
      }, errorHandler: { @Sendable _ in once.resume(.noPhone) })
      // A reachable phone that never answers would hold a notification action open.
      Task {
        try? await Task.sleep(for: replyWait)
        once.resume(.noPhone)
      }
    }
  }
}
