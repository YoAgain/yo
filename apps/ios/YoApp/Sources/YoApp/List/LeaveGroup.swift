// How a group is left, and what its outbox drops then (Android: `leaveGroup`, `groupMediaOver`).
import YoCore

enum LeaveGroup {
  /// The menu's and the question's words: a group with nobody else in it is deleted, any other one left.
  struct Words: Equatable {
    /// The swipe's and the question's button.
    let action: String
    let menu: String
    let title: String
    let message: String

    init(bar: String, alone: Bool) {
      action = alone ? "Delete" : "Leave"
      menu = alone ? "Delete Group" : "Leave \(bar)"
      title = alone ? "Delete \(bar)?" : "Leave \(bar)?"
      message =
        alone
        ? "Nobody else is in this group. It will be gone for good."
        : "You won’t get its Yos any more. A member can add you again."
    }
  }

  /// `ask` looks who else is in it right now (`YoClient.leavingGroup`), whatever the question said: with someone else
  /// they are told first (`tell`, the "left" picture), with nobody `leave` comes at once; one left already is done.
  @MainActor
  static func run(
    ask: () async throws -> GroupLeaving, tell: () async -> Void, leave: () async throws -> Void
  ) async throws {
    switch try await ask() {
    case .others:
      await tell()
      try await leave()
    case .alone:
      try await leave()
    case .gone:
      break
    }
  }

  /// Whether a photo or video to `target` can never go again: nobody else is in the group, or this account is out of
  /// it (`left`, asked only for a group's refused one). It leaves the queue then, not kept for a tap that cannot send it.
  @MainActor
  static func mediaOver(_ error: YoError, to target: String, left: () async -> Bool) async -> Bool {
    if case .GroupEmpty = error { return true }
    guard target.hasPrefix("group:"), !retryLater(error: error) else { return false }
    return await left()
  }
}

/// The group "Group Is Empty" asks to delete. Never one being left: its "LEO left" finds nobody in it as a Yo does, and
/// the answer was given already.
struct EmptyGroup {
  var asked: Friend?
  private var leaving: Set<String> = []

  /// A Yo, photo or video to `group` found nobody else in it.
  mutating func found(_ group: Friend) {
    if !leaving.contains(group.target) { asked = group }
  }

  /// Leaving `target` begins, and ends (left, or it stays).
  mutating func leave(_ target: String) {
    leaving.insert(target)
    left([target])
  }
  mutating func ended(_ target: String) { leaving.remove(target) }

  /// This account is out of these, here or by another device: nothing to ask.
  mutating func left(_ targets: Set<String>) {
    if let group = asked, targets.contains(group.target) { asked = nil }
  }
}
