// What the account store's and the push registration's shipped lines need around them, and the checks (account-session.sh).
import Foundation

func check(_ ok: Bool, _ what: String) { if !ok { print("FAIL: \(what)"); exit(1) } }

enum YoError: Error { case Closed, Replaced, State, Network(message: String), Save(message: String) }
enum AccountError: Error { case noBackup, noPRF, hub(YoError) }

struct Door { let kind: UInt8 }
/// The core: every step waits at `gate` while it is shut.
final class YoClient: @unchecked Sendable {
  let name: String
  private let lock = NSLock()
  private var closed = false, shut = false, inside = 0, pushed: [String] = [], doors = 0
  var fails: YoError?
  init(_ name: String) { self.name = name }
  func isClosed() -> Bool { lock.withLock { closed } }
  func close() { lock.withLock { closed = true } }
  func gate(shut now: Bool) { lock.withLock { shut = now } }
  var waiting: Bool { lock.withLock { inside > 0 } }
  var tokens: [String] { lock.withLock { pushed } }
  var added: Int { lock.withLock { doors } }
  private func step() throws {
    lock.withLock { inside += 1 }
    while lock.withLock({ shut }) { usleep(1000) }
    lock.withLock { inside -= 1 }
    if isClosed() { throw YoError.Closed }
    if let fails { throw fails }
  }
  func setPush(platform: UInt8, token: String) throws { try step(); lock.withLock { pushed.append(token) } }
  func vaultDoors() -> [Door] { [] }
  func addPasskeyDoor(prf: Data, credential: Data, name: String) throws -> Data { try step(); lock.withLock { doors += 1 }; return Data() }
  func deleteAccount() throws { try step() }
  func removedAsInactive() -> Bool { false }
  func unsentYos() -> UInt32 { isClosed() ? 0 : 4 }
}
enum Hub {
  static let isDevApp = false, transport = 0
  static func run<T: Sendable>(reportErrors: Bool = true, _ work: @escaping @Sendable () throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { done in Thread { done.resume(with: Result { try work() }) }.start() }
  }
}

