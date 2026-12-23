// Whether the hub no longer takes this device: it answers each signed request with 401, for a device it does not know
// as for a signature it does not take. One says nothing (a clock, a signature seen before, a hub just put back), so
// only many in a row over a long time count, also over restarts of Yo; an answer to this device ends them. Android:
// HubRefusals.kt. Without the core, so hub-refusals.sh runs it on Linux.
import Foundation

struct HubRefusals: Codable, Equatable {
  static let least = 10
  static let lasting: TimeInterval = 30 * 60

  /// The account's user id: another account's count for nothing.
  let user: Data
  private(set) var count = 0
  private(set) var first: Date?

  init(user: Data) { self.user = user }

  /// One more in a row. A clock put back starts anew.
  mutating func refused(at now: Date) {
    if first.map({ now < $0 }) ?? true {
      first = now
      count = 0
    }
    count += 1
  }

  func lasts(at now: Date) -> Bool {
    guard let first else { return false }
    return count >= Self.least && now.timeIntervalSince(first) >= Self.lasting
  }
}
