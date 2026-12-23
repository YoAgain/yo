// What a Yo, photo or video that did not go waits for. One state for whoever sent it, by the core's one mapping
// (`productWaitOf`, as on Android and the watches); every way to send asks here, so none calls it "Not Sent".
import YoCore

extension ProductWait {
  /// Nil: it waits for nothing, it failed.
  static func of(_ error: Error) -> ProductWait? { (error as? YoError).flatMap { productWaitOf(error: $0) } }

  /// The same for a photo or video in line here, or a Yo kept here, which goes by itself: also what failed only for now.
  static func media(_ error: Error) -> ProductWait? { (error as? YoError).flatMap { productMediaWaitOf(error: $0) } }

  /// On a bar.
  var words: String { productText(text: text, lang: .english) }

  /// In a notice, and as Siri says it.
  var sentence: String {
    if text == .waitingToSend { return "\(words). It goes by itself." }
    guard queued else { return "Confirm their new key in Yo first." }
    return text == .needsUpdate ? "It goes once they update Yo." : "It goes once you confirm their new key in Yo."
  }
}

/// How a send from the list ended, for its bar.
enum SendEnd: Equatable, Sendable {
  case sent
  /// It waits, or never can go: these words say it, not "Not Sent".
  case says(String)
  case not
}