struct Account: Codable, Equatable {
  static let backupVersion = 1
  var username = "ANN"
  var userID: Data
  var backupVersion = 1, byPasskey = false, byCode = false, codeAuth = false, passkeyAuth = false
}
struct Opened: Sendable { let client: YoClient, secret = Data(); var userID: Data?, username: String? }
struct VaultPasskey { let credential: Data? }
struct Made { let credential: Data, securityKey: Bool }
struct Answer { let prf: Data?, credentialID: Data, userID: Data }
@MainActor final class Passkeys {
  static let domain = ""
  var during: () async -> Void = {}
  var user = Data()
  func ask(salt: Data, only: Data?, securityKeys: Bool) async throws -> Answer {
    await during()
    return Answer(prf: Data(count: 32), credentialID: Data([1]), userID: user)
  }
}
enum BackupRecord { static let prfSalt = Data() }
struct Item { var byPasskey = false, byCode = false, codeAuth = false, passkeyAuth = false; var recoveryKey: String? }
@MainActor enum SyncedAccount {
  static var left: Data?, deleted = 0
  static var item: Item?
  static func load(_ id: Data) -> Item? { item }
  static func write(_ item: Item, previous: Item?) -> Bool { true }
  static func delete(_ id: Data) { deleted += 1 }
  static func save(_ account: Account, secret: Data, inVault: Bool) {}
  static func setDoorDue(_: Data, _: Bool) {}
}
enum KeychainV1 {
  static let hasOldState = false
  @MainActor static var old = false, found = LegacyFound.notNow, deleted = 0, aside = 0
  @MainActor static func pending(account: Account?, saved: Data?) -> Bool { old }
  static func readSignedIn() async -> Bool? { false }
  @MainActor static func signIn(for account: Account, saved: Data?) async -> LegacyFound { found }
  @MainActor static func discardOldState() async { deleted += 1 }
  @MainActor static func setOldStateAside() async { aside += 1 }
}
enum LegacyFound { case signIn(item: Item, storageKey: Data?), signedOut, missing, notNow }
/// The group's state put aside: what `reset` clears after is new.
enum RegistrationDatabase {
  nonisolated(unsafe) static var fails: Error?, aside = 0
  static func setAside() throws { if let fails { throw fails }; aside += 1 }
}
enum SharedStateFile { static let app = true, container: URL? = nil }
enum StateFile { static let folder = URL(fileURLWithPath: "/") }
enum ProductProblem { case storageFull, failed }
@MainActor final class Problems {
  static let shared = Problems()
  var shown: ProductProblem?
  static func problem(of error: Error) -> ProductProblem {
    if case YoError.Save("Io/4874") = error { .storageFull } else { .failed }
  }
  func report(_ problem: ProductProblem, stays: Bool) { check(stays, "the hint stays while it is so"); shown = problem }
  func resolve(_ problem: ProductProblem) { if shown == problem { shown = nil } }
}
enum StorageFullGate {
  nonisolated(unsafe) static var full = false
  static func noRoom(in folder: URL) -> Bool { full }
  static func isFull(_ error: Error) -> Bool { (error as NSError).code == 640 }
}
/// As the core's.
func storageInTheWay(error: YoError) -> Bool {
  if case .Save(let kind) = error { !["InvalidDatabase", "Constraint", "UnsupportedVersion"].contains(kind) } else { false }
}
enum RecoveryWords { static func save(_ key: String) throws {} }
struct ASCredentialUpdater {
  func reportAllAcceptedPublicKeyCredentials(relyingPartyIdentifier: String, userHandle: Data, acceptedCredentialIDs: [Data]) async throws {}
}
enum Diagnostics {
  static func clear() {}
  static func failure(_ error: Error) -> Error { error }
  static func expected(_ error: Error) -> Error { error }
  static func recordUnreported(_ error: Error) {}
  static func attempt<T>(_ work: () throws -> T) -> T? { try? work() }
}
enum CountedErrors { static func record(domain: String, place: String, code: String, expected: Bool) {} }
@MainActor final class Availability { static let shared = Availability(); var local = false }
@MainActor enum StuckOffline {
  struct Trail { func note(_ what: String) {} }
  static let trail = Trail()
  static func kind(of error: Error) -> String { "" }
}
enum Perf { static func mark(_ what: String) {}; static func timed(_ what: String, _ work: () -> Void) { work() } }
enum StateKeyOneCopy { static func atStart() {} }
struct Log { enum Privacy { case `public` }; func notice(_ s: Text) {}; func error(_ s: Text) {} }
struct Text: ExpressibleByStringInterpolation {
  struct StringInterpolation: StringInterpolationProtocol {
    init(literalCapacity: Int, interpolationCount: Int) {}
    mutating func appendLiteral(_ s: String) {}
    mutating func appendInterpolation(_ s: Any, privacy: Log.Privacy = .public) {}
  }
  init(stringLiteral: String) {}
  init(stringInterpolation: StringInterpolation) {}
}
let accountLog = Log()
func retryLater(error: YoError) -> Bool { if case .Save = error { true } else { false } }
@MainActor final class UIApplication {
  static let shared = UIApplication()
  let isProtectedDataAvailable = true
  /// APNs' answer; none by itself.
  var asked: () -> Void = {}
  func registerForRemoteNotifications() { asked() }
}

/// The store around the shipped lines.
/// The account's devices on their way out (RemovedDevices.swift): nothing of it goes on once signed out.
@MainActor final class RemovedDevices {
  private(set) var closed = 0
  func close() { closed += 1 }
}
@MainActor class Stubs {
  let removed = RemovedDevices()
  enum Unopened: Error { case notNow, gone }
  /// What the state on the disk gives.
  nonisolated(unsafe) static var disk: @Sendable () throws -> Opened = { throw YoError.Save(message: "Busy") }
  nonisolated static func openShared(_ transport: Int) throws -> Opened { try disk() }
  nonisolated static func missing() -> String { "" }
  static let key = "account"
  static var onScreen = false, inFront = true, restored = 0
  static func hubAnswers() async -> Bool { true }
  static func describe(_ found: LegacyFound) -> String { "" }
  func restore(synced: Item, legacyStorageKey: Data? = nil, replacing: Account? = nil) async throws -> Bool {
    Stubs.restored += 1
    if StorageFullGate.full { throw YoError.Save(message: "Full") }
    updating = false
    return true
  }
  var client: YoClient?, secret: Data?
  var opening = false, broken = false, brokenNeedsKey = false, updating = false, updateStalled = false, brokenWhy = "", hubDown = false
  func hubTook() {}
  var keychainHas: Bool?, recoveryKeyHere = true
  var reopening: Task<Bool, Never>?
  var inVault = false, hasVault = true, vaultPasskeys: [VaultPasskey] = [], vaultRecoveryKeyConfirmed = false
  var restored = false, storageRead = false, friendsSeeded = false, wordsSaved = true, storing: Task<Void, Never>?
  var securing: (k: Data, code: String)?, newPasskey: Data?, pendingPasskey: Made?
  var passkeyTurnedOff = false, passkeyTaken = false, passkeySettled = false, passkeyNone = false
  var replacedHere = false, removedInactiveHere = false, replacedUnsent = 0
  var unsentHere: @MainActor () -> Int = { 0 }
  var wiping: @MainActor () -> Void = {}
  let passkeys = Passkeys()
  func leave() async {}
  func addAuthKeys() async {}
  func vaultStep() async {}
  func rescueWords() async {}
  func refreshVault(sync: Bool = false) async {}
  func saveSynced(_ account: Account, _ secret: Data) {}
  func cleanupOwnDevice(_ client: YoClient) {}
  func use(_ opened: Opened) { client = opened.client }
}

