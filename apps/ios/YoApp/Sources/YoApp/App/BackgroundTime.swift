import Synchronization
import UIKit

/// iOS's background tasks, for any thread. Never through an app kept from `YoApp.init`: SwiftUI runs that before iOS has
/// made the app, `UIApplication.shared` is nil there, and every task asked of it came back invalid, in front too, as if
/// iOS had refused it. Until the app is there (`AppDelegate`) none is given.
enum BackgroundTime {
  private static let app = Mutex<UIApplication?>(nil)

  static func ready(_ application: UIApplication) { app.withLock { $0 = application } }

  static func begin(_ name: String, over: @escaping @MainActor @Sendable () -> Void) -> UIBackgroundTaskIdentifier {
    guard let application = app.withLock({ $0 }) else { return .invalid }
    return application.beginBackgroundTask(withName: name, expirationHandler: over)
  }
  static func end(_ id: UIBackgroundTaskIdentifier) { app.withLock { $0 }?.endBackgroundTask(id) }
}
