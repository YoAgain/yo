import Foundation

func check(_ ok: Bool, _ what: String, line: Int = #line) {
  guard ok else { print("FAILED line \(line): \(what)"); exit(1) }
}

// What the steps use of the app and the core, as little as they need.
enum YoVaultMode { case notShown, dryRun, enforced }
enum YoMigrated { case notOffered, made(keychain: Data), done }
struct Busy: Error {}

/// The account's devices on their way out (RemovedDevices.swift): none here.
@MainActor final class RemovedDevices {
  func open(_ user: String, client: @escaping () -> YoClient?, wentOut: @escaping () -> Void) {}
}

final class YoClient: @unchecked Sendable {
  let userID: Data
  func userId() -> String { userID.base64EncodedString() }
  init(_ user: UInt8) { userID = Data([user]) }
  var enforced = false
  /// The state's turn is another's (an extension): the mode cannot be written now.
  var busy = false
  /// One call at a time, as the core: a sign-in's own steps go on beside those of a start.
  private let turn = NSRecursiveLock()
  /// The secrets that open the vault, and the one made that is not saved yet.
  private var doors: Set<Data> = []
  var opens: Set<Data> {
    get { turn.withLock { doors } }
    set { turn.withLock { doors = newValue } }
  }
  var due: Data?
  var asked = 0
  /// Holds `keychainDoor` until signalled: the hub does not answer.
  var slow: DispatchSemaphore?
  /// A new account's, or one of before: the vault is made by the migration.
  var fresh = false
  /// The hub does not take the vault now.
  var refused = false
  func hasVault() -> Bool { turn.withLock { !fresh } }
  func inVault() -> Bool { turn.withLock { enforced } }
  func vaultEnforced() -> Bool { inVault() }
  func setVaultMode(mode: YoVaultMode) throws {
    if busy { throw Busy() }
    turn.withLock { if mode == .enforced { enforced = true } }
  }
  func migrateToVault(recoveryKey: String?) throws -> YoMigrated {
    turn.lock()
    defer { turn.unlock() }
    guard fresh else { return due.map { .made(keychain: $0) } ?? .done }
    if refused { throw Busy() }
    fresh = false
    let made = Data([userID[0], 99])
    opens.insert(made)
    due = made
    return .made(keychain: made)
  }
  func vaultSync() throws {}
  func ownDevices() throws -> [Data] { [userID] }
  func keychainDoor(held: [Data]) throws -> Data {
    turn.withLock { asked += 1 }
    slow?.wait()
    turn.lock()
    defer { turn.unlock() }
    if let door = held.first(where: opens.contains) ?? due { return door }
    let made = Data([userID[0], UInt8(opens.count), 7])
    opens.insert(made)
    due = made
    return made
  }
  func keychainDoorSaved() throws { turn.withLock { due = nil } }
  func setGroupSend(on: Bool) throws {}
}

enum Hub {
  static func run<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
    try await Task.detached { try work() }.value
  }
}
enum SharedStateFile { static func signingIn<T>(_ work: () throws -> T) throws -> T { try work() } }
@MainActor enum DeviceLinking {
  static var mode = YoVaultMode.enforced
  static var heard = true
  static var groupSend: Bool? = false
  static var oldPathHolds: Bool { heard && mode != .enforced }
  static func vaultMode() async -> YoVaultMode { mode }
}
enum KeychainV1 { static func moveHostItem() throws {} }
@MainActor enum RecoveryWords {
  static var kept: String?
  struct Kept { let mayBeHeld = false }
  static func load() -> String? { kept }
  static func save(_ key: String) throws { kept = key }
  static func read() throws -> Kept { Kept() }
  static func delete() { kept = nil }
}

struct Account: Equatable, Codable {
  var username = "mia"
  var userID: Data
  var byPasskey = false
  var byCode: Bool?
  var codeAuth: Bool?
  var passkeyAuth: Bool?
  var secured: Bool { byPasskey || byCode == true }
}