@MainActor var log: [String] = []
@MainActor final class RoundTripProbe { static let shared = RoundTripProbe(); var forgotten = 0; func forget() { forgotten += 1 } }
@MainActor final class Friends { func reset() { log.append("friends") } }
@MainActor final class Inbox {
  struct Undelivered { @MainActor func clear() { log.append("undelivered") } }
  let undelivered = Undelivered()
  func forgetMedia() { log.append("kept Yos"); unsentCount = 0 }
  var unsentCount = 2
}
@MainActor final class MediaOutbox {
  var unsentCount = 1
  func clear(wiping: Bool = false) { log.append(wiping ? "outbox, not read again" : "outbox"); unsentCount = 0 }
}
@MainActor enum ShareInbox { static func clear() { log.append("shares") } }
@MainActor enum LateYo { static func forgetAll() { log.append("late") } }
@MainActor final class NotSentYet {
  static let shared = NotSentYet()
  func forget() { log.append("notice") }
}

@main struct Checks {
  static let ann = Data([1]), ben = Data([2])

  @MainActor static func store(_ user: Data, _ client: YoClient?) -> AccountStore {
    let store = AccountStore()
    (store.account, store.client) = (Account(userID: user), client)
    store.passkeys.user = user
    return store
  }
  @MainActor static func until(_ what: String, seconds: Double = 5, _ done: () -> Bool) async {
    let end = Date.now.addingTimeInterval(seconds)
    while !done() {
      check(Date.now < end, "in time: \(what)")
      try? await Task.sleep(for: .milliseconds(5))
    }
  }

  @MainActor static func main() async {
    await sessions()
    await wiped()
    await push()
    await passkey()
    await opening()
    await storage()
    print("account-session: ok")
  }

  @MainActor static func sessions() async {
    let store = store(ann, YoClient("a"))
    let first = store.session
    store.account?.byPasskey = true
    store.client = nil
    store.client = YoClient("a2")
    check(store.session == first, "the client opened anew, the account changed otherwise: the same session")
    let trips = RoundTripProbe.shared.forgotten
    store.reset()
    check(store.removed.closed == 1, "devices on their way out")
    store.account = Account(userID: ann)
    check(store.session != first, "the same account in again: another session")
    let second = store.session
    store.account = Account(userID: ben)
    check(store.session != second, "another account in its place: another session")
    check(RoundTripProbe.shared.forgotten == trips + 2, "each time the round trip measured before is forgotten")
  }

  /// Another device took the account and Yo hears of it with no window: nothing is left for the next sign-in.
  @MainActor static func wiped() async {
    let client = YoClient("a"), store = store(ann, client)
    YoApp.wire(store, Friends(), Inbox(), MediaOutbox())
    log = []
    store.replaced(client)
    for what in ["kept Yos", "friends", "shares", "late", "notice", "outbox, not read again"] {
      check(log.contains(what), "without a window \(what) stay: \(log)")
    }
    check(log.last == "outbox, not read again", "the outbox counts as read until its files went: \(log)")
    check(store.replacedHere && store.replacedUnsent == 7, "what waited is counted before it goes: \(store.replacedUnsent)")
  }

