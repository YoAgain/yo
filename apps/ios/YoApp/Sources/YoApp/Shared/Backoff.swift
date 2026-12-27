// The waits between tries the hub must never see hammered: one blob was put 50 times in a row, one inbox limited 78
// times (Cloudflare, 7.12.). Android mirrors it (`Backoff`).
import Foundation

enum Backoff {
  /// An upload's tries in a row the hub answered with an error of its own (busy, broken) before it waits for a tap
  /// ("Not Sent · Tap to Retry"), as one the hub refused for good.
  static let uploadTries = 8

  /// The wait after an upload's `tries`-th failed try: 30 s, doubling to half an hour; nil past `uploadTries`.
  static func upload(tries: Int) -> TimeInterval? {
    guard tries < uploadTries else { return nil }
    return min(1800, 30 * pow(2, Double(min(max(tries - 1, 0), 6))))
  }

  /// The wait after the `tries`-th try without a connection: 5 s, doubling to five minutes. A network that comes ends it.
  static func offline(tries: Int) -> TimeInterval { 5 * pow(2, Double(min(max(tries - 1, 0), 6))) }

  /// An upload's tries without a connection or past the hub's limit (`429`): no failed try, so it waits longer each time
  /// but never for a tap.
  static func limitedTries(_ tries: Int) -> Int { min(tries + 1, uploadTries - 1) }

  /// The inbox's wait after a failed try: 1 s, then (`again`) 5 s, each a fifth shorter or longer by chance: after an
  /// outage the phones do not all come back at once. Without any network its coming ends the wait (`Inbox.reconnect`);
  /// a try a minute, should iOS not tell.
  static func inbox(again: Bool, network: Bool = true) -> TimeInterval {
    network ? (again ? 5 : 1) * Double.random(in: 0.8...1.2) : 60
  }

  /// The inbox's wait after `limited` answers of `429` in a row: 5 s, doubling to a minute.
  static func limited(_ limited: Int) -> TimeInterval {
    min(60, 5 * pow(2, Double(min(max(limited - 1, 0), 4))))
  }

  /// The inbox's wait for new senders the hub does not name yet, as long as the core says (`deferredDueMs`): 2 s to a
  /// minute, never longer each time, as a friend's Yo may be behind theirs.
  static func parked(dueMs: UInt64) -> TimeInterval { min(60, max(2, Double(min(dueMs, 60_000)) / 1000)) }
}
