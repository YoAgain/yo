// What Inbox.sendNow needs around it, for list-send.sh.
import Foundation

enum YoError: Error { case Network, Save, NotOnYo, Blocked, GroupEmpty, Outdated, Held, Unconfirmed, Replaced, Refused(status: UInt16) }
enum ProductText: Sendable { case notSent, notOnYo, blocked, needsUpdate, confirmNewKey, confirmKey, groupEmpty, waitingToSend }
enum ProductLanguage { case english }
enum ProductProblem { case noConnection, notOnYo, blocked, failed, waiting }
struct ProductWait: Equatable, Sendable { let text: ProductText, short: ProductText, queued: Bool }
enum SendTarget: Sendable { case group(id: String), contact(id: String) }
enum MessageKind: Sendable { case yo }
func productText(text: ProductText, lang: ProductLanguage) -> String { "\(text)" }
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
  case .Network, .Save, .Refused(429): ProductWait(text: .waitingToSend, short: .waitingToSend, queued: false)
  default: productWaitOf(error: error)
  }
}
func retryLater(error: YoError) -> Bool {
  switch error {
  case .Network, .Save, .Refused(429): true
  default: false
  }
}

struct YoEvent: Sendable {}
struct YoContact: Sendable { var user = "", handles: [String] = [] }
final class YoClient: Sendable {
  let error: YoError?
  /// Taken by the core, the hub's limit on: it waits in the outbox. `waits`: the same with no banner asked for.
  let queued: Bool, waits: Bool
  init(_ error: YoError?, queued: Bool = false, waits: Bool = false) {
    (self.error, self.queued, self.waits) = (error, queued, waits)
  }
  func send(target: SendTarget, kind: MessageKind) throws -> [YoEvent] { if let error { throw error }; return [] }
  func contact(user: String) throws -> YoContact { YoContact(user: user) }
  func waiting() -> UInt32 { queued || waits ? 1 : 0 }
  func waitingUnheld() -> UInt32 { queued || waits ? 1 : 0 }
  func sendWaits(target: SendTarget) -> ProductWait? {
    waits || queued ? ProductWait(text: .waitingToSend, short: .waitingToSend, queued: true) : nil
  }
}
enum Hub { static func run<T: Sendable>(_ work: @Sendable () throws -> T) async throws -> T { try work() } }
enum Perf {
  static func timed<T>(_ name: String, _ work: () throws -> T) rethrows -> T { try work() }
  static func mark(_ name: String) {}
}
enum ContactPages {
  static func forEvents(_ events: [YoEvent], excluding: [String] = [], client: YoClient) throws -> [YoContact] { [] }
  static func contact(_ client: YoClient, where found: (YoContact) -> Bool) throws -> YoContact? { nil }
}
enum Username { static func skeleton(_ name: String) -> String { name } }
@MainActor enum Stats { static var sent = 0; static func sentYo(to name: String, at: Date) { sent += 1 } }
@MainActor final class Problems {
  static let shared = Problems()
  var told: [ProductProblem] = [], waiting = 0
  func report(_ problem: ProductProblem, retry: @escaping () -> Void) {
    told.append(problem)
    if problem == .waiting { waiting += 1 }
  }
  static func problem(of error: Error) -> ProductProblem { if case YoError.Network = error { .noConnection } else { .failed } }
}
struct Friend { let name: String, user: String?, group: String? }
@MainActor final class Friends {
  var gone = 0
  func friend(user: String, handles: [String]) -> Friend { Friend(name: user, user: user, group: nil) }
  func markGone(_ contacts: [YoContact]) { gone += 1 }
}
@MainActor final class AccountStore {
  var client: YoClient?, replacedOnce = false
  init(_ client: YoClient) { self.client = client }
  func replaced(_ client: YoClient) { replacedOnce = true }
}
@MainActor final class Inbox {
  static let groupEmpty = "\(ProductText.groupEmpty)", requestWaiting = "\(ProductText.waitingToSend)"
  static let confirmNewKey = "\(ProductText.confirmNewKey)"
  var lastProblem: ProductProblem?, kept = 0, delivers = 0
  func take(_ events: [YoEvent], contacts: [YoContact], client: YoClient, accounts: AccountStore, friends: Friends) async {}
  func noteContact(_ contact: YoContact, client: YoClient) {}
  var missed = false
  func keepAndRetry(_ friend: Friend, failed: Bool, accounts: AccountStore, friends: Friends) {
    kept += 1
    missed = failed
  }
  func deliverLater(accounts: AccountStore, friends: Friends) { delivers += 1 }
  func resume(accounts: AccountStore, friends: Friends) {}
  struct Undelivered { func sent(_ user: String, client: YoClient) {} }
  let undelivered = Undelivered()
}