  @MainActor static func push() async {
    let push = Push.shared
    UIApplication.shared.asked = { push.received(Data([7])) }

    // Opened anew while APNs is asked: the renewal goes on with the new client.
    var old = YoClient("old"), new = YoClient("new"), store = store(ann, old)
    UIApplication.shared.asked = { [store, new] in
      store.client = new
      push.received(Data([7]))
    }
    check(try! await push.renew(store), "opened anew while APNs is asked: registered")
    check(old.tokens.isEmpty && new.tokens == ["07"] && push.registered(for: ann), "with the client there is")

    // The client closed under it: the one opened next is asked, nothing is told as wrong.
    (old, new) = (YoClient("old"), YoClient("new"))
    store = Checks.store(ann, old)
    old.close()
    Stubs.disk = { [new] in Opened(client: new, userID: ann) }
    UIApplication.shared.asked = { push.received(Data([8])) }
    check(try! await push.renew(store), "closed under it: registered all the same")
    check(new.tokens == ["08"] && push.registered(for: ann), "with the client opened next")

    // Opened anew while the hub answers: it has the token, and that is noted.
    (old, new) = (YoClient("old"), YoClient("new"))
    store = Checks.store(ann, old)
    old.gate(shut: true)
    UIApplication.shared.asked = { push.received(Data([9])) }
    var renewal = Task { [store] in try await push.renew(store) }
    await until("asked") { old.waiting }
    store.client = new
    old.gate(shut: false)
    let answer = try? await renewal.value
    check(answer == true && push.registered(for: ann), "opened anew while the hub answers: registered")

    // Signed out while the hub answers, the same person in again: nothing is noted of the device of before.
    old = YoClient("old")
    store = Checks.store(ann, old)
    old.gate(shut: true)
    renewal = Task { [store] in try await push.renew(store) }
    await until("asked again") { old.waiting }
    store.reset()
    (store.account, store.client) = (Account(userID: ann), YoClient("next"))
    old.gate(shut: false)
    let late = try? await renewal.value
    check(late == false && !push.registered(for: ann), "signed out meanwhile: not registered, no error")
  }

  @MainActor static func passkey() async {
    // Opened anew while the passkey's screen is up: its door is made.
    let new = YoClient("new")
    var store = store(ann, YoClient("old"))
    store.passkeys.during = { [store] in store.client = new }
    do { try await store.confirmVaultPasskey() } catch { check(false, "opened anew under the passkey's screen: \(error)") }
    check(new.added == 1 && store.passkeySettled, "the door is made and noted")

    // Signed out while the hub writes the door: nothing of it is the next account's.
    for fails in [nil, YoError.Closed] {
      let old = YoClient("old")
      store = Checks.store(ann, old)
      old.gate(shut: true)
      let adding = Task { [store] in try await store.confirmVaultPasskey() }
      await until("the door asked for") { old.waiting }
      store.reset()
      (store.account, store.client) = (Account(userID: ben), YoClient("next"))
      old.fails = fails
      old.gate(shut: false)
      do { try await adding.value; check(false, "cancelled") } catch { check(error is CancellationError, "cancelled, not \(error)") }
      check(!store.passkeySettled, "the next account is asked for its passkey")
    }

    // Deleted, and the inbox heard of it first: cleaned up all the same.
    let old = YoClient("old")
    store = Checks.store(ann, old)
    old.gate(shut: true)
    SyncedAccount.deleted = 0
    let deleting = Task { [store] in try await store.deleteAccount() }
    await until("deletion asked for") { old.waiting }
    store.replaced(old)
    old.gate(shut: false)
    do { try await deleting.value } catch { check(false, "deleted: \(error)") }
    check(SyncedAccount.deleted == 1, "the iCloud Keychain's copy goes")
  }

