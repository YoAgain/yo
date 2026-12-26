// The rows of a group's sheets, worked out beside the main thread. Without SwiftUI or the core: tests/group-size.sh.
import Foundation

/// Someone in a group's sheet.
struct GroupPerson: Hashable, Sendable, Identifiable {
  let user: String
  let name: String
  var id: String { user }
}

/// A group's members but this account, and the friends to add: by name, those the search finds.
struct GroupRows: Equatable, Sendable {
  var members: [GroupPerson] = []
  var others: [GroupPerson] = []

  /// What the rows are made of.
  struct Source: Equatable, Sendable {
    /// Everyone a name is known of.
    var known: [GroupPerson]
    /// Who can be added.
    var friends: [GroupPerson]
    var members: [String]
    var me: String?
    var search: String
    /// A member's name nobody knows.
    var unknown: String
  }

  /// Each name looked up once, whatever is compared after.
  static func make(_ source: Source) -> GroupRows {
    let names = Dictionary(source.known.map { ($0.user, $0.name) }, uniquingKeysWith: { first, _ in first })
    let inside = Set(source.members)
    let members = inside.filter { $0 != source.me }
      .map { GroupPerson(user: $0, name: names[$0] ?? source.unknown) }
    let others = source.friends.filter { $0.user != source.me && !inside.contains($0.user) }
    return GroupRows(
      members: byName(found(members, source.search)), others: byName(found(others, source.search)))
  }

  /// Those the search finds, in their order, each once.
  static func found(_ people: [GroupPerson], _ search: String) -> [GroupPerson] {
    let wanted = search.trimmingCharacters(in: .whitespaces)
    var seen: Set<String> = []
    return people.filter {
      (wanted.isEmpty || $0.name.localizedStandardContains(wanted)) && seen.insert($0.user).inserted
    }
  }

  private static func byName(_ people: [GroupPerson]) -> [GroupPerson] {
    people.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
  }

  /// "MIA, LEO, ZOE +4".
  static func short(_ names: [String]) -> String {
    names.prefix(3).joined(separator: ", ") + (names.count > 3 ? " +\(names.count - 3)" : "")
  }
}
