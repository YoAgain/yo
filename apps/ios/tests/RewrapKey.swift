import Foundation

func check(_ ok: Bool, _ what: String, line: Int = #line) {
  guard ok else { print("FAILED line \(line): \(what)"); exit(1) }
}

// What the steps use of the app, as little as they need.
struct YoRecord: Sendable { var byPasskey = Data(), authPasskey = Data() }
struct YoOpenedBackup: Sendable { var record: YoRecord, sealed = Data() }
enum YoDoor: Sendable { case recoveryKey(key: String) }
enum YoPasskeyDoor: Sendable { case none, new(prf: Data), keep(record: YoRecord) }
enum YoError: Error { case Refused(status: UInt16), State, Network }
enum AccountError: Error { case noBackup, noPRF, keychain, hub(YoError) }
struct YoVaultDoor: Sendable { var kind: UInt8 }

/// The account's one record at the hub, and what it says of it (`says` false: today's hub, nothing).
final class TheHub: @unchecked Sendable {
  var key: String?
  var record = YoRecord()
  var says = true
  /// Its answer to the next save is lost.
  var loses = false
  /// It refuses the next save so.
  var refuses: UInt16?
  func open(_ door: YoDoor) -> YoOpenedBackup? {
    guard case .recoveryKey(let asked) = door, asked == key else { return nil }
    return YoOpenedBackup(record: record)
  }
}
nonisolated(unsafe) var theHub = TheHub()
func openBackup(transport: Int, userId: Data?, door: YoDoor) throws -> YoOpenedBackup? { theHub.open(door) }
enum Hub {
  static let transport = 0
  static func run<T: Sendable>(reportErrors: Bool = true, _ work: @Sendable () throws -> T) async throws -> T {
    try work()
  }
}

final class YoClient: @unchecked Sendable {
  var vault = false
  var waiting = false
  func hasVault() -> Bool { vault }
  func inVault() -> Bool { vault || waiting }
  func vaultSync() throws {}
  func vaultDoors() -> [YoVaultDoor] { [] }
  func recoveryKeyDoorCurrent(recoveryKey: String) -> Bool { false }
  func setRecoveryKeyDoor(recoveryKey: String) throws {}
  func addPasskeyDoor(prf: Data, credential: Data, name: String) throws -> Data { prf }
  func accountSecret() -> Data { Data() }
  func hasBackup() throws -> Bool? { theHub.says ? theHub.key != nil : nil }
  func putBackup(sealed: Data, recoveryKey: String, passkey: YoPasskeyDoor) throws {
    theHub.key = recoveryKey
    switch passkey {
    case .none: theHub.record = YoRecord()
    case .new(let prf): theHub.record = YoRecord(byPasskey: prf, authPasskey: prf)
    case .keep(let record): theHub.record = record
    }
    if theHub.loses { throw YoError.Network }
  }
  func putFirstBackup(sealed: Data, recoveryKey: String, passkey: YoPasskeyDoor) throws {
    if let status = theHub.refuses { throw YoError.Refused(status: status) }
    guard theHub.says else { throw YoError.Refused(status: 405) }
    guard theHub.key == nil else { throw YoError.Refused(status: 409) }
    try putBackup(sealed: sealed, recoveryKey: recoveryKey, passkey: passkey)
  }
}
@MainActor enum RecoveryWords {
  static var staged: String?
  static var saved: String?
  static func load() -> String? { locked ? nil : saved }
  static func pending() -> String? { locked ? nil : staged }
  /// The phone is locked: every read fails, a deletion does not. `markFails`: only the note's read does.
  static var locked = false
  static var markFails = false
  struct Locked: Error {}
  struct Kept {
    var saved: String?
    var staged: String?
    var unseen: Bool
    var mayBeHeld: Bool { staged != nil && saved == nil && !unseen }
  }
  static func read() throws -> Kept {
    if locked || markFails { throw Locked() }
    return Kept(saved: saved, staged: staged, unseen: unseen)
  }
  static func unstage(_ key: String) { if !locked, staged == key { unstage() } }
  static var unseen = false
  static func stage(_ key: String) throws {
    if staged != key { unseen = true }
    staged = key
  }
  static func unstage() { (staged, unseen) = (nil, false) }
  static func settle(_ key: String) throws { (staged, saved) = (nil, key) }
  static func delete() { (staged, saved) = (nil, nil) }
  static var unsaved: Bool { staged != nil && saved == nil && !unseen }
}
enum Diagnostics {
  static func failure(_ error: AccountError) -> AccountError { error }
  static func expected(_ error: AccountError) -> AccountError { error }
  @discardableResult static func attempt<T>(_ work: () throws -> T) -> T? { try? work() }
}
enum BackupRecord {
  static let prfSalt = Data()
  struct Sealed: Codable { var account: Account, accountKey: Data, code: String? }
}
struct Passkeys { func ask(salt: Data) async throws -> (prf: Data?, userID: Data) { (Data([7]), Data([1])) } }
struct Account: Codable {
  var userID = Data([1])
  var byPasskey = false
  var byCode: Bool? = nil
  var codeAuth: Bool? = nil
  var passkeyAuth: Bool? = nil
  var secured: Bool { byPasskey || byCode == true }
}

