import Foundation

func check(_ ok: Bool, _ what: String, line: Int = #line) {
  guard ok else { print("FAILED line \(line): \(what)"); exit(1) }
}

// What the steps use of the app, as little as they need.
final class YoClient: @unchecked Sendable {
  var closed = false
  func isClosed() -> Bool { closed }
  func ownDevices() throws -> [Int] {
    asked()
    return Array(0..<devices)
  }
  /// Run while the hub is asked for the devices.
  var asked: () -> Void = {}
  var devices = 1
  var vault = false
  var doors: [Data] = []
  func hasVault() -> Bool { vault }
  func addPasskeyDoor(prf: Data, credential: Data, name: String) throws -> Data {
    doors.append(prf)
    return prf
  }
}
enum YoError: Error { case Save(message: String), Network, Closed }
enum AccountError: Error { case noBackup, noPRF, keychain, hub(YoError) }
@MainActor enum RecoveryWords {
  static var staged: String?
  static var saved: String?
  static func load() -> String? { locked ? nil : saved }
  /// Staged by this app, whose keys leave their screen only once saved: nobody holds it.
  static var unseen = false
  static var unsaved: Bool { pending() != nil && load() == nil && (markFails || !unseen) }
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
  static func unstage() { (staged, unseen) = (nil, false) }
  static func delete() { (staged, saved, unseen) = (nil, nil, false) }
  static func works() { (locked, markFails) = (false, false) }
  static func pending() -> String? { locked ? nil : staged }
  static func stage(_ key: String) throws { staged = key }
}
enum YoPasskeyDoor { case none, new(prf: Data) }
enum Diagnostics {
  static func failure(_ error: AccountError) -> AccountError { error }
  static func expected(_ error: AccountError) -> AccountError { error }
}
enum BackupRecord {
  static let prfSalt = Data()
  static func newKey() -> Data { Data() }
}
@MainActor enum RecoveryCode {
  static var made = 0
  static func make() -> String { made += 1; return "key \(made)" }
}
struct Passkeys { func ask(salt: Data, only: Data) async throws -> (prf: Data?, userID: Data) { (Data([7]), Data()) } }
struct Account {
  var userID = Data([1])
  var byPasskey = false
  var byCode: Bool? = nil
  var codeAuth: Bool? = nil
  var passkeyAuth: Bool? = nil
  var secured: Bool { byPasskey || byCode == true }
}

@MainActor final class Store {
  var account: Account? = Account()
  var client: YoClient? = YoClient()
  let session = 0
  var securing: (k: Data, code: String)?
  var newPasskey: Data?
  var passkeyTurnedOff = false
  var hasVault = false
  var inVault = false
  var vaultHasRecoveryKey = false
  let vaultPasskeys: [Data] = []
  let passkeys = Passkeys()
  /// The keys the hub was given, and what its next answers are (none left: taken).
  var put: [String] = []
  var answers: [YoError] = []
  /// Run while the hub is asked.
  var meanwhile: () -> Void = {}

  /// The passkeys the hub was given with them.
  var prfs: [Data] = []
  /// The hub took the next one, and its answer is lost.
  var loses = false
  /// Opened again after a closed client, as `reopenClosed` does; nil: it does not open.
  var reopens: YoClient?

  var wordsSaved = true
  init() {
    RecoveryWords.delete()
    RecoveryWords.works()
  }

