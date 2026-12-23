// Why a picked or shared video is left out, in the banner's words. Shared by the library picker and YoShare;
// Foundation only: tests/video-refusal.sh.
import Foundation
import YoCore

enum VideoRefusal: Sendable, Equatable {
  /// It could not be opened: a format this iPhone cannot read, a damaged file, or one that could not be loaded.
  case unreadable
  /// Longer than a Yo's, and its cut could not be saved.
  case tooLong

  /// Why a video is left out before anything is made of it: no `seconds` (its length, nil where it does not open) or no
  /// picture tracks in it. Its length alone is the trimmer's.
  static func of(seconds: Double?, pictures: Int) -> VideoRefusal? {
    guard let seconds, seconds.isFinite, seconds > 0, pictures > 0 else { return .unreadable }
    return nil
  }

  /// What the app does with a video the share extension handed on as it was shared.
  enum Original: Equatable {
    case goes
    /// Longer than a Yo's and its part not chosen (`cut`): the trimmer first, never a part nobody chose.
    case asks
    case refused(VideoRefusal)
  }

  static func original(seconds: Double?, pictures: Int, limit: Double, cut: Bool) -> Original {
    if let why = of(seconds: seconds, pictures: pictures) { return .refused(why) }
    return cut || (seconds ?? 0) <= limit ? .goes : .asks
  }

  /// One line, as every banner: "Can’t Open Video", or "Video too long · max 10 s".
  var text: String {
    switch self {
    case .unreadable: productText(text: .videoUnreadable, lang: .english)
    case .tooLong: productText(text: .videoTooLong, lang: .english) + " · " + productVideoLimitLabel()
    }
  }
}
