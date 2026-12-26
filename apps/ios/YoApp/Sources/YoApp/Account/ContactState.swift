// What the core knows of a contact, for the contacts' list, a contact's page and the status dot.
import Foundation
import YoCore

struct ContactState: Sendable {
  var contact: YoContact?
  var accountKey: String?
  /// Only on the contact's own page (`loadWithSafetyNumber`).
  var safetyNumber: String?
  /// The number's QR code payload, with it.
  var safetyCode: Data?
  var sessions: [YoSession] = []

  /// Read on the phone alone.
  static func load(_ client: YoClient, user: String) throws -> ContactState {
    ContactState(
      contact: try client.contact(user: user), accountKey: client.accountKeyOf(user: user),
      sessions: try client.sessionsWith(user: user))
  }

  /// Every contact's, for the list and the status dot, again every few seconds: never the safety number, which looks
  /// each contact up at the hub first, one after the other in the core's turn. The dot stayed grey until the last one,
  /// the Yo-to-Yo time waited in between, and an open page used up the day's lookups.
  static func load(_ client: YoClient, users: [String]) throws -> [String: ContactState] {
    Dictionary(try users.map { ($0, try load(client, user: $0)) }, uniquingKeysWith: { a, _ in a })
  }

  static func loadWithSafetyNumber(_ client: YoClient, user: String) throws -> ContactState {
    var state = try load(client, user: user)
    // No contact yet: no safety number (the core would answer `NotOnYo`).
    if state.contact != nil {
      // None until the contact's key is here: the page says so, and it is asked for again soon.
      state.safetyNumber = try? client.safetyNumber(who: user)
      if state.safetyNumber != nil { state.safetyCode = try? client.safetyCode(who: user) }
    }
    return state
  }
}