@main @MainActor struct Check {
  static let ann = Friend(name: "ANN", user: "a1", group: nil), family = Friend(name: "#FAMILY", user: nil, group: "ab")
  static var failed = false

  static func check(_ to: Friend, _ error: YoError?, _ bar: ProductText?, problem: ProductProblem? = nil, kept: Int = 0,
    delivers: Int = 0, waits: Bool = false, line: Int = #line) async {
    let inbox = Inbox(), client = YoClient(error, waits: waits), accounts = AccountStore(client), friends = Friends()
    let said = await inbox.sendNow(to: to, client: client, accounts: accounts, friends: friends)
    let replaced = if case .Replaced? = error { true } else { false }
    guard said == bar.map({ "\($0)" }), inbox.lastProblem == problem, inbox.kept == kept, inbox.delivers == delivers,
      accounts.replacedOnce == replaced, kept == 0 || inbox.missed == (bar == .notSent)
    else {
      print("FAILED line \(line): \(to.name) \(error.map { "\($0)" } ?? "sent"): \(said ?? "nil"), problem \(String(describing: inbox.lastProblem)), kept \(inbox.kept), delivers \(inbox.delivers)")
      failed = true
      return
    }
  }

  static func main() async {
    for to in [ann, family] {
      await check(to, nil, nil)
      // Taken by the core, not by the hub yet: never "Sent", told in the banner and sent again soon.
      let told = Problems.shared.waiting
      await check(to, nil, .waitingToSend, delivers: 1, waits: true)
      if Problems.shared.waiting != told + 1 { print("FAILED: no banner for \(to.name)"); failed = true }
      // In the outbox, or their new key first: said so, no banner (`lastProblem`), no second Yo kept.
      await check(to, .Held, .confirmNewKey)
      await check(to, .Unconfirmed, .confirmNewKey)
      await check(to, .Outdated, .needsUpdate, delivers: 1)
      // No network, and the core has it not: kept, it waits and goes by itself; its bar never says "Not Sent".
      await check(to, .Network, .waitingToSend, problem: .waiting, kept: 1)
      await check(to, .Save, .waitingToSend, problem: .failed, kept: 1)
      await check(to, .Refused(status: 400), .notSent, problem: .failed)
      await check(to, .Replaced, .notSent)
      // Past the hub's limit (429) the core has it: the banner says it waits and it goes on by itself, no second one.
      let inbox = Inbox(), client = YoClient(nil, queued: true), accounts = AccountStore(client)
      Problems.shared.told = []
      let said = await inbox.sendNow(to: to, client: client, accounts: accounts, friends: Friends())
      if said != Inbox.requestWaiting || Problems.shared.told != [.waiting] || inbox.delivers != 1 || inbox.kept != 0 {
        print("FAILED \(to.name) past the limit: \(said ?? "nil") \(Problems.shared.told) \(inbox.delivers) \(inbox.kept)")
        failed = true
      }
      // Not queued (a name only): kept here, it waits all the same.
      await check(to, .Refused(status: 429), .waitingToSend, problem: .failed, kept: 1)
    }
    await check(ann, .NotOnYo, .notOnYo, problem: .notOnYo)
    await check(ann, .Blocked, .blocked, problem: .blocked)
    await check(family, .GroupEmpty, .groupEmpty)
    if failed { exit(1) }
    print("list-send: ok")
  }
}