// What a sign-in uses of the rest.
struct Opened: Sendable {
  let client: YoClient
  var username: String? { "mia" }
  var userID: Data? { client.userID }
}
struct YoLinked {
  var username = "mia"
  var accountSecret = accountKey
  var legacyStorageKey: Data?
  var vault: Data?
}
struct YoOpenedBackup { let sealed: Data }
enum BackupRecord {
  struct Sealed: Codable {
    let account: Account
    let accountKey: Data
    var code: String?
  }
}
enum YoDoorSecret { case keychain(secret: Data) }
enum AccountError: Error { case taken, restoreLater, hub(YoError) }
struct YoDevice: Sendable { let number: UInt8 }
enum YoError: Error { case DeviceLimit(devices: [YoDevice]) }
func trKey(_ key: String) -> String { key }
enum Diagnostics {
  @discardableResult static func attempt<T>(_ work: () throws -> T) -> T? { try? work() }
  static func expected(_ error: AccountError) -> AccountError { error }
}

struct SyncedItem: Equatable {
  var username: String
  var userId: Data
  var accountKey: Data
  var byPasskey: Bool
  var byCode: Bool?
  var codeAuth: Bool?
  var passkeyAuth: Bool?
  var recoveryKey: String?
  var signedOut: Bool?
  var version: Int?
  var legacySeed: Data?
  var door: Data?
}
func syncedItemVersion() -> Int { 3 }
func syncedItemDoor(item: SyncedItem) -> Data? { item.door }
func syncedItemUpgraded(item: SyncedItem) -> SyncedItem? { item.door == nil ? item : nil }
func syncedItemWithDoor(item: SyncedItem, secret: Data) -> SyncedItem? {
  var item = item
  (item.accountKey, item.recoveryKey, item.legacySeed, item.version, item.door) = (Data(), nil, nil, 4, secret)
  return item
}

@MainActor enum SyncedAccount {
  typealias Item = SyncedItem
  static var items: [Data: Item] = [:]
  static var asides: [Data: Data] = [:]
  /// Every read fails, a write need not.
  static var unreadable = false
  /// No write is taken.
  static var full = false
  /// Every time an account key went into an item that had none.
  static var keysIn = 0
  static var left: Data?
  static var pendingSignOut: Set<Data> = []
  static var pendingSave: Set<Data> = []
  static var doorsDue: Set<Data> = []
  static func forgetNotes() { (pendingSave, doorsDue) = ([], []) }
  static func clear() {
    (items, asides, unreadable, full, keysIn) = ([:], [:], false, false, 0)
    (pendingSignOut, pendingSave, doorsDue) = ([], [], [])
    RecoveryWords.kept = nil
  }
  static func raw(_ id: Data) throws -> Item? {
    if unreadable { throw Busy() }
    return items[id]
  }
  static func read(_ id: Data) throws -> Item? { try raw(id) }
  @discardableResult static func write(_ item: Item, previous: Item?) -> Bool {
    guard item != previous else { return true }
    if full { return false }
    if !item.accountKey.isEmpty, items[item.userId]?.accountKey != item.accountKey { keysIn += 1 }
    items[item.userId] = item
    return true
  }
  static func delete(_ id: Data) { items[id] = nil }
  static func doorAside(_ id: Data) throws -> Data? {
    if unreadable { throw Busy() }
    return asides[id]
  }
  static func saveDoorAside(_ account: Account, door: Data) -> Bool {
    asides[account.userID] = door
    return true
  }
  static func deleteDoorAside(_ id: Data) { asides[id] = nil }
  static func needsSave(_ id: Data) -> Bool { pendingSave.contains(id) }
  static func doorDue(_ id: Data) -> Bool { doorsDue.contains(id) }
  static func setDoorDue(_ id: Data, _ due: Bool) { if due { doorsDue.insert(id) } else { doorsDue.remove(id) } }
// KEYCHAIN STEPS
}

let accountKey = Data([42])

