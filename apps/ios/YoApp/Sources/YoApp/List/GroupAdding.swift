// Several friends into a group at once: the change, and what is said of whoever could not be added. Its words are in
// every language (dev/check-settings-l10n.py).
import SwiftUI
import YoCore

@MainActor
enum GroupAdding {
  /// Whoever can go in does, in one change. Thrown: nobody was added.
  static func add(_ users: [String], to group: String, client: YoClient) async throws -> GroupAdded {
    do {
      return try await Hub.run { try client.addEachToGroup(group: group, users: users) }
    } catch YoError.Refused(400) {
      // The hub's limit may have come lower meanwhile: asked, then once more by it.
      let before = await GroupSize.known(client)
      guard await GroupSize.load(client) != before else { throw YoError.Refused(status: 400) }
      return try await Hub.run { try client.addEachToGroup(group: group, users: users) }
    }
  }

  static func button(_ count: Int) -> String { tr("Add (%lld)", count) }

  /// One short line for each reason: who was not added.
  static func lines(_ leftOut: [LeftOut], name: (String) -> String) -> [String] {
    [NotAdded.full, .blocked, .outdated, .failed].compactMap { why in
      let names = leftOut.filter { $0.why == why }.map { name($0.user) }
      return names.isEmpty ? nil : line(why, GroupRows.short(names))
    }
  }

  private static func line(_ why: NotAdded, _ names: String) -> String {
    switch why {
    case .full: tr("Group full. Not added: %@", names)
    case .blocked: tr("Blocked. Not added: %@", names)
    case .outdated: tr("App too old. Not added: %@", names)
    case .failed: tr("Try again. Not added: %@", names)
    }
  }
}
