// Why a picked or shared video is left out, in the banner's words. Shared by the library picker and YoShare;
// Foundation only: tests/video-refusal.sh.
import Foundation
import YoCore

enum VideoRefusal: Sendable, Equatable {
  /// It could not be opened: a format this iPhone cannot read, a damaged file, or one that could not be loaded.
  case unreadable
  /// Longer than a Yo's, and its cut could not be saved.
  case tooLong

  /// One line, as every banner: "Can’t Open Video", or "Video too long · max 10 s".
  var text: String {
    switch self {
    case .unreadable: productText(text: .videoUnreadable, lang: .english)
    case .tooLong: productText(text: .videoTooLong, lang: .english) + " · " + productVideoLimitLabel()
    }
  }
}
