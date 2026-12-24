import Foundation

/// Who stood where just before the bars changed place: for half a second a tap counts only where the same person stood
/// under the finger. Each other one goes nowhere: a Yo to the wrong person is worse than none.
struct TapPlaces {
  static let seconds = 0.5
  private var before: [(until: Date, moved: Set<String>, places: [String: Range<Double>])] = []

  /// The bars change place now. `moved`: those with another place in the order; `places`: where each bar stood on the
  /// screen until now, top to bottom.
  mutating func reordered(moved: Set<String>, places: [String: Range<Double>], now: Date) {
    before.removeAll { $0.until <= now }
    before.append((now.addingTimeInterval(Self.seconds), moved, places))
  }

  /// Whether a tap on `id` goes nowhere. `y`: where the finger came down; nil: none did (VoiceOver), then each bar that
  /// moved waits. Two bars said to have stood there (one of them scrolled away long ago): not certain, so it waits too.
  func locked(_ id: String, y: Double?, now: Date) -> Bool {
    before.contains { one in
      guard now < one.until else { return false }
      guard let y else { return one.moved.contains(id) }
      return one.places.filter { $0.value.contains(y) }.map(\.key) != [id]
    }
  }
}