@MainActor final class Store {
  var cancelled = false
  var account: Account? {
    didSet { if let account, let secret { SyncedAccount.save(account, secret: secret, inVault: inVault) } }
  }
  var client: YoClient?
  var secret: Data?
  var inVault = false
  var restored = false, friendsSeeded = false, passkeyTurnedOff = false, wordsSaved = true
  var passkeyNone = false, passkeySettled = false
  func refreshVault() async {}
  func readWaysBack(settled: Bool = false) async {}
  var keychainHas: Bool? = true
  func addAuthKeys() async {}
  func leave() async {}
  func restoreThroughDoor(_ door: YoDoorSecret, synced: SyncedItem, replacing: Account?) async throws -> Bool { false }
  /// The client the hub's answer to a registration makes.
  var registered: YoClient?
  /// The hub's answers before that one; in whose place each try went; what the person picks.
  var refusals: [YoError] = []
  var tried: [UInt8?] = []
  var pick: UInt8?
  var shown: [[UInt8]] = []
  func chosenToGo(_ devices: [YoDevice]) async -> UInt8? { shown.append(devices.map(\.number)); return pick }
  func register(
    _ username: String, secret: Data, legacySeed: Data? = nil, legacyStorageKey: Data? = nil, replace: UInt8? = nil,
    linked: YoLinked? = nil, replacing: Account? = nil
  ) async throws -> Opened {
    tried.append(replace)
    if !refusals.isEmpty { throw AccountError.hub(refusals.removeFirst()) }
    return Opened(client: registered!)
  }
  func use(_ opened: Opened) { (client, secret, inVault) = (opened.client, accountKey, opened.client.inVault()) }
  func still(_ client: YoClient) throws { guard client === self.client else { throw CancellationError() } }

  /// Signed in through the vault, not through the keychain (`restoreThroughDoor`, `link`).
  func signIn(_ client: YoClient) async throws {
    (self.client, secret, inVault) = (client, accountKey, client.inVault())
    let account = Account(userID: client.userID)
    try await doorToCome(client.userID, client)
    try await keepDoor(account, client, signingIn: true)
    self.account = account
    SyncedAccount.save(account, secret: accountKey, inVault: inVault)
  }

  /// A new account (`register`); `steps`: not cut off before the vault's step.
  static func signUp(_ client: YoClient, steps: Bool = true) async -> Store {
    client.fresh = true
    let store = Store()
    (store.client, store.secret, store.inVault) = (client, accountKey, false)
    let account = Account(userID: client.userID)
    store.account = account
    SyncedAccount.save(account, secret: accountKey, inVault: store.inVault)
    if steps { await store.vaultStep() }
    return store
  }

  /// The app starts (`openOnce`): the item first, then the vault's step; `steps`: not cut off before that.
  static func started(_ client: YoClient, steps: Bool = true) async -> Store {
    let store = Store()
    (store.client, store.secret, store.inVault) = (client, accountKey, client.inVault())
    store.secret = nil
    store.account = Account(userID: client.userID)
    store.secret = accountKey
    store.saveSynced(store.account!, accountKey)
    if steps { await store.vaultStep() }
    return store
  }
// STORE STEPS
}

@MainActor func item(_ id: Data, door: Data? = nil, signedOut: Bool = false) -> SyncedItem {
  let raw = SyncedItem(
    username: "mia", userId: id, accountKey: accountKey, byPasskey: false, byCode: true, codeAuth: true,
    passkeyAuth: false, recoveryKey: "key", signedOut: signedOut, version: 3, legacySeed: nil, door: nil)
  return door.flatMap { syncedItemWithDoor(item: raw, secret: $0) } ?? raw
}
let id = Data([1])
let door = Data([9])

// The old path is off, and the core could not note it as the phone signed in: no account key at the next start.
SyncedAccount.clear()
var client = YoClient(1)
client.busy = true
try await Store().signIn(client)
_ = await Store.started(client, steps: false)
check(SyncedAccount.items[id] == nil, "the account key went into the keychain")
_ = await Store.started(client)
check(SyncedAccount.items[id] == nil, "nor while the core still cannot")
client.busy = false
_ = await Store.started(client)
check(client.opens.contains(SyncedAccount.items[id]?.door ?? Data()), "then the door goes in")
check(!SyncedAccount.needsSave(id) && !SyncedAccount.doorDue(id), "and nothing is due")

// Heard for the first time at a start of a phone in since before, and not noted; then its item taken out by hand.
SyncedAccount.clear()
client = YoClient(1)
client.busy = true
SyncedAccount.items[id] = item(id)
_ = await Store.started(client)
SyncedAccount.items = [:]
_ = await Store.started(client, steps: false)
check(SyncedAccount.items[id] == nil, "the account key went back in after the hub had the old path off")

