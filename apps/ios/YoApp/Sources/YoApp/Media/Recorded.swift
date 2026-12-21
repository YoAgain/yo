// How a video recording ended (Camera's `fileOutput`, `stopVideo`). Foundation only: tests/video-end.sh.
import Foundation

enum Recorded: Sendable, Equatable {
  case file(URL)
  /// Nothing captured (AVError.noDataCaptured): held too briefly, or cut off before the first frame. Nothing to send
  /// and nothing failed: the bar says "Canceled", and it is counted as expected, not reported.
  case empty
  case failed

  /// AVError.noDataCaptured (AVFoundation is not on Linux).
  static let noDataCaptured = (domain: "AVFoundationErrorDomain", code: -11805)

  /// `finishedKey`: AVFoundation's AVErrorRecordingSuccessfullyFinishedKey.
  static func of(_ file: URL, error: Error?, finishedKey: String) -> Recorded {
    // Reaching the longest length reports an "error" but the file is complete.
    let done = (error as NSError?)?.userInfo[finishedKey] as? Bool ?? (error == nil)
    if done { return .file(file) }
    let error = error as NSError?
    return error?.domain == noDataCaptured.domain && error?.code == noDataCaptured.code ? .empty : .failed
  }

  var reported: Bool { self == .failed }

  /// Of a stack shown as going out, what the bar shows as sent: without the videos with no data.
  static func sent<Item: Identifiable>(_ stack: [Item], went: [Item]) -> [Item] {
    let ids = Set(went.map(\.id))
    return stack.filter { ids.contains($0.id) }
  }

  /// AVError.sessionNotRunning (AVFoundation is not on Linux).
  static let sessionNotRunning = (domain: "AVFoundationErrorDomain", code: -11803)

  /// A photo asked for as the camera stopped (the app left, a call, the camera closed): no fault of the app, counted
  /// only; the photo is told as not sent. Any other failure of a photo is a problem.
  static func photoExpected(_ error: Error) -> Bool {
    let error = error as NSError
    return error.domain == sessionNotRunning.domain && error.code == sessionNotRunning.code
  }
}
