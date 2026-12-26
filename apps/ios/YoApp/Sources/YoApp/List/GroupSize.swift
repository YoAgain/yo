// The most members of a group (Oy spec 3.4) and what the sheets say of it. Without SwiftUI or the core: tests/group-size.sh.
enum GroupSize {
  /// Until the hub answers, and where it names none.
  static let usual = 20

  /// How many of `chosen` others are too many for a group of `size` with this account in it.
  static func over(chosen: Int, size: Int) -> Int { max(0, chosen + 1 - size) }

  /// A title with how many there are, and of how many only once that is near.
  static func title(_ title: String, count: Int, size: Int) -> String {
    count + 5 >= size ? "\(title) · \(count) of \(size)" : "\(title) · \(count)"
  }

  /// Chosen past the limit (the hub's came lower than the one chosen by): how many have to go before the group is made.
  static func line(over: Int) -> String? { over > 0 ? "Remove \(over) to create the group." : nil }

  /// Whether some of `chosen` get the group only later; nil once they are no longer the ones chosen (the task
  /// cancelled): nothing to show then, the next one's answer counts.
  @MainActor static func waits(_ chosen: [String], ask: ([String]) async throws -> Bool) async -> Bool? {
    guard chosen.count > usual else { return false }
    let answer = (try? await ask(chosen)) ?? false
    return Task.isCancelled ? nil : answer
  }
}