// The dry run and a hub that does not show the vault: the account key stays the item's.
for mode in [YoVaultMode.dryRun, .notShown] {
  SyncedAccount.clear()
  DeviceLinking.mode = mode
  try await Store().signIn(YoClient(1))
  check(SyncedAccount.items[id]?.accountKey == accountKey, "\(mode): not backed up")
}
// No answer of the hub: nothing yet.
SyncedAccount.clear()
DeviceLinking.heard = false
try await Store().signIn(YoClient(1))
check(SyncedAccount.items[id] == nil && SyncedAccount.needsSave(id), "the hub has not said that the old path holds")
// Started again with what the app had noted about it gone (the storage was full as it noted it) and the hub still not
// answering: not said is not the dry run, the account key waits.
SyncedAccount.forgetNotes()
_ = await Store.started(YoClient(1), steps: false)
check(SyncedAccount.items[id] == nil, "the account key went in without the hub's word")
DeviceLinking.mode = .dryRun
_ = await Store.started(YoClient(1))
check(SyncedAccount.items[id] == nil, "nor with what the hub said the last time")
// Heard: in now, noted or not.
SyncedAccount.forgetNotes()
DeviceLinking.heard = true
_ = await Store.started(YoClient(1))
check(SyncedAccount.items[id]?.accountKey == accountKey && !SyncedAccount.needsSave(id), "heard, and not backed up")
// In since before with its item there, started with no answer: the item as it is, and nothing waits for it.
DeviceLinking.heard = false
_ = await Store.started(YoClient(1))
check(SyncedAccount.items[id]?.accountKey == accountKey && !SyncedAccount.needsSave(id), "the item of before touched")
(DeviceLinking.mode, DeviceLinking.heard) = (.enforced, true)

// Signed out and in again: the item is no signed-out one, with the door it had or a new one.
for opens in [true, false] {
  SyncedAccount.clear()
  client = YoClient(1)
  client.enforced = true
  if opens { client.opens = [door] }
  SyncedAccount.items[id] = item(id, door: door, signedOut: true)
  try await Store().signIn(client)
  let now = SyncedAccount.items[id]
  check(now?.signedOut != true, "signed in, and the item says signed out")
  check(now?.door.map(client.opens.contains) == true && (now?.door == door) == opens, "its door opens")
}
// Marked by another iPhone of the same Apple Account: a start here leaves that alone.
SyncedAccount.clear()
client = YoClient(1)
(client.enforced, client.opens) = (true, [door])
SyncedAccount.items[id] = item(id, door: door, signedOut: true)
_ = await Store.started(client)
check(SyncedAccount.items[id] == item(id, door: door, signedOut: true), "another phone's sign-out undone by a start")

// The keychain not readable: not an empty one. No account key over a door, no door over what else the item says.
SyncedAccount.clear()
SyncedAccount.items[id] = item(id, door: door)
SyncedAccount.unreadable = true
SyncedAccount.save(Account(userID: id), secret: accountKey, inVault: false)
check(SyncedAccount.items[id] == item(id, door: door), "the account key over a door that could not be read")
check(SyncedAccount.needsSave(id), "tried again")
check(!SyncedAccount.saveDoor(Account(userID: id), door: Data([8])), "a door over an item that could not be read")
check(SyncedAccount.items[id] == item(id, door: door), "nothing written")
client = YoClient(1)
(client.enforced, client.opens) = (true, [door])
try await Store().signIn(client)
check(client.asked == 0 && SyncedAccount.doorDue(id), "no door made for a keychain that could not be read")
SyncedAccount.unreadable = false
_ = await Store.started(client)
check(SyncedAccount.items[id]?.door == door && client.opens == [door], "the one there is taken")

// A new account where the old path is off: the account key never goes in, the door does with the first step.
SyncedAccount.clear()
client = YoClient(1)
_ = await Store.signUp(client, steps: false)
check(SyncedAccount.items[id] == nil, "a new account's key before the hub was asked")
_ = await Store.signUp(client)
check(SyncedAccount.items[id]?.door.map(client.opens.contains) == true, "a new account has its door at once")
check(SyncedAccount.items[id]?.accountKey == Data() && !SyncedAccount.needsSave(id), "and only that")
// Where it holds: the key goes in, at once if the hub said so already, else with the first step or the next start.
for mode in [YoVaultMode.dryRun, .notShown] {
  for heard in [true, false] {
    SyncedAccount.clear()
    (DeviceLinking.mode, DeviceLinking.heard) = (mode, heard)
    client = YoClient(1)
    _ = await Store.signUp(client, steps: false)
    check((SyncedAccount.items[id] != nil) == heard, "\(mode) \(heard): a new account")
    DeviceLinking.heard = true
    _ = await Store.started(client)
    check(SyncedAccount.items[id]?.accountKey == accountKey, "\(mode) \(heard): backed up")
  }
}
(DeviceLinking.mode, DeviceLinking.heard) = (.enforced, true)

