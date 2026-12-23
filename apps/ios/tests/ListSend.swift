// What Inbox.send and the Yos it keeps need around them, for list-send.sh.
import Foundation

enum YoError: Error { case Network, Save, Clock, Closed, NotOnYo, Blocked, GroupEmpty, Outdated, Held, Unconfirmed, Replaced, Refused(status: UInt16) }
enum ProductText: Sendable { case notSent, notOnYo, blocked, needsUpdate, confirmNewKey, confirmKey, groupEmpty, waitingToSend }
enum ProductLanguage { case english }
enum ProductProblem { case noConnection, notOnYo, blocked, failed, waiting, notSent }
struct ProductWait: Equatable, Sendable { let text: ProductText, short: ProductText, queued: Bool }
enum SendTarget: Sendable { case group(id: String), contact(id: String) }
enum MessageKind: Sendable { case yo }
func productText(text: ProductText, lang: ProductLanguage) -> String { "\(text)" }
func productWaitToSend() -> ProductWait { ProductWait(text: .waitingToSend, short: .waitingToSend, queued: true) }
func productWaitOf(error: YoError) -> ProductWait? {
  switch error {
  case .Held: ProductWait(text: .confirmNewKey, short: .confirmKey, queued: true)
  case .Unconfirmed: ProductWait(text: .confirmNewKey, short: .confirmKey, queued: false)
  case .Outdated: ProductWait(text: .needsUpdate, short: .needsUpdate, queued: true)
  default: nil
  }
}
func productMediaWaitOf(error: YoError) -> ProductWait? {
  switch error {
  case .Network, .Save, .Refused(429), .Refused(503): ProductWait(text: .waitingToSend, short: .waitingToSend, queued: false)
  default: productWaitOf(error: error)
  }
}
func retryLater(error: YoError) -> Bool {
  switch error {
  case .Network, .Save, .Clock, .Refused(429), .Refused(503): true
  default: false
  }
}

struct YoEvent: Sendable {}
struct YoContact: Sendable { var user = "", handles: [String] = [] }
/// The core and its hub: what it took stays over a restart (`Core.taken`), a number only once.
final class Core: @unchecked Sendable {
  let lock = NSLock()
  var taken: [String] = [], error: YoError?, asked = 0
  /// Yo ends right after it took one: nobody hears of it.
  var endsAfter = false
  func take(_ number: String?) throws -> Bool {
    lock.lock()
    defer { lock.unlock() }
    asked += 1
    if let error { throw error }
    if let number, taken.contains(number) { return false }
    taken.append(number ?? UUID().uuidString)
    return true
  }
}
final class YoClient: Sendable {
  let core = Core()
  /// Taken by the core, not by the hub yet: it waits in the outbox.
  let waits: Bool
  init(_ error: YoError? = nil, waits: Bool = false) {
    self.waits = waits
    core.error = error
  }
  func send(target: SendTarget, kind: MessageKind) throws -> [YoEvent] { _ = try core.take(nil); return [] }
  func contact(user: String) throws -> YoContact { YoContact(user: user) }
  func waiting() -> UInt32 { waits ? 1 : 0 }
  func waitingUnheld() -> UInt32 { waits ? 1 : 0 }
  func sendWaits(target: SendTarget) -> ProductWait? { waits ? productWaitToSend() : nil }
}
final class YoUndelivered: Sendable {
  func sendNumbered(target: SendTarget, kind: MessageKind, number: String, client: YoClient) throws -> [YoEvent]? {
    try client.core.take(number) ? [] : nil
  }
}
enum Hub {
  /// Off the main thread and back, as the app's.
  static func run<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T { try await Task.detached { try work() }.value }
}
enum Perf {
  static func timed<T>(_ name: String, _ work: () throws -> T) rethrows -> T { try work() }
  static func mark(_ name: String) {}
}
enum ContactPages {
  static func forEvents(_ events: [YoEvent], excluding: [String] = [], client: YoClient) throws -> [YoContact] { [] }
  static func contact(_ client: YoClient, where found: (YoContact) -> Bool) throws -> YoContact? { nil }
}
enum Username { static func skeleton(_ name: String) -> String { name } }
@MainActor enum Stats { static func sentYo(to name: String, at: Date) {} }
@MainActor final class Problems {
  static let shared = Problems()
  var told: [ProductProblem] = []
  func report(_ problem: ProductProblem, retry: (@MainActor () -> Void)?) { told.append(problem) }
  static func problem(of error: Error) -> ProductProblem { if case YoError.Network = error { .noConnection } else { .failed } }
}
struct Friend {
  let name: String, user: String?, group: String?
  let key = UUID()
  var target: String { group.map { "group:\($0)" } ?? user ?? name }
}
@MainActor final class Friends {
  var all: [Friend]
  init(_ all: [Friend]) { self.all = all }
  func friend(user: String, handles: [String]) -> Friend { Friend(name: user, user: user, group: nil) }
  func markGone(_ contacts: [YoContact]) {}
}
@MainActor final class AccountStore {
  struct Account { let userID: String }
  var client: YoClient?, account: Account? = Account(userID: "me"), replacedOnce = false
  /// The client opened when the one here closed.
  var next: YoClient?
  init(_ client: YoClient) { self.client = client }
  func replaced(_ client: YoClient) { replacedOnce = true }
  func reopenClosed() async -> Bool {
    guard let next else { return false }
    (client, self.next) = (next, nil)
    return true
  }
  func clientSoon(seconds: Int, while still: () -> Bool = { true }) async -> YoClient? { client }
}
@MainActor final class UndeliveredYos {
  func sent(_ user: String, client: YoClient) async {}
  func numbers(_ client: YoClient) async -> YoUndelivered? { YoUndelivered() }
}
/// The defaults, over Yo's end.
final class Kept: @unchecked Sendable {
  static let disk = Kept()
  var values: [String: Any] = [:]
  func dictionary(forKey key: String) -> [String: Any]? { values[key] as? [String: Any] }
  func set(_ value: Any, forKey key: String) { values[key] = value }
  func removeObject(forKey key: String) { values[key] = nil }
}

