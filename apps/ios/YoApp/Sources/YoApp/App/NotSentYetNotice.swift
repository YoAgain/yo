import Foundation
import UIKit
import UserNotifications

extension NotSentYet {
  static let notice = "not-sent-yet"

  /// Without a sound, a badge or a name.
  static func notifications(_ application: UIApplication) -> System { System(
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
      let time = Ended(application)
      _ = time.start(application.beginBackgroundTask(withName: "yo.notice") { time.end() })
      return { time.end() }
    }) }
}