// In since before with the account key in the item, and no door beside it or one that opens nothing any more (another
// Apple Account's, replaced): a door takes the key's place.
for aside in [nil, Data([8])] {
  SyncedAccount.clear()
  client = YoClient(1)
  SyncedAccount.items[id] = item(id)
  SyncedAccount.asides[id] = aside
  _ = await Store.started(client)
  let now = SyncedAccount.items[id]
  check(now?.door.map(client.opens.contains) == true && now?.accountKey == Data(), "the account key stayed")
  check(SyncedAccount.asides[id] == nil, "the dead door beside it is gone")
}

// Signed out while the hub does not answer, and into another account: that one gets its door all the same.
SyncedAccount.clear()
let store = Store()
let (slow, other) = (YoClient(1), YoClient(2))
(slow.enforced, other.enforced) = (true, true)
let answer = DispatchSemaphore(value: 0)
slow.slow = answer
SyncedAccount.setDoorDue(id, true)
(store.client, store.account) = (slow, Account(userID: id))
let first = Task { try? await store.keepDoor(Account(userID: id), slow) }
while slow.asked == 0 { try await Task.sleep(for: .milliseconds(5)) }
try await store.keepDoor(Account(userID: id), slow)
check(slow.asked == 1, "one at a time")
try await store.signIn(other)
check(SyncedAccount.items[Data([2])]?.door.map(other.opens.contains) == true, "the next account has no door")
answer.signal()
await first.value
check(SyncedAccount.items[id] == nil && SyncedAccount.doorDue(id), "nothing of the first is written any more")
// An account of before, without a vault, signed in by its key.
enum Way: CaseIterable { case backup, item, link }
@MainActor func signedIn(_ way: Way, _ client: YoClient, renamed: Data? = nil) async throws -> Store {
  let store = Store()
  store.registered = client
  switch way {
  case .backup:
    let sealed = BackupRecord.Sealed(account: Account(userID: id, byCode: true), accountKey: accountKey, code: "key")
    try await store.restore(YoOpenedBackup(sealed: JSONEncoder().encode(sealed)))
  case .item: check(try await store.restore(synced: SyncedAccount.items[renamed ?? id]!), "signed in")
  case .link: try await store.link(YoLinked())
  }
  return store
}
/// The steps begun by the sign-in itself, given time to end.
@MainActor func soon(_ done: () -> Bool) async throws {
  for _ in 0..<100 where !done() { try await Task.sleep(for: .milliseconds(10)) }
}
for way in Way.allCases {
  // The old path is off: the key never goes in, the door does with no further start.
  SyncedAccount.clear()
  DeviceLinking.mode = .enforced
  client = YoClient(1)
  client.fresh = true
  if way == .item { SyncedAccount.items[id] = item(id, signedOut: true) }
  var store = try await signedIn(way, client)
  if way == .item { check(!store.wordsSaved, "its recovery key is not called saved before it was shown") }
  try await soon { SyncedAccount.items[id]?.door != nil }
  check(SyncedAccount.keysIn == 0, "\(way): the account key went into the keychain again")
  check(SyncedAccount.items[id]?.door.map(client.opens.contains) == true, "\(way): its door is in")
  check(SyncedAccount.items[id]?.signedOut != true && !SyncedAccount.needsSave(id), "\(way): and nothing is due")

  // No vault now, no answer of the hub, or the keychain takes nothing: what was there is there still, for a phone that
  // is lost now, and no key comes in where there was none. The next start goes on.
  for hinder in 0..<3 {
    SyncedAccount.clear()
    client = YoClient(1)
    client.fresh = true
    let before = way == .item ? item(id) : nil
    SyncedAccount.items[id] = before
    client.refused = hinder == 0
    // Not said is not the dry run, whatever was said last.
    (DeviceLinking.mode, DeviceLinking.heard) = hinder == 1 ? (.dryRun, false) : (.enforced, true)
    SyncedAccount.full = hinder == 2
    if hinder == 1 { client.refused = true }
    store = try await signedIn(way, client)
    try await Task.sleep(for: .milliseconds(100))
    check(SyncedAccount.items[id] == before, "\(way) \(hinder): the item of before changed without a door")
    check(SyncedAccount.needsSave(id), "\(way) \(hinder): tried again")
    (DeviceLinking.mode, DeviceLinking.heard) = (.enforced, true)
    (client.refused, SyncedAccount.full) = (false, false)
    _ = await Store.started(client)
    check(SyncedAccount.items[id]?.door.map(client.opens.contains) == true, "\(way) \(hinder): then the door goes in")
    check(SyncedAccount.keysIn == 0, "\(way) \(hinder): and never the key")
  }
  // The keychain not readable: nothing over it, nothing taken out.
  SyncedAccount.clear()
  client = YoClient(1)
  client.fresh = true
  let there = item(id)
  SyncedAccount.items[id] = there
  store = Store()
  store.registered = client
  SyncedAccount.unreadable = true
  if way == .item { check(try await store.restore(synced: there), "signed in") } else { store = try await signedIn(way, client) }
  try await Task.sleep(for: .milliseconds(100))
  check(SyncedAccount.items[id] == there, "\(way): written over an item that could not be read")
  SyncedAccount.unreadable = false

  // The dry run and a hub that does not show the vault: the account key is the item's, as ever.
  for mode in [YoVaultMode.dryRun, .notShown] {
    for heard in [true, false] {
      SyncedAccount.clear()
      (DeviceLinking.mode, DeviceLinking.heard) = (mode, heard)
      client = YoClient(1)
      client.fresh = true
      if way == .item { SyncedAccount.items[id] = item(id, signedOut: true) }
      _ = try await signedIn(way, client)
      DeviceLinking.heard = true
      _ = await Store.started(client)
      try await soon { SyncedAccount.items[id] != nil }
      let now = SyncedAccount.items[id]
      check(now?.accountKey == accountKey && now?.signedOut != true, "\(way) \(mode) \(heard): backed up")
      try await Task.sleep(for: .milliseconds(50))
    }
  }
  (DeviceLinking.mode, DeviceLinking.heard) = (.enforced, true)
}
// The name registered anew with the key of an account that was deleted: the item of that one opens it, so it stays
// until the new one's is in.
SyncedAccount.clear()
client = YoClient(1)
(client.fresh, client.refused) = (true, true)
let deleted = Data([5])
SyncedAccount.items[deleted] = item(deleted)
_ = try await signedIn(.item, client, renamed: deleted)
try await Task.sleep(for: .milliseconds(100))
check(SyncedAccount.items[deleted] == item(deleted), "the only way back is gone")
check(SyncedAccount.items[id] == nil, "the account key went into an item of its own")
SyncedAccount.clear()
client = YoClient(1)
client.fresh = true
SyncedAccount.items[deleted] = item(deleted)
_ = try await signedIn(.item, client, renamed: deleted)
try await soon { SyncedAccount.items[deleted] == nil }
check(SyncedAccount.items[deleted] == nil && SyncedAccount.items[id]?.door != nil, "the new one's door alone")
print("ok: an account of before signed in by its key keeps its item until the door is in, and no key comes in")