  enum Door { case set(Data) }
  func rewrap(_ door: Door, replace: Bool = false) async throws {}
  /// What the hub says of the place the key would take.
  enum Place { case first, anew, done, vault, vaultDone }
  var says = Place.first
  var asks: RecoveryReplaces?
  func place(for code: String, of account: Account, by client: YoClient, replace: Bool) async throws -> Place {
    if client.closed { throw AccountError.hub(.Closed) }
    if let asks, !replace { throw asks }
    if put.contains(code) { return .done }
    return replace ? .anew : says
  }
  func hub<T: Sendable>(_ work: @escaping @Sendable (YoClient) throws -> T) async throws -> T {
    guard let client else { throw AccountError.noBackup }
    do { return try work(client) } catch let error as YoError { throw AccountError.hub(error) }
  }
  func refreshVault() async {}
  func clientSoon(seconds: Int, while still: () -> Bool) async -> YoClient? {
    for _ in 0..<seconds * 10 where client == nil && still() { try? await Task.sleep(for: .milliseconds(100)) }
    return client
  }
  func reopenClosed() async -> Bool {
    guard let reopens else { return false }
    client = reopens
    return true
  }
  func put(
    _ account: Account, code: String, passkey: YoPasskeyDoor, by client: YoClient, first: Bool, done: Bool
  ) async throws {
    guard client === self.client else { throw CancellationError() }
    try await Task.sleep(for: .milliseconds(20))
    meanwhile()
    if client.closed { throw AccountError.hub(.Closed) }
    if RecoveryWords.locked { throw AccountError.keychain }
    if !answers.isEmpty { throw AccountError.hub(answers.removeFirst()) }
    if !done { put.append(code) }
    (RecoveryWords.staged, RecoveryWords.saved) = (nil, code)
    if case .new(let prf) = passkey { prfs.append(prf) }
    if loses {
      loses = false
      (RecoveryWords.staged, RecoveryWords.saved) = (code, nil)
      throw AccountError.hub(.Network)
    }
    guard client === self.client else { throw CancellationError() }
  }

  /// As `AccountStore.reset`, for these steps.
  func reset() { account = nil; client = nil; securing = nil }

// STEPS
}

/// Two taps: the second waits behind the first. What each came to (nil: kept).
@MainActor func twice(_ store: Store) async -> [Error?] {
  func keep() async -> Error? { do { try await store.keepWords(); return nil } catch { return error } }
  async let first = keep()
  async let second = keep()
  return await [first, second]
}

// The first kept the key: the second is about the same key, kept. One backup, no "We couldn't find your account".
var store = Store()
var key = store.secureWords()
var ends = await twice(store)
check(ends.allSatisfy { $0 == nil }, "a second tap fails though the key is kept: \(ends)")
check(store.put == [key], "kept once: \(store.put)")
check(store.account?.secured == true && store.securing == nil, "secured")

// The first refused for a moment ("Busy"): its next try comes behind the second, which kept the key.
store = Store()
key = store.secureWords()
store.answers = [.Save(message: "Busy")]
ends = await twice(store)
check(ends.allSatisfy { $0 == nil }, "a try again fails though the key is kept: \(ends)")
check(store.put == [key], "kept once after Busy: \(store.put)")

// The first failed: nothing is kept, so the second puts the key itself.
store = Store()
key = store.secureWords()
store.answers = [.Network]
ends = await twice(store)
check(ends.filter { $0 == nil }.count == 1 && store.put == [key], "the second keeps what the first could not: \(ends)")

// Never "kept" without a backup: both refused; no client, and none in time; signed out while waiting, also when
// another account, secured, is there by then.
store = Store()
_ = store.secureWords()
store.answers = [.Network, .Network]
ends = await twice(store)
check(ends.allSatisfy { $0 != nil } && store.put.isEmpty && store.account?.secured == false, "not kept is told")

store = Store()
_ = store.secureWords()
store.client = nil
store.clientWait = 1
ends = await twice(store)
check(ends.allSatisfy { $0 != nil } && store.put.isEmpty, "without a client nothing is kept, and it is told")

store = Store()
_ = store.secureWords()
store.answers = [.Network]
store.meanwhile = { [store] in
  store.reset()
  store.account = Account(userID: Data([2]), byCode: true)
  store.client = YoClient()
}
ends = await twice(store)
check(ends.allSatisfy { $0 != nil }, "another account's key is not this one: \(ends)")

@MainActor func keep(_ store: Store) async -> Error? {
  do { try await store.keepWords(); return nil } catch { return error }
}

// The state being opened again as the key is kept (`watchState`): waited for, then kept through the new client.
store = Store()
key = store.secureWords()
store.client = nil
Task { [store] in
  try? await Task.sleep(for: .milliseconds(250))
  store.client = YoClient()
}
var end = await keep(store)
check(end == nil && store.put == [key], "kept once the client is back: \(String(describing: end))")