@main @MainActor struct Check {
  static let ann = Friend(name: "ANN", user: "a1", group: nil), family = Friend(name: "#FAMILY", user: nil, group: "ab")
  static let ben = Friend(name: "BEN", user: "b1", group: nil)
  static var failed = false

  static func expect(_ good: Bool, _ what: String, line: Int = #line) {
    if !good { print("FAILED line \(line): \(what)"); failed = true }
  }
  static func until(_ what: String, line: Int = #line, _ done: () -> Bool) async {
    for _ in 0..<400 where !done() { try? await Task.sleep(for: .milliseconds(10)) }
    expect(done(), what, line: line)
  }
  static var kept: Int { KeptYos.all.values.reduce(0, +) }

  /// Yo since it started, with what an earlier one left on the disk.
  @MainActor final class App {
    let inbox = Inbox(), accounts: AccountStore, friends = Friends([ann, family, ben])
    var said: [String] = []
    var core: Core { accounts.client!.core }
    init(_ client: YoClient) {
      accounts = AccountStore(client)
      Problems.shared.told = []
      inbox.keptEnded = { [unowned self] friend, words in self.said.append("\(friend.name) \(words ?? "sent")") }
    }
    func send(_ to: Friend) async -> String? { await inbox.send(to: to, accounts: accounts, friends: friends) }
    func opened() { inbox.resendKept(from: true, accounts: accounts, friends: friends) }
    func tapped() { inbox.resume(accounts: accounts, friends: friends) }
    func over() { inbox.resending?.cancel() }
  }

  static func check(_ to: Friend, _ error: YoError?, _ bar: ProductText?, problem: ProductProblem? = nil, kept: Int = 0,
    delivers: Int = 0, waits: Bool = false, line: Int = #line) async {
    Kept.disk.values = [:]
    let app = App(YoClient(error, waits: waits))
    let said = await app.send(to)
    let told = Problems.shared.told
    expect(said == bar.map { "\($0)" } && told == (problem.map { [$0] } ?? []) && self.kept == kept && app.inbox.delivers == delivers,
      "\(to.name) \(error.map { "\($0)" } ?? "sent"): \(said ?? "nil"), told \(told), kept \(self.kept), delivers \(app.inbox.delivers)", line: line)
    expect(app.inbox.unsentBars == (kept > 0 && bar == .notSent ? [to.key] : []), "\(to.name): the bar asks", line: line)
    if case .Replaced? = error { expect(app.accounts.replacedOnce, "replaced", line: line) }
    app.over()
  }