// By the recovery key of an account from before the vault that has its 16 devices: the person chooses which one goes,
// and only that one does. Given up: nobody goes, and nothing of the sign-in is here.
let sixteen = YoError.DeviceLimit(devices: (1...16).map { YoDevice(number: $0) })
for pick in [UInt8(4), nil] {
  SyncedAccount.clear()
  let store = Store()
  (store.registered, store.refusals, store.pick) = (YoClient(1), [sixteen], pick)
  let sealed = try JSONEncoder().encode(BackupRecord.Sealed(account: Account(userID: id), accountKey: accountKey))
  var ended: (any Error)?
  do { try await store.restore(YoOpenedBackup(sealed: sealed), typed: "key") } catch { ended = error }
  check(store.shown == [Array(1...16)], "asked once, with all of them: \(store.shown) \(ended.map { "\($0)" } ?? "")")
  if pick != nil {
    check(ended == nil && store.tried == [nil, 4] && store.account?.userID == id, "in the chosen one's place: \(store.tried)")
    check(RecoveryWords.kept == "key", "signed in as ever")
  } else {
    check(ended is CancellationError && store.tried == [nil], "given up: \(store.tried)")
    check(store.account == nil && store.client == nil && RecoveryWords.kept == nil && SyncedAccount.items.isEmpty, "nothing half done")
  }
}
print("ok: the keychain gets a door, never the account key once the old path is off, and nothing for a failed read")
