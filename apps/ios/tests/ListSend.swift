// What Inbox.send and the Yos it keeps need around them, for list-send.sh. Time passes at once, all on the main thread.
import Foundation

/// The app's tasks and continuations, counted (`Time.calm`).
@MainActor struct CheckedContinuation<T, Failure: Error> {
  let real: _Concurrency.CheckedContinuation<Void, Never>
  func resume() {
    Time.parked -= 1
    real.resume()
  }
}
@MainActor func withCheckedContinuation(_ body: (CheckedContinuation<Void, Never>) -> Void) async {
  Time.parked += 1
  await _Concurrency.withCheckedContinuation { body(CheckedContinuation(real: $0)) }
}
@MainActor final class Task<Success, Failure: Error> {
  nonisolated(unsafe) private var real: _Concurrency.Task<Void, Never>?
  private var result: Success?
  private var waiting: [CheckedContinuation<Void, Never>] = []
  private init(made: Void) {}
  nonisolated func cancel() { real?.cancel() }
}
extension Task where Failure == Never {
  @discardableResult convenience init(@_implicitSelfCapture _ work: @escaping @MainActor () async -> Success) {
    self.init(made: ())
    Time.live += 1
    real = _Concurrency.Task { @MainActor in
      result = await work()
      for one in waiting { one.resume() }
      waiting = []
      Time.live -= 1
    }
  }
  var value: Success {
    get async {
      if result == nil { await withCheckedContinuation { waiting.append($0) } }
      return result!
    }
  }
}
extension Task where Success == Never, Failure == Never {
  nonisolated static var isCancelled: Bool { _Concurrency.Task<Never, Never>.isCancelled }
}

/// The clock. A wait ends as the time is moved on (`pass`), or when it is cancelled.
@MainActor enum Time {
  static var now = 1e9
  /// The phone's clock is off by this.
  static var off = 0.0
  static var date: Date { Date(timeIntervalSince1970: now + off) }
  private struct Wait { let at: Double, order: Int, end: CheckedContinuation<Void, Never> }
  private static var waits: [Int: Wait] = [:]
  private static var order = 0
  /// Those of a Yo that ended: never over.
  private static var over: [CheckedContinuation<Void, Never>] = []

  static func sleep(for length: Duration) async throws {
    guard !Task.isCancelled else { throw CancellationError() }
    order += 1
    let id = order, at = now + Double(length.components.seconds) + Double(length.components.attoseconds) / 1e18
    await withTaskCancellationHandler {
      await withCheckedContinuation { waits[id] = Wait(at: at, order: id, end: $0) }
    } onCancel: { MainActor.assumeIsolated { waits.removeValue(forKey: id)?.end.resume() } }
    if Task.isCancelled { throw CancellationError() }
  }
  static func never() async { await withCheckedContinuation { over.append($0) } }
  /// Yo ends: nothing of it goes on.
  static func endAll() {
    over += waits.values.map(\.end)
    waits = [:]
  }

  /// Tasks begun and not over, and those of them that wait for something: a real one's next step may come by way of
  /// another thread, and time could move on while it is on its way.
  static var live = 0, parked = 0
  /// Until nothing more happens by itself.
  static func calm() async {
    var left = 50_000_000
    while live != parked {
      await _Concurrency.Task<Never, Never>.yield()
      left -= 1
      if left == 0 { fatalError("a loop without a pause") }
    }
  }
  /// True: `stop` came. More than `most` waits: a loop without a pause.
  @discardableResult static func pass(_ seconds: Double, most: Int = 200_000, stop: () -> Bool = { false }) async -> Bool {
    let end = now + seconds
    var left = most
    while true {
      await calm()
      if stop() { return true }
      guard let next = waits.min(by: { ($0.value.at, $0.key) < ($1.value.at, $1.key) }), next.value.at <= end else { break }
      left -= 1
      if left == 0 { fatalError("a loop without a pause") }
      now = max(now, next.value.at)
      waits.removeValue(forKey: next.key)?.end.resume()
    }
    now = end
    return false
  }
}

