import Foundation

func check(_ ok: Bool, _ what: String, line: Int = #line) {
  guard ok else { print("FAILED line \(line): \(what)"); exit(1) }
}

// What the list uses of the app and the core, as little as it needs.
struct Color { static let rows = [0, 1, 2, 3, 4, 5, 6] }
enum Perf { static func timed<T>(_ name: String, _ work: () throws -> T) rethrows -> T { try work() } }
enum Username {
  static func skeleton(_ name: String) -> String { name.lowercased() }
  static func clean(_ name: String) -> String { name }
}
struct Arrival {
  var id = ""
  var from = ""
  var user: String?
  var group: String?
}
enum Word { case group, yoUser }
enum Language { case english }
func productText(text: Word, lang: Language) -> String { "\(text)" }
func productUndoSeconds(seconds: Double) -> Double { seconds }
func productIsRealFriend(skeleton: String, group: Bool, request: Bool, blocked: Bool, gone: Bool) -> Bool { true }
func listTimings() -> (undoMs: UInt64, holdMs: UInt64) { (0, 0) }
@MainActor enum Stats {
  static var forgotten: [String] = []
  static func renamed(from: String, to: String) {}
  static func forget(_ name: String) { forgotten.append(name) }
}
struct YoContact {
  var user: String
  var handles: [String]
  var accepted = true
  var blocked = false
  var gone = false
  var bot = false
}
struct YoFriend {
  var user: String
  var name: String?
  var color: UInt8?
  var blocked = false
  var bot = false
}
struct YoGroup {
  var id: String
  var name = ""
  var left = false
  var members: [String] = []
  var accepted = true
}

/// The account's storage as `AccountStore.store` writes it, and what was written. `kept`: as this device read it last;
/// a friend written who is not in it is one again on every device (the core's `set_friend`).
@MainActor final class Storage {
  var kept: Set<String> = []
  var writes: [String] = []
  func store(_ changed: [Friend], _ removed: [String], _ arrived: Bool) {
    for friend in changed where !arrived || kept.contains(friend.user!) {
      kept.insert(friend.user!)
      writes.append("+" + friend.user!)
    }
    for user in removed { kept.remove(user); writes.append("-" + user) }
  }
}

@main struct ArrivedFriends {
  @MainActor static func main() {
    let storage = Storage()
    let friends = Friends()
    friends.reset()
    friends.stored = { storage.store($0, $1, $2) }
    func arrives(_ accepted: Bool) {
      _ = friends.reconcile([YoContact(user: "noah", handles: ["NOAH"], accepted: accepted)], users: ["noah"], changedKeys: [])
    }

    // Removed on another device, still a contact here: their Yo shows them, and makes them no friend anywhere.
    arrives(true)
    check(friends.all.map(\.user) == ["noah"], "the Yo has its bar")
    check(storage.writes.isEmpty, "someone the storage does not have was added: \(storage.writes)")

    // Asking again here, while another device has just said yes: that yes stays.
    storage.kept = ["noah"]
    arrives(false)
    check(friends.all[0].request, "asks here")
    check(storage.kept == ["noah"], "an event took a friend off the account: \(storage.writes)")
    friends.markRequests([])
    friends.markRequests(["noah"])
    check(storage.kept == ["noah"], "the requests took a friend off the account: \(storage.writes)")

    // Removed on another device, still on the list here: neither their new spelling nor an answered request brings
    // them back.
    friends.markRequests([])
    storage.kept = []
    storage.writes = []
    friends.spell([YoContact(user: "noah", handles: ["Noah"])])
    check(friends.all[0].name == "Noah", "spelled as its owner writes it")
    _ = friends.reconcile([YoContact(user: "noah", handles: ["NoaH"])], users: ["noah"], changedKeys: [])
    friends.markRequests(["noah"])
    friends.markRequests([])
    check(storage.writes.isEmpty, "a removed friend came back: \(storage.writes)")

    // Who arrived is off the list only once the storage had them: a friend made on another device may be in it later.
    func stores(_ users: [String]) {
      storage.kept = Set(users)
      friends.take(users.map { YoFriend(user: $0, name: $0) }, seed: false, prune: true)
    }
    stores(["leo"])
    check(friends.all.contains { $0.user == "noah" }, "arrived, not in the storage yet: gone")
    stores(["leo", "noah"])
    stores(["leo"])
    check(!friends.all.contains { $0.user == "noah" }, "removed on another device, still here")

    // The list was lost, the core still has the requests: they come back, once, and are no friends anywhere.
    let writes = storage.writes
    let asking = ["ada", "ben", "cleo"].map { YoContact(user: $0, handles: [$0.uppercased()], accepted: $0 == "cleo") }
    friends.restoreRequests(["ada", "ben", "cleo", "dan"], from: asking, had: ["ben"])
    friends.restoreRequests(["ada"], from: asking, had: [])
    check(friends.all.filter { $0.user == "ada" }.map(\.request) == [true], "an open request stayed lost, or came twice")
    check(!friends.all.contains { $0.user == "ben" }, "declined while the contacts were read, back again")
    check(!friends.all.contains { ["cleo", "dan"].contains($0.user) }, "said yes to, or no contact: no request")
    check(storage.writes == writes, "a request was kept as a friend: \(storage.writes)")

    // A name typed here is this person's, also where the core knows whose it is first.
    friends.add("MIA")
    friends.spell([YoContact(user: "mia", handles: ["Mia"])])
    check(storage.kept.contains("mia"), "typed here, not kept")

    // This person's own changes are written as before.
    stores([])
    friends.reset()
    storage.kept = []
    friends.add("NOAH", user: "noah")
    check(storage.kept == ["noah"], "added here, not kept")
    friends.remove(friends.all[0])
    check(storage.kept.isEmpty, "removed here, still kept")
    friends.add("LEO", user: "leo")
    check(storage.kept == ["leo"], "added here, not kept")

    // A new group begins without the last Yo of one of its name before it; a name still on the list keeps its own.
    friends.takeGroups([YoGroup(id: "g1", name: "TEAM")])
    friends.takeGroups([YoGroup(id: "g1", name: "TEAM")])
    check(Stats.forgotten == ["TEAM"], "forgotten once: \(Stats.forgotten)")
    friends.takeGroups([YoGroup(id: "g1", name: "TEAM", left: true)])
    friends.takeGroups([YoGroup(id: "g2", name: "TEAM")])
    check(Stats.forgotten == ["TEAM", "TEAM"], "the old group's last Yo stayed")
    friends.takeGroups([YoGroup(id: "g2", name: "TEAM"), YoGroup(id: "g3", name: "LEO")])
    check(!Stats.forgotten.contains("LEO"), "a friend of that name lost theirs")
    print("arrived friends: ok")
  }
}
