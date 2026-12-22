// Paged and single-user reads of the core's contacts and stored friends (#37): nothing in the app calls the whole-list
// `contacts()` or `friends()` directly.
import Foundation
import YoCore

enum ContactPages {
  static let pageSize: UInt32 = 200

  /// Every contact, read page by page until `next` is nil. Throws on any page error (never returns a partial list).
  static func contacts(_ client: YoClient, pageSize: UInt32 = Self.pageSize) throws -> [YoContact] {
    var all: [YoContact] = []
    var after: String?
    while true {
      let page = try client.contactsPage(after: after, limit: pageSize)
      all.append(contentsOf: page.contacts)
      guard let next = page.next, next != after else { return all }
      after = next
    }
  }

  /// Every stored friend, read page by page until `next` is nil. Throws on any page error (never returns a partial list).
  static func friends(_ client: YoClient, pageSize: UInt32 = Self.pageSize) throws -> [YoFriend] {
    var all: [YoFriend] = []
    var after: String?
    while true {
      let page = try client.friendsPage(after: after, limit: pageSize)
      all.append(contentsOf: page.friends)
      guard let next = page.next, next != after else { return all }
      after = next
    }
  }

  /// First contact matching `predicate`, read page by page and stopping as soon as one matches (used for a typed-only
  /// friend whose user id is not known yet). Throws on any page error.
  static func contact(
    _ client: YoClient, pageSize: UInt32 = Self.pageSize, matching predicate: (YoContact) -> Bool
  ) throws -> YoContact? {
    var after: String?
    while true {
      let page = try client.contactsPage(after: after, limit: pageSize)
      if let found = page.contacts.first(where: predicate) { return found }
      guard let next = page.next, next != after else { return nil }
      after = next
    }
  }

  /// Unique user ids touched by `events` plus `extra`, skipping `excluding`.
  static func eventUsers(
    _ events: [YoEvent], extra: [String] = [], excluding: Set<String> = []
  ) -> [String] {
    var users: [String] = []
    var seen = excluding
    func take(_ user: String) {
      if seen.insert(user).inserted { users.append(user) }
    }
    for event in events {
      switch event {
      case .message(let user, _, _), .newChat(let user), .profile(let user, _),
           .identityChanged(let user), .groupMessage(_, let user, _, _),
           .sent(let user, _, _), .connectionChanged(let user):
        take(user)
      case .groupChanged, .deviceAdded, .notSent:
        break
      }
    }
    for user in extra { take(user) }
    return users
  }

  /// Contacts for the users touched by `events` (plus `extra`), read on demand one by one. Throws on any read error.
  static func forEvents(
    _ events: [YoEvent], extra: [String] = [], excluding: Set<String> = [], client: YoClient
  ) throws -> [YoContact] {
    try eventUsers(events, extra: extra, excluding: excluding).compactMap { try client.contact(user: $0) }
  }
}
