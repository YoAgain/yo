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

  static func photoExpected(_ error: Error) -> Bool { false }
}
