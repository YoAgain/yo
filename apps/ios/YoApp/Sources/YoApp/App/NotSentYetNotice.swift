import Foundation
import UIKit
import UserNotifications

extension NotSentYet {
  static let notice = "not-sent-yet"

  /// Without a sound, a badge or a name.
  static func notifications() -> System { System(
    plan: { seconds in
      let content = UNMutableNotificationContent()
      (content.title, content.body) = (tr("Yo Not Sent Yet"), tr("Open Yo to send it."))
      try? await UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: notice, content: content,
        trigger: UNTimeIntervalNotificationTrigger(timeInterval: seconds, repeats: false)))
    },
    planned: {
      await UNUserNotificationCenter.current().pendingNotificationRequests().contains { $0.identifier == notice }
    },
    remove: {
      let center = UNUserNotificationCenter.current()
      center.removePendingNotificationRequests(withIdentifiers: [notice])
      center.removeDeliveredNotifications(withIdentifiers: [notice])
    },
    hold: {
      let time = Ended()
      _ = time.start(BackgroundTime.begin("yo.notice") { time.end() })
      return { time.end() }
    }) }
}
