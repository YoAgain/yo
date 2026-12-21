// The most members of a group (Oy spec 3.4) and what the sheets say of it. Without SwiftUI or the core: tests/group-size.sh.
enum GroupSize {
  /// Until the hub answers, and where it names none.
  static let usual = 20

  /// How many of `chosen` others are too many for a group of `size` with this account in it.
  static func over(chosen: Int, size: Int) -> Int { max(0, chosen + 1 - size) }

  /// Under the friends to choose: how many fit, and, past it (the hub's limit came lower than the one chosen by), how
  /// many have to go before the group can be made.
  static func line(size: Int, over: Int) -> String {
    let line = "You can add up to \(size - 1) \(size == 2 ? "friend" : "friends"), plus yourself."
    return over > 0 ? "\(line) Remove \(over) to create the group." : line
  }

  /// Whether some of `chosen` get the group only later; nil once they are no longer the ones chosen (the task
  /// cancelled): nothing to show then, the next one's answer counts.
  @MainActor static func waits(_ chosen: [String], ask: ([String]) async throws -> Bool) async -> Bool? {
    guard chosen.count > usual else { return false }
    let answer = (try? await ask(chosen)) ?? false
    return Task.isCancelled ? nil : answer
  }
}
