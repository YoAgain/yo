// See contact-state.sh.
import Foundation

struct YoContact: Sendable { let user: String }
struct YoSession: Sendable { let device: String }
enum YoError: Error { case NotOnYo, Network }

/// Counts what goes to the hub: only the safety number does (the core looks the contact up again first).
final class YoClient: @unchecked Sendable {
  let known: Set<String>
  private(set) var lookups: [String] = []
  /// The contact's key is not here yet, and the hub cannot be asked.
  var offline = false
  init(known: Set<String>) { self.known = known }

  func contact(user: String) throws -> YoContact? { known.contains(user) ? YoContact(user: user) : nil }
  func accountKeyOf(user: String) -> String? { known.contains(user) ? "key " + user : nil }
  func sessionsWith(user: String) throws -> [YoSession] { known.contains(user) ? [YoSession(device: "d")] : [] }
  func safetyNumber(who: String) throws -> String {
    lookups.append(who)
    guard known.contains(who) else { throw YoError.NotOnYo }
    if offline { throw YoError.Network }
    return "number " + who
  }
  func safetyCode(who: String) throws -> Data { Data(("code " + who).utf8) }
}

func check(_ ok: Bool, _ what: String) {
  guard !ok else { return }
  print("contact-state: \(what)")
  exit(1)
}

@main enum Main {
  static func main() throws {
    let users = (0..<60).map { "u\($0)" }
    let client = YoClient(known: Set(users))
    // The status dot and the contacts' list, every 5 s.
    let states = try ContactState.load(client, users: users + ["u0", "stranger"])
    check(client.lookups.isEmpty, "\(client.lookups.count) lookups at the hub for the list and the status dot")
    check(states.count == 61 && states["u7"]?.contact?.user == "u7", "every contact is there once")
    check(states["u7"]?.accountKey == "key u7" && states["u7"]?.sessions.count == 1, "with its key and sessions")
    check(states["stranger"]?.contact == nil, "no contact, no state")
    // The contact's own page shows the number, after a lookup.
    let one = try ContactState.loadWithSafetyNumber(client, user: "u7")
    check(one.safetyNumber == "number u7" && client.lookups == ["u7"], "a contact's page has its number")
    check(one.safetyCode == Data("code u7".utf8), "and its code to scan")
    check(one.sessions.count == 1, "and its sessions")
    check(try ContactState.loadWithSafetyNumber(client, user: "stranger").safetyNumber == nil, "none for a stranger")
    check(client.lookups == ["u7"], "and nobody looked up for it")
    // Just signed in and offline: no code, all else of the page.
    client.offline = true
    let without = try ContactState.loadWithSafetyNumber(client, user: "u7")
    check(without.safetyNumber == nil && without.safetyCode == nil, "neither number nor code to scan")
    check(without.contact != nil && without.accountKey == "key u7" && without.sessions.count == 1, "the rest is there")
    print("contact-state: ok")
  }
}