@MainActor final class Store {
  var account: Account?
  var client: YoClient? = YoClient()
  let session = 0
  func still(_ session: Int) throws { if session != self.session { throw CancellationError() } }
  var passkeyTurnedOff = false
  let passkeys = Passkeys()
  init(_ account: Account, here: String?) {
    self.account = account
    (RecoveryWords.staged, RecoveryWords.saved, RecoveryWords.unseen) = (nil, here, false)
  }
  func still(_ client: YoClient) throws { guard client === self.client else { throw CancellationError() } }
  func backupTurn<T>(_ work: @MainActor () async throws -> T) async rethrows -> T { try await work() }
  func fetchBackup(by door: YoDoor, userID: Data?) async throws -> YoOpenedBackup {
    guard let opened = theHub.open(door) else { throw AccountError.noBackup }
    return opened
  }

// STEPS
}

let secured = Account(byCode: true, codeAuth: true)
@MainActor func end(_ work: () async throws -> Void) async -> Error? {
  do { try await work(); return nil } catch { return error }
}

// Another device made K2 while this phone still has K1. Whatever this phone does under K1, K2 stays unless the person
// said so.
for says in [true, false] {
  theHub = TheHub()
  (theHub.key, theHub.says) = ("K2", says)

  // The start, for a record from before the auth keys: nobody is there to be asked.
  var store = Store(Account(byCode: true), here: "K1")
  await store.addAuthKeys()
  check(theHub.key == "K2", "the start replaces another device's key (says \(says))")

  store = Store(secured, here: "K1")
  var error = await end { try await store.rewrap(.set(Data([7]))) }
  check(theHub.key == "K2", "a passkey added replaces another device's key (says \(says))")
  check((error as? RecoveryReplaces)?.sure == says, "and asks first: \(String(describing: error))")

  store = Store(Account(byPasskey: true, byCode: true, codeAuth: true, passkeyAuth: true), here: "K1")
  error = await end { try await store.removePasskey() }
  check(theHub.key == "K2" && error is AccountError, "a passkey removed replaces another device's key (says \(says))")
  check(store.account?.byPasskey == true && !store.passkeyTurnedOff, "nor is it said to be off")
}

// Its own key there: as always. None at all, as the hub says: the key here is the first again.
for there in ["K1", nil] {
  theHub = TheHub()
  theHub.key = there
  let store = Store(secured, here: "K1")
  check(await end { try await store.rewrap(.set(Data([7]))) } == nil, "a passkey added")
  check(theHub.key == "K1" && theHub.record.byPasskey == Data([7]) && store.account?.byPasskey == true, "beside the key")
  check(await end { try await store.removePasskey() } == nil, "a passkey removed")
  check(theHub.key == "K1" && theHub.record.byPasskey.isEmpty && store.account?.byPasskey == false, "the key stays")
}

/// A first save under "new", and what is left here of it to be saved at the next start.
@MainActor func firstSave(_ passkey: YoPasskeyDoor, _ change: (Store) -> Void) async -> (Error?, kept: Bool) {
  theHub = TheHub()
  let store = Store(Account(), here: nil)
  change(store)
  let error = await end {
    try await store.put(Account(byCode: true), code: "new", passkey: passkey, by: store.client!, first: true)
  }
  check(!RecoveryWords.unsaved, "nobody has seen it")
  return (error, RecoveryWords.staged != nil)
}
var (error, kept) = await firstSave(.none) { _ in theHub.loses = true }
check(error != nil && kept, "the answer lost: looked for at the next start")
for status in [UInt16(400), 429] {
  (error, kept) = await firstSave(.none) { _ in theHub.refuses = status }
  check(error != nil && !kept, "refused with \(status): surely not there")
}
(error, kept) = await firstSave(.none) { _ in theHub.refuses = 503 }
check(error != nil && kept, "503 may be in front of a hub that has it")
(error, kept) = await firstSave(.new(prf: Data([7]))) { _ in theHub.loses = true }
check(error != nil && !kept, "beneath a passkey nobody saw it: not saved by itself later")
(error, kept) = await firstSave(.none) { _ in theHub.key = "K2" }
check((error as? RecoveryReplaces)?.sure == true && !kept && theHub.key == "K2", "refused: surely not there")
(error, kept) = await firstSave(.none) { $0.client?.waiting = true }
check(error != nil && !kept && theHub.key == nil, "its vault not here yet: no key kept or sent the way of before")
(error, kept) = await firstSave(.none) { $0.client?.waiting = true; $0.account?.byPasskey = true }
check(error == nil && theHub.key == "new", "only a passkey, and no vault before a key is saved: it can be")

// The key here not read: none is written in its place, here or at the hub.
do {
  theHub = TheHub()
  let store = Store(Account(), here: nil)
  (RecoveryWords.staged, RecoveryWords.locked) = ("shared", true)
  let error = await end {
    try await store.put(Account(byCode: true), code: "new", passkey: .none, by: store.client!, first: true)
  }
  RecoveryWords.locked = false
  check(error != nil && RecoveryWords.staged == "shared" && theHub.key == nil, "the key someone holds stays")
}

print("rewrap key: ok")