// Not back in time: told as not saved, within the time, and the next tap saves the very same key.
store = Store()
key = store.secureWords()
store.client = nil
store.clientWait = 1
let began = ContinuousClock.now
end = await keep(store)
check(end != nil, "told as not saved: \(String(describing: end))")
check(ContinuousClock.now - began < .seconds(3), "a bounded wait")
check(store.secureWords() == key, "the key written down is still the one")
store.client = YoClient()
end = await keep(store)
check(end == nil && store.put == [key], "the second tap saves the key written down: \(store.put)")

// Saved, but not known to be with the person before it was seen or shared.
check(!store.wordsSaved, "not called saved by saving alone")

// Another key is there, or may be: asked, nothing written; then replaced.
for sure in [true, false] {
  store = Store()
  key = store.secureWords()
  store.asks = RecoveryReplaces(sure: sure)
  end = await keep(store)
  check((end as? RecoveryReplaces)?.sure == sure && store.put.isEmpty && store.secureWords() == key, "asked first")
  do { try await store.keepWords(replace: true) } catch { check(false, "said so: \(error)") }
  check(store.put == [key], "then replaced by the key on the screen")
}

// The next start: the key made before is still the one, and it is saved by itself, but not called saved; nothing where
// another is there, or the account has more devices.
@MainActor func startedAgain(_ change: (Store) -> Void) async -> (Store, String) {
  let before = Store()
  let key = before.secureWords()
  let next = Store()
  RecoveryWords.staged = key  // left so by the app before this one, or by a save whose answer was lost
  change(next)
  await next.rescueWords()
  return (next, key)
}
(store, key) = await startedAgain { _ in }
check(store.put == [key] && store.account?.secured == true && !store.wordsSaved, "saved at the start: \(store.put)")
(store, key) = await startedAgain { $0.asks = RecoveryReplaces(sure: true) }
check(store.put.isEmpty && store.secureWords() == key, "another key stays")
(store, key) = await startedAgain { $0.asks = RecoveryReplaces(sure: false) }
check(store.put.isEmpty && RecoveryWords.unsaved, "in doubt nothing")
(store, key) = await startedAgain { $0.client?.devices = 2 }
check(store.put.isEmpty && RecoveryWords.unsaved, "nor with another device")
(store, key) = await startedAgain { $0.account?.byCode = true }
check(store.put.isEmpty, "nor on a secured account")

// One this app staged, its save's end unknown: taken over only if the hub has it, else gone. Nobody has seen it.
(store, key) = await startedAgain { _ in RecoveryWords.unseen = true }
check(store.put.isEmpty && RecoveryWords.staged == nil && store.account?.secured == false, "a key nobody saw is not saved")
(store, key) = await startedAgain {
  RecoveryWords.unseen = true
  $0.put = [RecoveryWords.staged!]
}
check(store.put == [key] && store.account?.secured == true && !store.wordsSaved, "the hub has it: taken over, not called saved")
for sure in [true, false] {
  (store, key) = await startedAgain {
    RecoveryWords.unseen = true
    $0.asks = RecoveryReplaces(sure: sure)
  }
  check(store.put.isEmpty && RecoveryWords.staged == nil, "nor where another is, or may be")
}
(store, key) = await startedAgain {
  RecoveryWords.unseen = true
  $0.client?.closed = true
}
check(store.put.isEmpty && RecoveryWords.staged == key, "not known now: the next start asks again")

