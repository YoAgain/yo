// Tests Shared/ContactPages.swift on Linux with a stubbed YoCore: paged reads, early stop on match, and
// single-user lookups for events.
import Foundation
import YoCore

func check(_ ok: Bool, _ why: String) {
  precondition(ok, "contact-pages: \(why)")
}

func makeContact(_ user: String, handles: [String] = [], accepted: Bool = true) -> YoContact {
  YoContact(
    user: user, handles: handles, name: nil, verified: false, code: false, unconfirmed: false,
    blocked: false, gone: false, outdated: false, accepted: accepted, bot: false)
}

func makeFriend(_ user: String, name: String? = nil) -> YoFriend {
  YoFriend(user: user, name: name, color: nil, blocked: false)
}

// Multi-page contacts read until next == nil.
do {
  let stored = (1...5).map { makeContact("u\($0)", handles: ["h\($0)"]) }
  let client = YoClient(contacts: stored, friends: [])
  let loaded = try! ContactPages.contacts(client, pageSize: 2)
  check(loaded.map(\.user) == ["u1", "u2", "u3", "u4", "u5"], "paged contacts order")
  check(client.contactsPageCalls == [nil, "u2", "u4"], "contacts page cursors: \(client.contactsPageCalls)")
}

// Empty and single-page contacts.
do {
  let empty = YoClient(contacts: [], friends: [])
  check(try! ContactPages.contacts(empty, pageSize: 2).isEmpty, "empty contacts")
  check(empty.contactsPageCalls == [nil], "empty contacts makes one page call")

  let one = YoClient(contacts: [makeContact("u1")], friends: [])
  check(try! ContactPages.contacts(one, pageSize: 2).map(\.user) == ["u1"], "single page contacts")
  check(one.contactsPageCalls == [nil], "single page makes one call")
}

// Guard against a non-advancing cursor.
do {
  let stuck = YoClient(contacts: [makeContact("u1")], friends: [], stuckCursor: true)
  check(try! ContactPages.contacts(stuck, pageSize: 2).map(\.user) == ["u1", "u1"], "stuck contacts cursor stops")
  check(stuck.contactsPageCalls.count == 2, "stuck contacts cursor stops after repeat")
}

// Multi-page friends read until next == nil.
do {
  let stored = (1...5).map { makeFriend("f\($0)", name: "n\($0)") }
  let client = YoClient(contacts: [], friends: stored)
  let loaded = try! ContactPages.friends(client, pageSize: 2)
  check(loaded.map(\.user) == ["f1", "f2", "f3", "f4", "f5"], "paged friends order")
  check(client.friendsPageCalls == [nil, "f2", "f4"], "friends page cursors: \(client.friendsPageCalls)")
}

// Early stop on handle search.
do {
  let stored = (1...5).map { makeContact("u\($0)", handles: ["name\($0)"]) }
  let client = YoClient(contacts: stored, friends: [])
  let found = try! ContactPages.contact(client, pageSize: 2) { $0.handles.contains("name2") }
  check(found?.user == "u2", "match on first page")
  check(client.contactsPageCalls == [nil], "early stop did not fetch second page")

  let missing = try! ContactPages.contact(client, pageSize: 2) { $0.handles.contains("nope") }
  check(missing == nil, "missing contact returns nil")
  check(client.contactsPageCalls.count == 4, "missing scans all pages")
}

// Event users deduplication and single-contact lookups.
do {
  let stored = [
    makeContact("u1", handles: ["alice"]),
    makeContact("u2", handles: ["bob"]),
    makeContact("u3", handles: ["carol"]),
    makeContact("u4", handles: ["dave"]),
    makeContact("u5", handles: ["erin"]),
    makeContact("u6", handles: ["frank"]),
    makeContact("u7", handles: ["grace"]),
    makeContact("u8", handles: ["heidi"]),
  ]
  let client = YoClient(contacts: stored, friends: [])
  let events: [YoEvent] = [
    .message(user: "u1", sentAtMs: 1, kind: .yo),
    .message(user: "u1", sentAtMs: 2, kind: .yo),
    .newChat(user: "u2"),
    .profile(user: "u3", name: "Carol"),
    .identityChanged(user: "u4"),
    .groupMessage(group: "g1", user: "u5", sentAtMs: 3, kind: .yo),
    .groupChanged(group: "g1"),
    .deviceAdded(user: "self"),
    .notSent(user: "nobody-got-it", group: nil, sentAtMs: 1, kind: .yo),
    .sent(user: "u6", sentAtMs: 4, kind: .yo),
    .connectionChanged(user: "u7"),
  ]
  let fetched = try! ContactPages.forEvents(events, extra: ["u8", "u1", "missing"], excluding: ["u2"], client: client)
  check(fetched.map(\.user) == ["u1", "u3", "u4", "u5", "u6", "u7", "u8"], "forEvents order and dedup")
  check(client.contactCalls == ["u1", "u3", "u4", "u5", "u6", "u7", "u8", "missing"], "forEvents calls: \(client.contactCalls)")
  check(client.contactsPageCalls.isEmpty, "forEvents never pages the whole list")

  let none = try! ContactPages.forEvents([], client: client)
  check(none.isEmpty, "empty events returns empty")
  check(client.contactCalls.count == 8, "empty events makes no lookups")
}

// Page and lookup errors fail as a whole (never return a partial list).
do {
  let storedContacts = (1...5).map { makeContact("u\($0)", handles: ["name\($0)"]) }
  let storedFriends = (1...5).map { makeFriend("f\($0)", name: "n\($0)") }

  let failingContacts = YoClient(contacts: storedContacts, friends: [], failContactsPageAtCall: 2)
  var contactsThrew = false
  do { _ = try ContactPages.contacts(failingContacts, pageSize: 2) } catch YoError.State { contactsThrew = true } catch {}
  check(contactsThrew, "contacts throws on second page error")
  check(failingContacts.contactsPageCalls == [nil, "u2"], "contacts stops on page error")

  let failingFriends = YoClient(contacts: [], friends: storedFriends, failFriendsPageAtCall: 2)
  var friendsThrew = false
  do { _ = try ContactPages.friends(failingFriends, pageSize: 2) } catch YoError.State { friendsThrew = true } catch {}
  check(friendsThrew, "friends throws on second page error")
  check(failingFriends.friendsPageCalls == [nil, "f2"], "friends stops on page error")

  let failingSearch = YoClient(contacts: storedContacts, friends: [], failContactsPageAtCall: 2)
  var searchThrew = false
  do { _ = try ContactPages.contact(failingSearch, pageSize: 2) { $0.handles.contains("name4") } } catch YoError.State { searchThrew = true } catch {}
  check(searchThrew, "contact search throws on page error instead of returning nil")

  let failingLookup = YoClient(contacts: storedContacts, friends: [], failContactUser: "u2")
  var lookupThrew = false
  do {
    _ = try ContactPages.forEvents(
      [.message(user: "u1", sentAtMs: 1, kind: .yo), .message(user: "u2", sentAtMs: 2, kind: .yo)],
      client: failingLookup)
  } catch YoError.State { lookupThrew = true } catch {}
  check(lookupThrew, "forEvents throws on contact lookup error")
}

print("contact-pages: ok")
