/// Says once that this run never got any background time, though it asked in front, where iOS gives it: a fault of Yo's
/// own then, which showed only as sends that stood still once Yo was left. Foundation-free: tests/background-time.sh.
struct BackgroundWatch: Sendable {
  static let asks = 20, seconds = 5.0
  private var over = false, refused = 0, since = 0.0

  /// True once: `asks` in front over `seconds`, not one of them given and none before.
  mutating func answered(given: Bool, front: Bool, at now: Double) -> Bool {
    if given { over = true }
    guard !over, front else { return false }
    if refused == 0 { since = now }
    refused += 1
    guard refused >= Self.asks, now - since >= Self.seconds else { return false }
    over = true
    return true
  }
}
