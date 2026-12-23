// Run by vault-ways.sh: a vault, a password manager and a phone's settings without the app or the core.
import Foundation

struct Locked: Error {}
func check(_ ok: Bool, _ what: String, line: Int = #line) {
  if !ok { print("FAILED line \(line): \(what)"); exit(1) }
}

struct YoVaultDoor: Sendable {
  var kind: UInt8
  var id: Data
  var createdMs: UInt64
  var confirmed = false
  var credential: Data?
}
struct VaultPasskey: Sendable {
  let credential: Data?
  init(_ door: YoVaultDoor) { credential = door.credential }
}
final class YoClient: @unchecked Sendable {
  var doors: [YoVaultDoor] = []
  var offline = false
  func hasVault() -> Bool { true }
  func inVault() -> Bool { false }
  func vaultSync() throws {}
  func vaultDoors() -> [YoVaultDoor] { doors }
  func confirmDoor(kind: UInt8) throws {
    if offline { throw Locked() }
    for i in doors.indices where doors[i].kind == kind { doors[i].confirmed = true }
  }
  func addPasskeyDoor(prf: Data, credential: Data, name: String) throws -> Data {
    doors.append(YoVaultDoor(kind: 2, id: prf, createdMs: 50, credential: credential))
    return prf
  }
}
enum Hub { @MainActor static func run<T: Sendable>(_ work: @Sendable () throws -> T) async throws -> T { try work() } }
enum AccountError: Error { case noBackup, noPRF }
enum Diagnostics {
  static func failure(_ e: AccountError) -> AccountError { e }
  static func expected(_ e: AccountError) -> AccountError { e }
}
enum BackupRecord { static let prfSalt = Data([0]) }
struct Kept { var mayBeHeld = false; var saved: String?; var staged: String? }
enum RecoveryWords { static func read() throws -> Kept { Kept() }; static func delete() {} }
enum SyncedAccount { static func dropRecoveryKey(_: Data, inVault: Bool) {} }
struct Account { var userID = Data([1]); var byPasskey = false; var passkeyAuth: Bool? }

/// A password manager: one passkey for each account, a new one in place of the one before.
@MainActor final class Passkeys {
  struct Made: Codable, Equatable { let credential: Data; let securityKey: Bool }
  struct Answer { let credentialID: Data; let userID: Data; let prf: Data? }
  var held: Data?
  var user = Data([1])
  var made = 0
  var securityKey = false
  var cancels = false
  var asked: [(only: Data?, securityKeys: Bool?)] = []
  func make(name: String, userID: Data, excluding: [Data], securityKeys: Bool) async throws -> Made {
    made += 1
    held = Data([100 + UInt8(made)])
    return Made(credential: held!, securityKey: securityKey)
  }
  func ask(salt: Data, only: Data?, securityKeys: Bool?) async throws -> Answer {
    asked.append((only, securityKeys))
    guard !cancels, let held, only == nil || only == held else { throw CancellationError() }
    return Answer(credentialID: held, userID: user, prf: Data(repeating: held[0], count: 32))
  }
}

@MainActor final class Store {
  var client: YoClient? = YoClient()
  var account: Account? = Account()
  var inVault = false
  var hasVault = true
  var vaultPasskeys: [VaultPasskey] = []
  var vaultRecoveryKeyConfirmed = false
  var vaultHasRecoveryKey = false
  let passkeys = Passkeys()
  var wordsSaved = UserDefaults.standard.object(forKey: "recovery.saved") as? Bool ?? true {
    didSet { UserDefaults.standard.set(wordsSaved, forKey: "recovery.saved") }
  }
  static func passkeyName(_: Account) -> String { "" }
  func still(_ client: YoClient) throws { if client !== self.client { throw CancellationError() } }
  func hub<T>(_ work: (YoClient) throws -> T) async throws -> T { try work(client!) }
// STEPS
}