  @MainActor static func opening() async {
    // The state does not open for now, its tries wait up to 30 s; signed out, and another account in.
    Stubs.disk = { throw YoError.Save(message: "Busy") }
    var store = store(ann, nil)
    store.openNow()
    try? await Task.sleep(for: .milliseconds(1300))
    check(store.opening && store.openRetry.next >= 2, "it waits for its next try")
    store.reset()
    store.account = Account(userID: ben)
    await until("the old tries are over", seconds: 0.5) { !store.opening }
    let next = YoClient("next")
    Stubs.disk = { Opened(client: next, userID: ben) }
    store.openNow()
    await until("the next account opens", seconds: 0.5) { store.client === next }

    // A try under way while the account changes: what it says is nothing about the next one.
    for error in [YoError.Replaced, YoError.State] {
      let gate = YoClient("gate")
      gate.gate(shut: true)
      gate.fails = error
      Stubs.disk = { try gate.deleteAccount(); throw YoError.Closed }
      store = Checks.store(ann, nil)
      store.openNow()
      await until("tried") { gate.waiting }
      store.reset()
      store.account = Account(userID: ben)
      gate.gate(shut: false)
      await until("over") { !store.opening }
      check(store.account?.userID == ben && !store.broken && !store.replacedHere, "\(error) of the one before")
    }
  }
  /// Yo in front, the account in the iCloud Keychain, so that nothing but the rule keeps the state (2UHdwJrcvx).
  @MainActor static func storage() async {
    Stubs.onScreen = true
    SyncedAccount.item = Item()
    defer { (Stubs.onScreen, SyncedAccount.item) = (false, nil) }
    // For longer than the 30 s after which the state went, each try another reason. First with room: its -shm file not
    // made as the phone is locked, an I/O error, the turn refused, the keychain not readable. Then with none left.
    let refused: [Error] = [YoError.Save(message: "Io/4618"), YoError.Save(message: "Io/10"),
      YoError.Network(message: "shared storage is not available now"), NSError(domain: "Keychain", code: -25308)]
    let full: [Error] = [YoError.Save(message: "Io/4618"), YoError.Save(message: "Io/4874"),
      NSError(domain: NSCocoaErrorDomain, code: 640)]
    let waits = store(ann, nil)
    for (errors, room) in [(refused, true), (full, false)] {
      let tries = Counter()
      Stubs.disk = { throw errors[tries.next() % errors.count] }
      StorageFullGate.full = !room
      waits.openNow(wake: true)
      try? await Task.sleep(for: .seconds(34))
      check(tries.count >= errors.count, "each of them: \(tries.count)")
      check(waits.account?.userID == ann && waits.client == nil && waits.opening, "still this account, it goes on trying")
      check(!waits.broken, "no \"Can't Open Your Account\"")
      check(RegistrationDatabase.aside == 0 && Stubs.restored == 0, "nothing put aside, nobody registered anew")
      check(waits.noRoom != room && Availability.shared.local == room, "\"Offline\", or that the storage is full")
      check(Problems.shared.shown == (room ? nil : .storageFull), "the hint while there is no room")
    }
    // Room again: by itself, within seconds, the client of the same state.
    let same = YoClient("same")
    (Stubs.disk, StorageFullGate.full) = ({ Opened(client: same, userID: ann) }, false)
    await until("it goes on by itself", seconds: 8) { waits.client === same }
    check(waits.account?.userID == ann && RegistrationDatabase.aside == 0 && Stubs.restored == 0, "the same account and device")
    check(Problems.shared.shown == nil, "the hint goes")

    // Damaged for 30 s: aside and in again, as before. But never without room, and never where it does not move.
    let store = store(ann, nil)
    Stubs.disk = { throw YoError.Save(message: "InvalidDatabase") }
    store.openNow()
    await until("given up", seconds: 70) { Stubs.restored == 1 }
    check(RegistrationDatabase.aside == 1 && store.account == nil, "put aside, not deleted")

    StorageFullGate.full = true
    var kept = Checks.store(ann, nil)
    await kept.recover()
    check(kept.account?.userID == ann && RegistrationDatabase.aside == 1 && !kept.broken, "no room to move it: it stays")
    StorageFullGate.full = false
    RegistrationDatabase.fails = NSError(domain: NSCocoaErrorDomain, code: 513)
    kept = Checks.store(ann, nil)
    await kept.recover()
    check(kept.account?.userID == ann && kept.broken && Stubs.restored == 1, "not moved: nothing is cleared, it is said")
    RegistrationDatabase.fails = nil

    await migrating()
  }

  /// An old install on a full phone: it says so and goes on once there is room, never "Update Not Finished".
  @MainActor static func migrating() async {
    (KeychainV1.old, StorageFullGate.full, Stubs.restored) = (true, true, 0)
    defer { KeychainV1.old = false }
    // Not readable for want of room, then read but nothing can be saved: more tries than an update has.
    KeychainV1.found = .notNow
    let old = store(ann, nil)
    old.openNow()
    try? await Task.sleep(for: .seconds(17))
    KeychainV1.found = .signIn(item: Item(), storageKey: nil)
    try? await Task.sleep(for: .seconds(17))
    check(Stubs.restored > 1 && old.updating && !old.updateStalled && !old.broken && old.noRoom, "it waits for room")
    check(KeychainV1.deleted == 0 && KeychainV1.aside == 0, "the old state stays")
    StorageFullGate.full = false
    await until("it goes on by itself", seconds: 8) { !old.updating && KeychainV1.deleted == 1 }
    KeychainV1.deleted = 0
    // Read, and no key in it anywhere: "Sign In Again" puts it aside.
    KeychainV1.found = .missing
    let store = store(ann, nil)
    store.updating = true
    await store.recover()
    check(KeychainV1.deleted == 0 && KeychainV1.aside == 1, "aside, never deleted")
  }
}

final class Counter: @unchecked Sendable {
  private let lock = NSLock()
  private var value = 0
  var count: Int { lock.withLock { value } }
  func next() -> Int { lock.withLock { value += 1; return value - 1 } }
}
