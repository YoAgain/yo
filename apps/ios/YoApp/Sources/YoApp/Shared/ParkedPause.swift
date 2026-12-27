import Foundation
import YoCore

extension YoClient {
  /// When the inbox is worth asking again after `error`, if it is only this: more new senders wrote than the hub names in
  /// a minute, and theirs wait there. Nothing failed, and nobody is told. Nil: any other trouble. Asks the core: not on
  /// the main thread.
  func parkedPause(after error: any Error) -> TimeInterval? {
    guard case YoError.Refused(429) = error, let ms = deferredDueMs() else { return nil }
    return Backoff.parked(dueMs: ms)
  }
}
