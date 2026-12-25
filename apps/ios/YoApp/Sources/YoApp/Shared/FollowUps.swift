import Foundation

/// The time for what the notification service asks after an answer of the inbox (who wrote, a group): the core asks that
/// without the turn on the state, whose `requestBudget` cut it off before. The Yos are shown with what is known by then,
/// well before iOS ends the service.
final class FollowUps: @unchecked Sendable {
  private let gate = NSLock()
  private let budget: TimeInterval
  private var began: Double?

  init(budget: TimeInterval) { self.budget = budget }

  /// The inbox answered: the time begins anew.
  func inboxAnswered(at now: Double = ProcessInfo.processInfo.systemUptime) {
    gate.withLock { began = now }
  }

  /// The timeout of a request started now: what is left of the time, at least a second, at most `wanted`.
  func timeout(_ wanted: TimeInterval, at now: Double = ProcessInfo.processInfo.systemUptime) -> TimeInterval {
    let left = gate.withLock { (began ?? now) + budget - now }
    return min(wanted, max(1, left))
  }
}
