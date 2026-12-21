// The notification for a Yo iOS cut off (LateYo): planned as its time ends, since the app may not run again by then;
// taken back when it goes after all.
import Foundation
import UserNotifications

extension LateYo {
  static let shared = ShareBridge.container?.appending(path: "late-yos")

  /// Late enough that a Yo sent in the last moment takes it back first.
  private static let noticeAfter: TimeInterval = 3
  private static let noticePrefix = "late-yo/"
  private var noticeID: String { Self.noticePrefix + tap.id }
  static func isNotice(_ identifier: String) -> Bool { identifier.hasPrefix(noticePrefix) }

  /// Plans (or changes) it for when the Yo may no longer go; at once when that is over. `failed`: over with that,
  /// told now.
  func tell(_ failed: YoIntentError? = nil) async {
    let (step, why) = (step, failed?.why)
    guard step != nil || why != nil else { return }
    // In the outbox, or nobody knows: the hub may have it already. Said so that both are true.
    let unsure = failed.map { $0 == .held } ?? (step != .due)
    let name = ShareBridge.Friend.title(tap.name, to: tap.to)
    let content = UNMutableNotificationContent()
    content.title = unsure ? "Yo to \(name)?" : tap.back ? "No Yo back to \(name)" : "No Yo to \(name)"
    content.body = why ?? (step == .queued ? "Open Yo to make sure it goes."
      : unsure ? "It may not have been sent." : "It was not sent in time. Send it again.")
    content.sound = .default
    let wait = until.timeIntervalSinceNow + Self.noticeAfter
    let trigger = why == nil && !over && wait > 0
      ? UNTimeIntervalNotificationTrigger(timeInterval: wait, repeats: false) : nil
    if step != nil { told = true }  // settled already: nothing of it is kept, this neither
    do {
      try await UNUserNotificationCenter.current().add(
        UNNotificationRequest(identifier: noticeID, content: content, trigger: trigger))
    } catch {
      told = false
    }
    // Sent meanwhile, in another process or on another thread: what that took back was not planned yet.
    if self.step == nil, why == nil { untell() }
    // Or a step further: that one is still to be told.
    if self.step != step { told = false }
  }

  /// For an expiry block, whose return lets iOS suspend the process: waits at most a second.
  func tellWaiting(_ failed: YoIntentError? = nil) {
    let done = DispatchSemaphore(value: 0)
    Task.detached {
      await self.tell(failed)
      done.signal()
    }
    _ = done.wait(timeout: .now() + 1)
  }

  func untell() {
    let center = UNUserNotificationCenter.current()
    center.removePendingNotificationRequests(withIdentifiers: [noticeID])
    center.removeDeliveredNotifications(withIdentifiers: [noticeID])
    told = false
  }

  /// Signed out: none of them goes, nor is told to whoever comes next.
  static func forgetAll() {
    guard let shared else { return }
    for late in all(in: shared) { late.settle() }
    clear(shared)
  }

  /// It went, or its sender heard that it did not: no notification, and nothing kept.
  func settle() {
    done()
    untell()
  }
}