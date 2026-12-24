/// When Yo may ask for background time, and whether it ever got any. Foundation-free: tests/background-time.sh.
///
/// Once iOS said that the time is over (some 4 s before it stops Yo) it still gives new tasks, down to 0 s left, and
/// says nothing more: a turn on the shared storage begun then was held as Yo stopped (0xdead10cc). None is asked for
/// until Yo is in front again, or after `rest`: iOS woke it again (a push).
///
/// And it says once that this run never got any, though it asked in front, where iOS gives it: a fault of Yo's own then,
/// which showed only as sends that stood still once Yo was left.
struct BackgroundWatch: Sendable {
  static let rest = 10.0
  private var ended: Double?

  mutating func ended(at now: Double) { ended = now }
  mutating func mayAsk(front: Bool, at now: Double) -> Bool {
    guard let at = ended else { return true }
    guard front || now - at >= Self.rest else { return false }
    ended = nil
    return true
  }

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
