// The waits between tries the hub must never see hammered: one blob was put 50 times in a row, one inbox limited 78
// times (Cloudflare, 7.12.). Android mirrors it (`Backoff`).
import Foundation

enum Backoff {
  /// An upload's tries that failed for a while ("later": no connection, the hub away or busy) before it waits for a
  /// tap ("Not Sent · Tap to Retry"), as one the hub refused for good.
  static let uploadTries = 8

  /// The wait after an upload's `tries`-th failed try: 30 s, doubling to half an hour; nil past `uploadTries`.
  static func upload(tries: Int) -> TimeInterval? {
    guard tries < uploadTries else { return nil }
    return min(1800, 30 * pow(2, Double(min(max(tries - 1, 0), 6))))
  }

  /// The inbox's wait after `limited` answers of `429` in a row: 5 s, doubling to a minute.
  static func limited(_ limited: Int) -> TimeInterval {
    min(60, 5 * pow(2, Double(min(max(limited - 1, 0), 4))))
  }
}