let names = ["recovery.saved", "recovery.confirming", "passkey.pending", "passkey.taken"]
@MainActor func phone(_ prepare: (Store) -> Void = { _ in }, saved: Bool? = nil, keep: Bool = false) -> Store {
  if !keep { names.forEach(UserDefaults.standard.removeObject) }
  if let saved { UserDefaults.standard.set(saved, forKey: "recovery.saved") }
  let store = Store()
  prepare(store)
  return store
}
func key(_ id: UInt8, made: UInt64) -> YoVaultDoor { YoVaultDoor(kind: 1, id: Data([id]), createdMs: made) }
let keychain = YoVaultDoor(kind: 3, id: Data([3]), createdMs: 5)
@MainActor func before(_ store: Store) {
  store.account = Account(byPasskey: true, passkeyAuth: true)
  store.passkeys.held = Data([7])
}

// A passkey of before the vault: shown, asked as it is, and none made that would take its place.
var store = phone(before)
await store.refreshVault()
check(store.passkeyToConfirm, "the list says nothing of it")
try await store.confirmVaultPasskey()
check(store.passkeys.made == 0 && store.passkeys.asked[0].only == nil, "asked, not made")
check(store.vaultPasskeys.first?.credential == Data([7]) && !store.passkeyToConfirm, "its door, under its own id")
store.client!.doors = []
await store.refreshVault()
check(!store.passkeyToConfirm, "removed later: none to confirm")

// Another account's passkey picked: no door.
store = phone(before)
store.passkeys.user = Data([2])
check((try? await store.confirmVaultPasskey()) == nil && store.client!.doors.isEmpty, "another account's")

// Given up in the second step: kept over a start, and tried again instead of making another.
for securityKey in [false, true] {
  store = phone { $0.passkeys.securityKey = securityKey }
  check(!store.passkeyToConfirm, "none yet")
  store.passkeys.cancels = true
  check((try? await store.addVaultPasskey()) == nil && store.client!.doors.isEmpty, "given up")
  let again = phone(keep: true)
  check(again.passkeyToConfirm, "forgotten")
  again.passkeys.held = store.passkeys.held
  try await again.confirmVaultPasskey()
  let asked = again.passkeys.asked[0]
  check(asked.only == store.passkeys.held && asked.securityKeys == securityKey, "asked by its kind alone")
  check(again.passkeys.made == 0 && again.vaultPasskeys.count == 1 && !again.passkeyToConfirm, "its door")
}

// The recovery key: what the vault notes, made up for where this phone knows better.
for (saved, made, confirmed) in [(true, 5, true), (false, 5, false), (nil, 5, false), (true, 8, false)] as [(Bool?, UInt64, Bool)] {
  store = phone({ $0.client!.doors = [key(1, made: made), keychain] }, saved: saved)
  await store.refreshVault()
  check(store.vaultRecoveryKeyConfirmed == confirmed, "saved \(String(describing: saved)), made \(made)")
}
// Saved on its screen without a connection: noted at the next start, unless another key took its place.
for replaced in [false, true] {
  store = phone {
    $0.client!.doors = [key(1, made: 8), keychain]
    $0.client!.offline = true
  }
  store.markWordsSaved(true)
  for _ in 0..<100 where UserDefaults.standard.data(forKey: "recovery.confirming") == nil { await Task.yield() }
  for _ in 0..<100 { await Task.yield() }
  check(!store.vaultRecoveryKeyConfirmed, "not there yet")
  store.client!.offline = false
  if replaced { store.client!.doors = [key(2, made: 9), keychain] }
  await store.refreshVault()
  check(store.vaultRecoveryKeyConfirmed == !replaced, "replaced \(replaced)")
}
check(!RecoveryRules.keyOn(vault: true, confirmed: false, secured: true, saved: true, here: true), "on as the vault notes it")
check(RecoveryRules.keyOn(vault: true, confirmed: true, secured: true, saved: false, here: true), "also from another device")
check(RecoveryRules.keyOn(vault: false, confirmed: false, secured: true, saved: true, here: true), "no vault")
names.forEach(UserDefaults.standard.removeObject)
print("vault ways: ok")