enum YoError: Error { case Save(message: String), Network, Clock, Closed, NotOnYo, Blocked, GroupEmpty, Outdated, Held, Unconfirmed, Replaced, Refused(status: UInt16) }
enum ProductText: Sendable { case notSent, notOnYo, blocked, needsUpdate, confirmNewKey, confirmKey, groupEmpty, waitingToSend }
enum ProductLanguage { case english }
enum ProductProblem { case noConnection, serverUnreachable, tooManyTries, notOnYo, blocked, failed, waiting, notSent, wrongClock, storageFull }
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
func yoGoesLater(error: YoError) -> Bool {
  switch error {
  case .Network, .Clock, .Closed, .Refused(429), .Refused(503): true
  case .Save("Busy"), .Save("the turn on the state ended"), .Save("Full"): true
  default: false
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
@MainActor final class Core {
  var taken: [String] = [], error: YoError?, asked = 0
  /// Taken, not at the hub yet.
  var outbox: [String] = []
  /// What else happens with one (`Fuzz`), after it is known to be new. False: it stays in the outbox.
  var hub: ((SendTarget, String) throws -> Bool)?
  var delivers: (() throws -> Void)?
  /// Its file does not read.
  var unreadable = false

  func take(_ target: SendTarget, _ number: String?) throws -> Bool {
    if Hub.ended { throw YoError.Closed }
    asked += 1
    if let error { throw error }
    if let number, taken.contains(number) { return false }
    let number = number ?? UUID().uuidString
    if try hub?(target, number) == false { outbox.append(number) }
    taken.append(number)
    return true
  }
}
final class YoClient: Sendable {
  let core: Core
  /// Taken by the core, not by the hub yet: it waits in the outbox.
  let waits: Bool
  @MainActor var closed: Bool { get { shut.on } set { shut.on = newValue } }
  @MainActor final class Shut { var on = false }
  let shut: Shut
  @MainActor init(_ error: YoError? = nil, waits: Bool = false, core: Core? = nil) {
    self.waits = waits
    self.core = core ?? Core()
    shut = Shut()
    if let error { self.core.error = error }
  }
  func open<T: Sendable>(_ work: @MainActor (Core) throws -> T) throws -> T {
    try MainActor.assumeIsolated {
      if closed { throw YoError.Closed }
      return try work(core)
    }
  }
  func send(target: SendTarget, kind: MessageKind) throws -> [YoEvent] { try open { _ = try $0.take(target, nil); return [] } }
  func deliver() throws -> [YoEvent] { try open { try $0.delivers?(); return [] } }
  func contact(user: String) throws -> YoContact { YoContact(user: user) }
  func waiting() -> UInt32 { MainActor.assumeIsolated { waits ? 1 : UInt32(core.outbox.count) } }
  func waitingUnheld() -> UInt32 { waiting() }
  func sendWaits(target: SendTarget) -> ProductWait? { waiting() > 0 ? productWaitToSend() : nil }
}
final class YoUndelivered: Sendable {
  func sendNumbered(target: SendTarget, kind: MessageKind, number: String, client: YoClient) throws -> [YoEvent]? {
    try client.open {
      Check.expect(NotSentYet.shared.sending > 0, "asked for while \"Yo Not Sent Yet\" may come")
      return try $0.take(target, number) ? [] : nil
    }
  }
  func hasTap(number: String, client: YoClient) -> Bool { (try? client.open { $0.taken.contains(number) }) == true }
}
enum HubTransport { static let unsupported = false; nonisolated(unsafe) static var lost = 0 }
@MainActor enum Hub {
  /// How long the way there and back takes (`Fuzz`).
  static var way: () -> (Double, Double) = { (0.001, 0) }
  /// Yo ended in it.
  static var ended = false
  /// When the one at work now began.
  static var started = 0.0
  static func run<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
    let (there, back) = way(), began = Time.now
    try? await Time.sleep(for: .seconds(there))
    if ended { await Time.never() }
    started = began
    let result = Result { try work() }
    if ended { await Time.never() }
    if back > 0 { try? await Time.sleep(for: .seconds(back)) }
    if ended { await Time.never() }
    return try result.get()
  }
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
@MainActor enum Stats {
  static var went: Set<String> = []
  static func sentYo(to name: String, at: Date) { went.insert(name) }
  static func lastSent(to name: String) -> Date? { went.contains(name) ? Time.date : nil }
}
@MainActor final class Problems {
  static let shared = Problems()
  var told: [ProductProblem] = []
  /// What stays said.
  var standing: ProductProblem?
  func report(_ problem: ProductProblem, stays: Bool = false, retry: (@MainActor () -> Void)?) {
    told.append(problem)
    if stays { standing = problem }
  }
  func resolve(_ problem: ProductProblem) { if standing == problem { standing = nil } }
  static func ofPhone(_ problem: ProductProblem) -> Bool { problem == .wrongClock || problem == .storageFull }
  static func problem(of error: Error) -> ProductProblem {
    switch error {
    case YoError.Network: .noConnection
    case YoError.Clock: .wrongClock
    case YoError.Save("Full"): .storageFull
    case YoError.Refused(429): .tooManyTries
    case YoError.Refused(503): .serverUnreachable
    default: .failed
    }
  }
}
struct Friend {
  let name: String, user: String?, group: String?
  /// The same in each run: what goes first is by it.
  let key: UUID
  init(name: String, user: String?, group: String?) {
    (self.name, self.user, self.group) = (name, user, group)
    let bytes = Array((name + "                ").utf8.prefix(16))
    key = bytes.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
  }
  var target: String { group.map { "group:\($0)" } ?? user ?? name }
}
@MainActor final class Friends {
  var all: [Friend]
  init(_ all: [Friend]) { self.all = all }
  func friend(user: String, handles: [String]) -> Friend { Friend(name: user, user: user, group: nil) }
  func markGone(_ contacts: [YoContact]) {}
}
@MainActor final class AccountStore {
  struct Account { let userID: Data }
  var client: YoClient?, account: Account? = Account(userID: Data("me".utf8)), replacedOnce = false
  /// The client opened when the one here closed.
  var next: YoClient?
  init(_ client: YoClient) { self.client = client }
  var signOut: (@MainActor (YoClient) -> Void)?
  func replaced(_ client: YoClient) { replacedOnce = true; signOut?(client) }
  /// How it goes (`Fuzz`).
  var opens: (@MainActor () async -> Bool)?
  func reopenClosed() async -> Bool {
    if let opens { return await opens() }
    guard let next else { return false }
    (client, self.next) = (next, nil)
    return true
  }
  func clientSoon(seconds: Int, while still: () -> Bool = { true }) async -> YoClient? {
    for _ in 0..<seconds * 10 where client == nil && still() { try? await Time.sleep(for: .milliseconds(100)) }
    return client
  }
}
@MainActor final class UndeliveredYos {
  func sent(_ user: String, client: YoClient) async {}
  func numbers(_ client: YoClient) async -> YoUndelivered? { client.core.unreadable ? nil : YoUndelivered() }
}
/// The disk, over Yo's end.
@MainActor enum Disk {
  static let folder = URL(fileURLWithPath: "/disk")
  static var files: [String: Data] = [:]
  /// What a write meets.
  static var error: Error?
  static let noRoom = NSError(domain: NSPOSIXErrorDomain, code: 28)
  /// Before and after a write (`Fuzz`): false, Yo ended there.
  static var alive: () -> Bool = { true }
  static func write(_ data: Data, to file: URL) throws {
    guard alive() else { return }
    if let error { throw error }
    files[file.path] = data
    _ = alive()
  }
  static func read(_ file: URL) throws -> Data {
    guard let data = files[file.path] else { throw CocoaError(.fileReadNoSuchFile) }
    return data
  }
  static func fileExists(atPath path: String) -> Bool { files[path] != nil }
  static func removeItem(at file: URL) throws {
    guard alive() else { return }
    files[file.path] = nil
    _ = alive()
  }
  static func wipe() { Stats.went = []; (error, files, Kept.disk.values, Kept.disk.saved) = (nil, [:], [:], [:]) }
}
/// The defaults: they never tell what did not reach the disk.
@MainActor final class Kept {
  static let disk = Kept()
  var values: [String: Any] = [:], saved: [String: Any] = [:]
  func dictionary(forKey key: String) -> [String: Any]? { values[key] as? [String: Any] }
  func set(_ value: Any?, forKey key: String) {
    guard Disk.alive() else { return }
    values[key] = value
    if Disk.error == nil { saved = values }
    _ = Disk.alive()
  }
  func removeObject(forKey key: String) { if values[key] != nil { set(nil, forKey: key) } }
}
enum MediaStorage {
  static func directory(_ name: String) -> URL { URL(fileURLWithPath: "/disk/\(name)") }
  /// The phone has no room, whatever SQLite says of it.
  @MainActor static var noRoom = false
  @MainActor static func isFull(for error: any Error) async -> Bool {
    if case YoError.Save(let what) = error { what == "Full" || noRoom } else { false }
  }
}
/// Its notification: tests/not-sent-yet.sh.
@MainActor enum NotSentYet {
  static let shared = Nothing()
  @MainActor final class Nothing {
    func isSure(_: String, untried: Bool = false) -> Bool { false }
    func changed() {}
    /// Tries that began and have not ended, and how the others did.
    var sending = 0, ends: [Bool?] = []
    func before(_: String) async { sending += 1 }
    func tried(_: String, failed: Bool?) { (sending, ends) = (sending - 1, ends + [failed]) }
  }
}
/// Background time: tests/send-time.sh.
@MainActor enum SendTime {
  static let shared = Through()
  @MainActor final class Through {
    func during<T>(_ work: @MainActor () async throws -> T) async rethrows -> T { try await work() }
  }
}

@main @MainActor struct Check {
  static let ann = Friend(name: "ANN", user: "a1", group: nil), family = Friend(name: "#FAMILY", user: nil, group: "ab")
  static let ben = Friend(name: "BEN", user: "b1", group: nil)
  static var failed = false

  static func expect(_ good: Bool, _ what: String, line: Int = #line) {
    if !good { print("FAILED line \(line): \(what)"); failed = true }
  }
  static func until(_ what: String, line: Int = #line, _ done: () -> Bool) async {
    for _ in 0..<400 where !done() { await Time.pass(0.01) }
    expect(done(), what, line: line)
  }
  /// On the disk.
  static var kept: Int { Inbox.keptOnDisk() }

  /// Yo since it started, with what an earlier one left on the disk.
  @MainActor final class App {
    let inbox = Inbox(), accounts: AccountStore, friends = Friends([ann, family, ben])
    var said: [String] = []
    var core: Core { accounts.client!.core }
    init(_ client: YoClient) {
      accounts = AccountStore(client)
      Problems.shared.told = []
      Problems.shared.standing = nil
      inbox.keptEnded = { [weak self] friend, words in self?.said.append("\(friend.name) \(words ?? "sent")") }
    }
    func send(_ to: Friend) async -> String? {
      var end: String??
      Task { end = .some(await inbox.send(to: to, accounts: accounts, friends: friends)) }
      for _ in 0..<1000 where end == nil { await Time.pass(0.01) }
      return end ?? "no end"
    }
    func opened() { inbox.resendKept(from: true, accounts: accounts, friends: friends) }
    func tapped() { inbox.resume(accounts: accounts, friends: friends) }
    /// Yo ends.
    func over() async {
      Hub.ended = true
      await Time.calm()
      Time.endAll()
      Hub.ended = false
    }
  }

  static func check(_ to: Friend, _ error: YoError?, _ bar: ProductText?, problem: ProductProblem? = nil, kept: Int = 0,
    delivers: Int = 0, waits: Bool = false, line: Int = #line) async {
    Disk.wipe()
    let app = App(YoClient(error, waits: waits))
    let said = await app.send(to)
    let told = Problems.shared.told
    expect(said == bar.map { "\($0)" } && told == (problem.map { [$0] } ?? []) && self.kept == kept && (app.inbox.delivering != nil) == (delivers > 0),
      "\(to.name) \(error.map { "\($0)" } ?? "sent"): \(said ?? "nil"), told \(told), kept \(self.kept), delivers \(app.inbox.delivering != nil)", line: line)
    expect(app.inbox.unsentBars == (kept > 0 && bar == .notSent ? [to.key] : []), "\(to.name): the bar asks", line: line)
    if case .Replaced? = error { expect(app.accounts.replacedOnce, "replaced", line: line) }
    await app.over()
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
      await check(to, .Save(message: "Io/1"), .notSent, problem: .failed, kept: 1)
      // The state was another process's, or iOS took this one's turn on it (statedb::TURN_ENDED): soon over.
      await check(to, .Save(message: "Busy"), .waitingToSend, problem: .waiting, kept: 1)
      await check(to, .Save(message: "the turn on the state ended"), .waitingToSend, problem: .waiting, kept: 1)
      // This phone is in the way: it waits, and what to set right is said.
      await check(to, .Save(message: "Full"), .waitingToSend, problem: .storageFull, kept: 1)
      MediaStorage.noRoom = true
      await check(to, .Save(message: "Io/1"), .waitingToSend, problem: .storageFull, kept: 1)
      MediaStorage.noRoom = false
      await check(to, .Clock, .waitingToSend, problem: .wrongClock, kept: 1)
      await check(to, .Refused(status: 400), .notSent, problem: .failed, kept: 1)
      // The client closed: it goes with the next one.
      await check(to, .Closed, .waitingToSend, problem: .waiting, kept: 1)
      await check(to, .Replaced, .waitingToSend, problem: .waiting, kept: 1)
      // Not queued (a name only) with the hub's limit or the hub away: kept here, it waits all the same.
      await check(to, .Refused(status: 429), .waitingToSend, problem: .tooManyTries, kept: 1)
      await check(to, .Refused(status: 503), .waitingToSend, problem: .serverUnreachable, kept: 1)
    }
    await check(ann, .NotOnYo, .notOnYo, problem: .notOnYo)
    await check(ann, .Blocked, .blocked, problem: .blocked)
    await check(family, .GroupEmpty, .groupEmpty)

    await toldOfEachTry()
    await goesOnce()
    await refusedLater()
    await beforeTheFirst()
    await aFirstIsKeptFromTheTapOn()
    await failedStays()
    await openedAgain()
    await notOpened()
    await neverWithoutANumber()
    await endsAtAWrite()
    await signedOut()
    await notOnTheDisk()
    await whatOnlyLackedRoomGoesOnceThereIs()
    await noSecondTimeAfterAFullStorage()
    await thePhoneInTheWay()
    if !(await Fuzz.main()) { failed = true }
    if failed { exit(1) }
    print("list-send: ok")
  }

  /// The first to somebody: nothing but Yo has it until the hub said who that is. Yo ended right after the tap, it goes once.
  static func aFirstIsKeptFromTheTapOn() async {
    let way = Hub.way
    for cut in [0, 0.001, 0.02, 0.2, 0.499] {
      Disk.wipe()
      let app = App(YoClient()), core = app.core
      Hub.way = { (0.4, 0.4) }
      Task { _ = await app.inbox.send(to: ben, accounts: app.accounts, friends: app.friends) }
      await Time.pass(cut)
      await app.over()
      Hub.way = way
      let next = App(YoClient(core: core))
      next.opened()
      await Time.pass(60)
      expect(core.taken.count == 1 && kept == 0, "a first Yo, Yo ended after \(cut) s: \(core.taken.count) went, kept \(kept)")
      await next.over()
    }
  }

  /// Three wait. The network comes, Yo ends in any of the tries, a tap comes meanwhile: three went, none is kept.
  static func goesOnce() async {
    for ends in 0...3 {
      Disk.wipe()
      let app = App(YoClient(.Network)), core = app.core
      for _ in 0..<3 { _ = await app.send(ann) }
      expect(kept == 3, "three kept: \(kept)")
      await app.over()
      // Yo ended after the core took `ends` of them and before the last was heard of: that one is on the disk still.
      if ends > 0 {
        for n in 1...ends {
          let number = Inbox.nextOnDisk(ann.key)
          core.error = nil
          _ = try? core.take(.contact(id: "a1"), number)
          if n < ends { Inbox.doneOnDisk(ann.key, number) }
        }
      }
      let next = App(YoClient())
      next.core.taken = core.taken
      next.opened()
      next.tapped()  // and a tap on top
      next.inbox.reconnect()
      await until("all went") { kept == 0 && next.inbox.keptNow.isEmpty }
      expect(next.core.taken.count == 3, "\(ends) before Yo ended: \(next.core.taken.count) went")
      expect(next.said.allSatisfy { $0 == "ANN sent" } && next.said.count == 3 - ends, "told: \(next.said)")
    }
  }

  /// Kept without a network, then refused for good: the bar and the banner say so, as after a tap; nothing is kept.
  static func refusedLater() async {
    let ends: [(Friend, YoError, String, [ProductProblem])] = [
      (ann, .NotOnYo, "ANN notOnYo", [.notOnYo]),
      (ann, .Blocked, "ANN blocked", [.blocked]), (family, .GroupEmpty, "#FAMILY groupEmpty", []),
      (ann, .Outdated, "ANN needsUpdate", []),
    ]
    for (to, error, says, problems) in ends {
      Disk.wipe()
      let app = App(YoClient(.Network))
      _ = await app.send(to)
      Problems.shared.told = []
      app.core.error = error
      app.inbox.reconnect()
      await until("told: \(error)") { app.said == [says] }
      expect(Problems.shared.told == problems && kept == 0, "\(error): \(Problems.shared.told), kept \(kept)")
    }
    // Refused, or not saved now: it stays, the bar asks, and goes on asking: nothing is tried without a tap.
    for error in [YoError.Refused(status: 400), .Save(message: "Io/1")] {
      Disk.wipe()
      let app = App(YoClient(.Network))
      _ = await app.send(ann)
      app.core.error = error
      app.inbox.reconnect()
      await until("the bar asks") { app.inbox.unsentBars == [ann.key] && app.said == ["ANN notSent"] }
      expect(kept == 1, "kept")
      app.core.error = .Network
      let asked = app.core.asked
      await Time.pass(300)
      expect(app.inbox.unsentBars == [ann.key] && app.core.asked == asked, "\"Not Sent\" gone by itself")
      await app.over()
    }
    Disk.wipe()
    let app = App(YoClient(.Refused(status: 400)))
    _ = await app.send(ann)
    app.core.error = .Network
    app.tapped()
    await until("it waits") { app.inbox.unsentBars.isEmpty && app.said.last == "ANN waitingToSend" }
    app.core.error = nil
    app.inbox.reconnect()
    await until("went") { kept == 0 && app.core.taken.count == 1 }
  }

  /// One kept before a restart, another tapped before the list looked: both go.
  static func beforeTheFirst() async {
    Disk.wipe()
    let before = App(YoClient(.Network))
    _ = await before.send(ann)
    await before.over()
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
    Disk.wipe()
    let app = App(YoClient(.Save(message: "Io/1")))
    _ = await app.send(ann)
    app.core.error = .Network
    _ = await app.send(ann)
    await Time.pass(300)
    expect(app.inbox.unsentBars == [ann.key], "\"Not Sent\" taken back")
    await app.over()
  }

  /// The client closed under a Yo, tapped or kept, and opened again: it goes with the new one, never "Not Sent".
  static func openedAgain() async {
    Disk.wipe()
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
    await Time.pass(1)
    expect(kept == 1, "kept meanwhile")
    client?.core.error = nil
    app.accounts.client = client  // within one look of the app: nobody says so
    await Time.pass(35)
    expect(kept == 0 && client?.core.taken.count == 1, "went")
  }

  /// Closed, and not to be opened now: it stays, and goes once it is.
  static func notOpened() async {
    Disk.wipe()
    let app = App(YoClient(.Network))
    _ = await app.send(ann)
    app.accounts.client?.closed = true
    app.inbox.reconnect()
    await Time.pass(35)
    expect(kept == 1 && app.inbox.unsentBars.isEmpty && app.said.isEmpty, "it waits: \(kept) \(app.said)")
    app.accounts.next = YoClient()
    await Time.pass(70)
    expect(kept == 0 && app.core.taken.count == 1, "went with the next: \(app.core.taken.count)")
  }

  /// What the core has under a number never goes without one: it does not read, so it waits.
  static func neverWithoutANumber() async {
    Disk.wipe()
    let before = App(YoClient(.Network)), core = before.core
    _ = await before.send(ann)
    await before.over()
    core.error = nil
    _ = try? core.take(.contact(id: "a1"), Inbox.nextOnDisk(ann.key))  // Yo ended before it was heard
    core.unreadable = true
    let app = App(YoClient(core: core))
    app.opened()
    app.tapped()
    await Time.pass(60)
    expect(core.taken.count == 1 && kept == 1, "went without its number: \(core.taken.count)")
    core.unreadable = false
    await Time.pass(35)
    expect(core.taken.count == 1 && kept == 0, "twice: \(core.taken.count)")
  }

  /// Yo ends at any write as one of two went: each goes once.
  static func endsAtAWrite() async {
    for write in 0..<8 {
      Disk.wipe()
      Hub.ended = false
      let app = App(YoClient(.Network)), core = app.core
      for _ in 0..<2 { _ = await app.send(ann) }
      var left = write
      Disk.alive = {
        if left == 0 { Hub.ended = true }
        left -= 1
        return !Hub.ended
      }
      core.error = nil
      app.inbox.reconnect()
      await Time.pass(10) { Hub.ended }
      await Time.calm()
      Time.endAll()
      Disk.alive = { true }
      Hub.ended = false
      Kept.disk.values = Kept.disk.saved
      let next = App(YoClient(core: core))
      next.opened()
      await Time.pass(35)
      expect(core.taken.count == 2 && kept == 0, "ended at write \(write): \(core.taken.count) of 2, kept \(kept)")
      await next.over()
    }
  }

  /// What did not reach the disk is gone with Yo: "Not Sent", never "Waiting to Send".
  static func notOnTheDisk() async {
    for (error, problem) in [(Disk.noRoom as Error, ProductProblem.storageFull), (YoError.Closed, .noConnection)] {
      Disk.wipe()
      let app = App(YoClient(.Network))
      _ = await app.send(ann)
      Disk.error = error
      Problems.shared.told = []
      let said = await app.send(ann)
      expect(said == "notSent" && Problems.shared.told == [problem], "not saved: \(said ?? "nil") \(Problems.shared.told)")
      expect(app.inbox.unsentBars == [ann.key], "the bar asks")
      // Room again, tapped without a network: now both wait, over a restart too.
      Disk.error = nil
      app.tapped()
      await until("it waits") { app.inbox.unsentBars.isEmpty && app.said.last == "ANN waitingToSend" }
      expect(kept == 2, "kept \(kept)")
      // What is there goes on waiting though nothing can be written now.
      Disk.error = error
      app.inbox.reconnect()
      await Time.pass(0.1)
      expect(app.inbox.unsentBars.isEmpty, "it is on the disk")
      app.core.error = nil
      app.inbox.reconnect()
      await until("both went") { app.core.taken.count == 2 && app.inbox.keptNow.isEmpty }
      await app.over()
    }
  }

  /// Neither the core nor the file here has room: the bar asks. Room again while Yo is open: it goes by itself, once.
  static func whatOnlyLackedRoomGoesOnceThereIs() async {
    Disk.wipe()
    Disk.error = Disk.noRoom
    let app = App(YoClient(.Save(message: "Full")))
    _ = await app.send(ann)
    await until("its bar asks") { app.inbox.unsentBars.contains(ann.key) }
    await Time.pass(60)
    app.inbox.roomAgain(accounts: app.accounts, friends: app.friends)
    await Time.pass(1)
    expect(app.inbox.unsentBars.contains(ann.key) && app.core.taken.isEmpty, "still full, still asks")
    Disk.error = nil
    app.core.error = nil
    app.inbox.roomAgain(accounts: app.accounts, friends: app.friends)
    await until("it went by itself") { app.core.taken.count == 1 && app.inbox.keptNow.isEmpty }
    await Time.pass(60)
    expect(app.core.taken.count == 1 && app.inbox.unsentBars.isEmpty, "once")
    await app.over()
  }

  /// Gone while its line could not come off the disk: that is made up for before the core forgets its number for a new one.
  static func noSecondTimeAfterAFullStorage() async {
    Disk.wipe()
    let kept = UnsentYos()
    kept.account = "me"
    _ = kept.add(ann.key, to: ann.target, "n1", waits: true)
    _ = kept.add(family.key, to: family.target, "n2", waits: true)  // the last one gone, the file is, which needs no room
    Disk.error = Disk.noRoom
    kept.done(ann.key, "n1")
    expect(kept.settled(), "the core knows it still")
    expect(!kept.settled(at: Time.date.addingTimeInterval(3_600)) && kept.full, "too old by now")
    Disk.error = nil
    expect(kept.settled(at: Time.date.addingTimeInterval(3_600)), "written now")
    let next = UnsentYos()
    next.account = "me"
    expect(next.all.map(\.number) == ["n2"], "off the disk")
    await sendAgainTakesNoNumberBefore()
  }

  /// "Send Again" of what nobody got takes a new number too: a Yo that went unheard is off the disk first, or it does not go.
  static func sendAgainTakesNoNumberBefore() async {
    Disk.wipe()
    let app = App(YoClient(.Save(message: "Io/1")))
    _ = await app.send(ann)
    _ = await app.send(family)
    let went = Inbox.nextOnDisk(ann.key)
    app.core.taken.append(went)
    Time.now += 7_200
    func refused() async -> Bool? {
      var end: Bool?
      Task { do { try await app.inbox.ready(app.accounts.client!, app.accounts); end = false } catch { end = true } }
      for _ in 0..<1000 where end == nil { await Time.pass(0.01) }
      return end
    }
    Disk.error = Disk.noRoom
    let full = await refused()
    expect(full == true && Inbox.numbersOnDisk().contains(went), "it can not be written")
    Disk.error = nil
    let written = await refused()
    expect(written == false && Inbox.keptOnDisk() == 1 && !Inbox.numbersOnDisk().contains(went), "off the disk")
    await app.over()
  }

  /// The clock or the storage: the reason stays said while it waits, it goes by itself once that is right, also after a
  /// restart; and it asks after a day, for a group three.
  static func thePhoneInTheWay() async {
    let day = 86_400.0
    for (error, problem) in [(YoError.Clock, ProductProblem.wrongClock), (.Save(message: "Full"), .storageFull)] {
      Disk.wipe()
      let before = App(YoClient(error))
      _ = await before.send(ann)
      expect(Problems.shared.standing == problem, "\(problem) said")
      await before.over()
      let app = App(YoClient(error))
      app.opened()
      await until("said again after a restart") { Problems.shared.standing == problem }
      expect(app.inbox.unsentBars.isEmpty && app.said.isEmpty, "it waits: \(app.said)")
      app.core.error = nil
      await until("went by itself") { app.said == ["ANN sent"] }
      expect(Problems.shared.standing == nil && kept == 0, "\(problem) over")
      for (to, most) in [(ann, day), (family, 3 * day)] {
        Disk.wipe()
        let app = App(YoClient(error))
        _ = await app.send(to)
        await Time.pass(most - 60)
        expect(app.inbox.unsentBars.isEmpty && app.said.isEmpty, "too soon: \(app.said)")
        await Time.pass(120)
        expect(app.inbox.unsentBars == [to.key] && app.said == ["\(to.name) notSent"], "\(problem), \(to.name) asks: \(app.said) \(app.inbox.unsentBars.count)")
        await app.over()
      }
      // The clock set right, or back, is no time waited.
      Disk.wipe()
      let moved = App(YoClient(error))
      _ = await moved.send(ann)
      Time.off = -30 * day
      await Time.pass(60)
      Time.off = 0
      expect(moved.inbox.unsentBars.isEmpty, "set back")
      await moved.over()
    }
  }

  /// "Yo Not Sent Yet" is planned again only after a try that failed for certain.
  static func toldOfEachTry() async {
    let waits: (YoError?, Bool, Bool?) = (nil, false, nil)
    for (error, lost, end) in [waits, (.Network, false, true), (.Network, true, false), (.Held, false, nil), (.Blocked, false, nil)] {
      Disk.wipe()
      let app = App(YoClient(error)), way = Hub.way
      if lost { Hub.way = { HubTransport.lost += 1; return (0.001, 0) } }
      (NotSentYet.shared.sending, NotSentYet.shared.ends) = (0, [])
      _ = await app.send(ann)
      expect(NotSentYet.shared.ends.first == .some(end), "\(String(describing: error)), lost \(lost): \(NotSentYet.shared.ends)")
      Hub.way = way
      await app.over()
    }
  }

  /// Signed out, out of the group, or removed: nothing goes any more, and nothing is left.
  static func signedOut() async {
    for way in 0..<3 {
      Disk.wipe()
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
      await until("nothing kept (\(way))") { kept == 0 && app.inbox.keptNow.isEmpty }
      await Time.pass(0.05)
      expect(app.core.asked == asked && app.said.isEmpty, "\(way): \(app.core.asked - asked) more, \(app.said)")
      expect(Disk.files.isEmpty && Kept.disk.saved.isEmpty, "something left (\(way))")
      await app.over()
    }
  }
}