  static func main() async {
    for to in [ann, family] {
      await check(to, nil, nil)
      // Taken by the core, not by the hub yet (its limit too): never "Sent", told in the banner and sent again soon.
      await check(to, nil, .waitingToSend, problem: .waiting, delivers: 1, waits: true)
      // In the outbox, or their new key first: said so, no banner, no second Yo kept.
      await check(to, .Held, .confirmNewKey)
      await check(to, .Unconfirmed, .confirmNewKey)
      await check(to, .Outdated, .needsUpdate, delivers: 1)
      // No network, and the core has it not: kept, it waits and goes by itself; its bar never says "Not Sent".
      await check(to, .Network, .waitingToSend, problem: .waiting, kept: 1)
      await check(to, .Save, .waitingToSend, problem: .failed, kept: 1)
      await check(to, .Clock, .notSent, problem: .failed, kept: 1)
      await check(to, .Refused(status: 400), .notSent, problem: .failed)
      await check(to, .Closed, .notSent, problem: .failed)
      await check(to, .Replaced, .notSent, problem: .notSent)
      // Not queued (a name only) with the hub's limit or the hub away: kept here, it waits all the same.
      await check(to, .Refused(status: 429), .waitingToSend, problem: .failed, kept: 1)
      await check(to, .Refused(status: 503), .waitingToSend, problem: .failed, kept: 1)
    }
    await check(ann, .NotOnYo, .notOnYo, problem: .notOnYo)
    await check(ann, .Blocked, .blocked, problem: .blocked)
    await check(family, .GroupEmpty, .groupEmpty)

    await goesOnce()
    await refusedLater()
    await beforeTheFirst()
    await failedStays()
    await openedAgain()
    await signedOut()
    if failed { exit(1) }
    print("list-send: ok")
  }

  /// Three wait. The network comes, Yo ends in any of the tries, a tap comes meanwhile: three went, none is kept.
  static func goesOnce() async {
    for ends in 0...3 {
      Kept.disk.values = [:]
      let app = App(YoClient(.Network)), core = app.core
      for _ in 0..<3 { _ = await app.send(ann) }
      expect(kept == 3, "three kept: \(kept)")
      app.over()
      // Yo ended after the core took `ends` of them and before the last was heard of: that one is on the disk still.
      if ends > 0 {
        for n in 1...ends {
          let number = KeptYos.number(ann.key)
          core.error = nil
          _ = try? core.take(number)
          if n < ends { KeptYos.done(ann.key) }
        }
      }
      let next = App(YoClient())
      next.core.taken = core.taken
      next.opened()
      next.tapped()  // and a tap on top
      next.inbox.reconnect()
      await until("all went") { kept == 0 && next.inbox.unsent.isEmpty }
      expect(next.core.taken.count == 3, "\(ends) before Yo ended: \(next.core.taken.count) went")
      expect(next.said.allSatisfy { $0 == "ANN sent" } && next.said.count == 4 - max(ends, 1), "told: \(next.said)")
    }
  }

  /// Kept without a network, then refused for good: the bar and the banner say so, as after a tap; nothing is kept.
  static func refusedLater() async {
    let ends: [(Friend, YoError, String, [ProductProblem])] = [
      (ann, .Refused(status: 400), "ANN notSent", [.failed]), (ann, .NotOnYo, "ANN notOnYo", [.notOnYo]),
      (ann, .Blocked, "ANN blocked", [.blocked]), (family, .GroupEmpty, "#FAMILY groupEmpty", []),
      (ann, .Outdated, "ANN needsUpdate", []),
    ]
    for (to, error, says, problems) in ends {
      Kept.disk.values = [:]
      let app = App(YoClient(.Network))
      _ = await app.send(to)
      Problems.shared.told = []
      app.core.error = error
      app.inbox.reconnect()
      await until("told: \(error)") { app.said == [says] }
      expect(Problems.shared.told == problems && kept == 0, "\(error): \(Problems.shared.told), kept \(kept)")
    }
    // A failure to try again that the core calls no wait (here the clock): it stays, and the bar asks.
    Kept.disk.values = [:]
    let app = App(YoClient(.Network))
    _ = await app.send(ann)
    app.core.error = .Clock
    app.inbox.reconnect()
    await until("the bar asks") { app.inbox.unsentBars == [ann.key] }
    expect(kept == 1, "kept")
    app.core.error = .Network
    app.tapped()
    await until("it waits") { app.inbox.unsentBars.isEmpty && app.said.last == "ANN waitingToSend" }
    app.core.error = nil
    app.inbox.reconnect()
    await until("went") { kept == 0 && app.core.taken.count == 1 }
  }

