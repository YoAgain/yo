import Foundation
import Synchronization
import UIKit

/// iOS's background tasks, for any thread. Never through an app kept from `YoApp.init`: SwiftUI runs that before iOS has
/// made the app, `UIApplication.shared` is nil there, and every task asked of it came back invalid, in front too, as if
/// iOS had refused it. Until the app is there (`AppDelegate`) none is given.
enum BackgroundTime {
  private static let app = Mutex<UIApplication?>(nil)
  private static let watch = Mutex((BackgroundWatch(), front: { @Sendable in false }))

  /// `front`: Yo is not in the background.
  static func start(front: @escaping @Sendable () -> Bool) { watch.withLock { $0.front = front } }

  static func ready(_ application: UIApplication) { app.withLock { $0 = application } }

  static func begin(_ name: String, over: @escaping @MainActor @Sendable () -> Void) -> UIBackgroundTaskIdentifier {
    let application = app.withLock { $0 }
    let front = watch.withLock { $0.front }()
    guard watch.withLock({ $0.0.mayAsk(front: front, at: ProcessInfo.processInfo.systemUptime) }) else { return .invalid }
    let id = application?.beginBackgroundTask(withName: name) {
      watch.withLock { $0.0.ended(at: ProcessInfo.processInfo.systemUptime) }
      over()
    } ?? .invalid
    let never = watch.withLock {
      $0.0.answered(given: id != .invalid, front: front, at: ProcessInfo.processInfo.systemUptime)
    }
    if never { Diagnostics.record(NSError(domain: "BackgroundTime", code: application == nil ? 1 : 2)) }
    return id
  }
  static func end(_ id: UIBackgroundTaskIdentifier) { app.withLock { $0 }?.endBackgroundTask(id) }
}