// The phone locked while the hub is asked: nothing it holds is taken for gone, whoever has the key and whether the hub does.
for unseen in [false, true] {
  for there in [false, true] {
    (store, key) = await startedAgain {
      RecoveryWords.unseen = unseen
      if there { $0.put = [RecoveryWords.staged!] }
      $0.client?.asked = { MainActor.assumeIsolated { RecoveryWords.locked = true } }
    }
    check(RecoveryWords.staged == key && RecoveryWords.unseen == unseen, "deleted for a read that failed (\(unseen), \(there))")
    check(store.put == (there ? [key] : []) && store.account?.secured == false, "nor anything saved")
  }
}
// The note alone not read: the key is not taken for one someone holds.
(store, key) = await startedAgain { _ in
  RecoveryWords.unseen = true
  RecoveryWords.markFails = true
}
check(store.put.isEmpty && RecoveryWords.staged == key, "a key nobody saw is saved for a read that failed")
// Another key staged meanwhile is not the one the hub was asked about.
(store, key) = await startedAgain {
  RecoveryWords.unseen = true
  $0.client?.asked = { MainActor.assumeIsolated { RecoveryWords.staged = "other" } }
}
check(RecoveryWords.staged == "other", "only the key asked about goes")
// Opened while a read fails: no other key is made in place of one that may be there.
store = Store()
(RecoveryWords.staged, RecoveryWords.locked) = ("shared", true)
_ = store.secureWords()
RecoveryWords.works()
check(store.secureWords() == "shared", "the key someone holds is still the one")

// A key made for its screen or beneath a passkey, never handed over: not kept as one to save at the next start.
store = Store()
_ = store.secureWords()
check(!RecoveryWords.unsaved, "a key nobody has seen is not one to rescue")

// A passkey for an account whose vault came meanwhile: a door of its own, whatever recovery key is there; not asked.
for secured in [false, true] {
  store = Store()
  _ = store.secureWords()
  store.account?.byCode = secured
  store.newPasskey = Data([9])
  store.client?.vault = true
  store.asks = RecoveryReplaces(sure: true)
  do { try await store.checkPasskey() } catch { check(false, "a passkey takes no key's place: \(error)") }
  check(store.client?.doors == [Data([7])] && store.put.isEmpty && store.wordsSaved, "only the passkey's door")
  check(store.account?.byPasskey == true && store.account?.passkeyAuth == true, "and it is on")
}

// A passkey for an account in a vault: no recovery key nobody has seen goes in with it.
store = Store()
_ = store.secureWords()
store.newPasskey = Data([9])
store.says = .vault
do { try await store.checkPasskey() } catch { check(false, "a passkey's door: \(error)") }
check(store.account?.byCode != true && store.account?.byPasskey == true, "only the passkey")

// The client closed under the save, or replaced while the hub was asked: again through the one open now.
store = Store()
key = store.secureWords()
store.client?.closed = true
store.reopens = YoClient()
end = await keep(store)
check(end == nil && store.put == [key], "kept through the client opened again: \(String(describing: end))")

store = Store()
key = store.secureWords()
store.meanwhile = { [store] in if store.put.isEmpty { store.client = YoClient() } }
end = await keep(store)
check(end != nil && store.secureWords() == key, "replaced meanwhile: told, with the same key kept")
end = await keep(store)
check(end == nil && store.put == [key] && store.account?.secured == true, "the next tap: \(String(describing: end))")

store = Store()
_ = store.secureWords()
store.client?.closed = true
store.clientWait = 1
end = await keep(store)
check(end != nil && store.put.isEmpty, "a client that stays closed: \(String(describing: end))")

// The hub's answer lost: told as failed, and the same key again.
store = Store()
key = store.secureWords()
store.loses = true
end = await keep(store)
check(end != nil && store.account?.secured == false, "not known to be saved: not said so")
end = await keep(store)
check(end == nil && store.put == [key], "the same key again, which the hub has: \(store.put)")

// The passkey the same way: the one made is tried and saved once the client is back, with the same key.
store = Store()
key = store.secureWords()
store.newPasskey = Data([9])
store.client = nil
Task { [store] in
  try? await Task.sleep(for: .milliseconds(150))
  store.client = YoClient()
}
do { try await store.checkPasskey() } catch { check(false, "the passkey waits for the client: \(error)") }
check(store.prfs == [Data([7])] && store.put == [key] && store.newPasskey == nil, "the passkey is saved")

store = Store()
_ = store.secureWords()
store.newPasskey = Data([9])
store.client = nil
store.clientWait = 1
do { try await store.checkPasskey(); check(false, "a passkey not saved is told") } catch {
  check( store.newPasskey == Data([9]), "not saved, and the same passkey is tried again")
}

print("keep words: ok")