  /// One kept before a restart, another tapped before the list looked: both go.
  static func beforeTheFirst() async {
    Kept.disk.values = [:]
    let before = App(YoClient(.Network))
    _ = await before.send(ann)
    before.over()
    let app = App(YoClient(.Network))
    _ = await app.send(ann)
    app.opened()
    app.core.error = nil
    app.inbox.reconnect()
    await until("both went") { kept == 0 }
    expect(app.core.taken.count == 2, "both: \(app.core.taken.count)")
  }

  /// One failed on this phone, the next has no network: the bar goes on asking.
  static func failedStays() async {
    Kept.disk.values = [:]
    let app = App(YoClient(.Clock))
    _ = await app.send(ann)
    app.core.error = .Network
    _ = await app.send(ann)
    expect(app.inbox.unsentBars == [ann.key], "\"Not Sent\" taken back")
    app.over()
  }

  /// The client closed under a Yo, tapped or kept, and opened again: it goes with the new one, never "Not Sent".
  static func openedAgain() async {
    Kept.disk.values = [:]
    var app = App(YoClient(.Closed))
    app.accounts.next = YoClient()
    let said = await app.send(ann)
    expect(said == "waitingToSend" && Problems.shared.told == [.waiting], "tapped: \(said ?? "nil") \(Problems.shared.told)")
    app.inbox.reconnect()
    await until("the tapped one went") { kept == 0 && app.core.taken.count == 1 }

    app = App(YoClient(.Network))
    for _ in 0..<2 { _ = await app.send(ann) }
    app.core.error = .Closed
    app.accounts.next = YoClient()
    app.inbox.reconnect()
    await until("closed under them") { app.accounts.next == nil }
    app.inbox.reconnect()
    await until("the kept ones went") { kept == 0 && app.core.taken.count == 2 }
    expect(app.said == ["ANN sent", "ANN sent"], "told: \(app.said)")
    // None for a moment (it opens): kept on, and gone once it is there.
    app = App(YoClient(.Network))
    _ = await app.send(ann)
    let client = app.accounts.client
    app.accounts.client = nil
    app.inbox.reconnect()
    await until("stopped") { app.inbox.resending == nil }
    expect(kept == 1, "kept meanwhile")
    client?.core.error = nil
    app.accounts.client = client
    app.opened()
    await until("went") { kept == 0 && client?.core.taken.count == 1 }
  }

  /// Signed out, out of the group, or removed: nothing goes any more, and nothing is left.
  static func signedOut() async {
    for way in 0..<3 {
      Kept.disk.values = [:]
      let app = App(YoClient(.Network))
      _ = await app.send(family)
      let asked = app.core.asked
      switch way {
      case 0: (app.accounts.account = nil, app.inbox.forgetMedia()).1
      case 1: app.inbox.dropUnsent(to: [family.target])
      default: app.friends.all.removeAll { $0.key == family.key }
      }
      app.core.error = nil
      app.inbox.reconnect()
      await until("nothing kept (\(way))") { kept == 0 && app.inbox.unsent.isEmpty }
      try? await Task.sleep(for: .milliseconds(50))
      expect(app.core.asked == asked && app.said.isEmpty, "\(way): \(app.core.asked - asked) more, \(app.said)")
      expect((Kept.disk.dictionary(forKey: "yos.kept.numbers") ?? [:]).isEmpty, "a number left (\(way))")
      app.over()
    }
  }
}
