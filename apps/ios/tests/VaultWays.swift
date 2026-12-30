// Run by vault-ways.sh: a vault, a password manager and a phone's settings without the app or the core.
import Foundation
import Observation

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
enum YoBackupStatus { case none, safe, keychainOnly, onlyThisDevice }
func trKey(_ key: String) -> String { key }
struct VaultPasskey: Sendable {
  let credential: Data?
  init(_ door: YoVaultDoor) { credential = door.credential }
}
/// The account's devices on their way out (RemovedDevices.swift): none here.
@MainActor final class RemovedDevices {
  func open(_ user: String, client: @escaping () -> YoClient?, wentOut: @escaping () -> Void) {}
}

final class YoClient: @unchecked Sendable {
  func userId() -> String { "me" }
  var doors: [YoVaultDoor] = []
  var offline = false
  func hasVault() -> Bool { true }
  func inVault() -> Bool { false }
  var enforced = false
  func vaultEnforced() -> Bool { enforced }
  func keychainDoorCurrent(secret: Data) -> Bool { doors.contains { $0.kind == 3 && $0.id == secret } }
  func vaultSync() throws {}
  func vaultDoors() -> [YoVaultDoor] { doors }
  func confirmDoor(kind: UInt8) throws {
    if offline { throw Locked() }
    for i in doors.indices where doors[i].kind == kind { doors[i].confirmed = true }
  }
  func recoveryKeyDoorCurrent(recoveryKey: String) -> Bool {
    doors.contains { $0.kind == 1 && $0.id == Data(recoveryKey.utf8) }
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
enum RecoveryCode { static func parse(_ typed: String) -> String? { typed.isEmpty ? nil : typed } }
enum BackupRecord { static let prfSalt = Data([0]) }
struct Kept { var mayBeHeld = false; var saved: String?; var staged: String? }
/// The hub answered this run.
enum DeviceLinking { static let heard = true }
enum RecoveryWords { static func read() throws -> Kept { Kept() }; static func delete() {}; static func load() -> String? { nil } }
/// The iCloud Keychain and the note of what is not in it yet: neither is observed, as on an iPhone.
struct SyncedItem { var accountKey = Data(), door: Data?, signedOut: Bool? = false }
func syncedItemDoor(item: SyncedItem) -> Data? { item.door }
enum SyncedAccount {
  nonisolated(unsafe) static var items: [Data: SyncedItem] = [:]
  nonisolated(unsafe) static var pending: Set<Data> = []
  static func dropRecoveryKey(_: Data, inVault: Bool) {}
  static func needsSave(_ user: Data) -> Bool { pending.contains(user) }
  static func doorDue(_: Data) -> Bool { false }
  static func load(_ user: Data) -> SyncedItem? { try? read(user) }
  nonisolated(unsafe) static var locked = false
  static func read(_ user: Data) throws -> SyncedItem? {
    if locked { throw Locked() }
    return items[user]
  }
  static func save(_ account: Account, secret: Data, onlyIfMissing: Bool = false, inVault: Bool) {
    if items[account.userID]?.door != nil { pending.remove(account.userID) } else { pending.insert(account.userID) }
  }
}
struct Account: Equatable {
  var userID = Data([1]); var byPasskey = false; var passkeyAuth: Bool?; var byCode: Bool?
  var secured: Bool { byPasskey || byCode == true }
}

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

@MainActor @Observable final class Store {
  var client: YoClient? = YoClient()
  var account: Account? = Account()
  var inVault = false
  var hasVault = true
  var vaultPasskeys: [VaultPasskey] = []
  var vaultRecoveryKeyConfirmed = false
  var vaultHasRecoveryKey = false
  var secret: Data? = Data([9])
  func vaultStep() async {}
  let passkeys = Passkeys()
  var wordsSaved = UserDefaults.standard.object(forKey: "recovery.saved") as? Bool ?? true {
    didSet { UserDefaults.standard.set(wordsSaved, forKey: "recovery.saved") }
  }
  static func passkeyName(_: Account) -> String { "" }
  func still(_ client: YoClient) throws { if client !== self.client { throw CancellationError() } }
  let session = 0
  func still(_ session: Int) throws { if session != self.session { throw CancellationError() } }
  func hub<T>(_ work: (YoClient) throws -> T) async throws -> T { try work(client!) }
// STEPS
}

let names = ["recovery.saved", "recovery.confirming", "passkey.pending", "passkey.taken", "passkey.settled"]
@MainActor func phone(_ prepare: (Store) -> Void = { _ in }, saved: Bool? = nil, keep: Bool = false) -> Store {
  if !keep { names.forEach(UserDefaults.standard.removeObject) }
  if let saved { UserDefaults.standard.set(saved, forKey: "recovery.saved") }
  let store = Store()
  prepare(store)
  return store
}
func key(_ id: String, made: UInt64) -> YoVaultDoor { YoVaultDoor(kind: 1, id: Data(id.utf8), createdMs: made) }
let keychain = YoVaultDoor(kind: 3, id: Data([3]), createdMs: 5)
@MainActor func before(_ store: Store) {
  store.account = Account(byPasskey: true, passkeyAuth: true)
  store.passkeys.held = Data([7])
}

// A passkey of before the vault: shown, asked as it is, and none made that would take its place.
var store = phone(before)
await store.refreshVault()
check(store.passkeyToConfirm && store.asksForPasskey, "the list says nothing of it")
try await store.confirmVaultPasskey()
check(store.passkeys.made == 0 && store.passkeys.asked[0].only == nil, "asked, not made")
check(store.vaultPasskeys.first?.credential == Data([7]) && !store.passkeyToConfirm, "its door, under its own id")
check(!store.asksForPasskey && !phone(keep: true).asksForPasskey, "asked once is enough")
store.client!.doors = []
await store.refreshVault()
check(!store.passkeyToConfirm, "removed later: none to confirm")

// Nothing known of before (signed in on this phone after the move): asked before one is made; one that is a door already
// gets no second.
store = phone { $0.passkeys.held = Data([7]) }
await store.refreshVault()
check(!store.passkeyToConfirm && store.asksForPasskey, "none claimed, but asked")
store.client!.doors = [YoVaultDoor(kind: 2, id: Data([1]), createdMs: 1, credential: Data([7]))]
await store.refreshVault()
try await store.confirmVaultPasskey()
check(store.client!.doors.count == 1 && !store.asksForPasskey, "twice the same door")

// No question only for an account that began here and that this phone moved as its only device.
check(RecoveryRules.noPasskeyBefore(none: true, moved: true, devices: 1), "surely none")
for (none, moved, devices) in [(true, true, 2), (true, true, nil), (true, false, 1), (false, true, 1)] as [(Bool, Bool, Int?)] {
  check(!RecoveryRules.noPasskeyBefore(none: none, moved: moved, devices: devices), "not sure, but not asked")
}

// A key in the vault that nobody confirmed is said to be one, beside its switch.
check(RecoveryRules.keyNotConfirmed(vault: true, door: true, on: false), "not said")
for (vault, door, on) in [(true, true, true), (true, false, false), (false, true, false)] {
  check(!RecoveryRules.keyNotConfirmed(vault: vault, door: door, on: on), "said of none, or of one that is on")
}

// Security reads the ways back again with everything they rest on: also when the account moves into its vault with the
// page open, with no key confirmed and no passkey.
store = phone { $0.hasVault = false; $0.client!.doors = [keychain] }
var rests = store.waysKey
await store.refreshVault()
check(store.hasVault && store.waysKey != rests, "the vault made meanwhile")
for door in [key("k", made: 1), YoVaultDoor(kind: 2, id: Data([1]), createdMs: 1)] {
  rests = store.waysKey
  store.client!.doors.append(door)
  await store.refreshVault()
  check(store.waysKey != rests, "a door of kind \(door.kind)")
}
rests = store.waysKey
_ = try await store.confirmRecoveryKey("k")
check(store.waysKey != rests, "typed")
rests = store.waysKey
await store.refreshVault()
check(store.waysKey == rests, "nothing changed")

// The screen hears of what it rests on, as SwiftUI does: only what is observed makes it look again.
final class Heard: @unchecked Sendable { var it = false }
@MainActor func heard(_ store: Store, _ change: () async -> Void) async -> Bool {
  let heard = Heard()
  let before = withObservationTracking { store.waysKey } onChange: { heard.it = true }
  await change()
  return heard.it && store.waysKey != before
}
// Its own item: the iCloud Keychain brings the door after the page was read; in front again it is taken as saved.
store.inVault = true
await store.saveSyncedAgain()
SyncedAccount.pending = [store.account!.userID]
SyncedAccount.items[store.account!.userID] = SyncedItem(door: Data([3]))
check(!store.keychainRecoveryActive, "not taken as saved yet")
let came = await heard(store) { await store.saveSyncedAgain() }
check(store.keychainRecoveryActive && came, "its own item came: the warning stays")
// A device more with the banner of the one before still up, and one gone.
for _ in 1...2 {
  let more = await heard(store) { store.devicesChanged() }
  check(more, "a device come or gone")
}
SyncedAccount.items = [:]
SyncedAccount.pending = []

// The one red dot: only an account with no way back at all, and not before that is known.
let me = Data([1])
store = phone { $0.client!.doors = [] }
check(!store.needsWayBack, "a flash at the start")
await store.readWaysBack()
check(!store.needsWayBack, "the vault's step is still to come")
await store.readWaysBack(settled: true)
check(store.needsWayBack, "no way back at all")
SyncedAccount.items[me] = SyncedItem(accountKey: Data([9]))
await store.readWaysBack()
check(!store.needsWayBack && !store.hasOwnWay, "the iCloud Keychain has it, and nothing says the person has a way of their own")
store.client!.enforced = true
await store.readWaysBack()
check(store.needsWayBack, "the account key alone opens nothing once the vault holds")
SyncedAccount.items[me] = SyncedItem(door: Data([3]))
await store.readWaysBack()
check(store.needsWayBack, "a door taken out since")
store.client!.doors = [keychain]
await store.readWaysBack()
check(!store.needsWayBack, "its door opens it")
SyncedAccount.locked = true
await store.readWaysBack()
check(!store.needsWayBack, "a locked phone is no missing item")
(SyncedAccount.locked, SyncedAccount.items) = (false, [:])
await store.readWaysBack()
check(store.needsWayBack, "taken out of the keychain")
SyncedAccount.items[me] = SyncedItem(door: Data([3]), signedOut: true)
await store.readWaysBack()
check(!store.needsWayBack, "signed out on another iPhone it still opens the account")
SyncedAccount.items = [:]
await store.readWaysBack()
for own in [YoVaultDoor(kind: 2, id: Data([1]), createdMs: 1), YoVaultDoor(kind: 1, id: Data("k".utf8), createdMs: 1, confirmed: true)] {
  store.client!.doors = [own]
  await store.refreshVault()
  check(!store.needsWayBack && store.hasOwnWay, "a way of their own, kind \(own.kind)")
}
store.client!.doors = [key("k", made: 1)]
await store.refreshVault()
check(store.needsWayBack, "a key nobody saved")
store = phone { ($0.inVault, $0.hasVault) = (true, false) }
await store.readWaysBack(settled: true)
check(!store.needsWayBack, "its vault is not here yet: not known")
store = phone { ($0.inVault, $0.hasVault, $0.account) = (true, false, Account(byCode: true)) }
await store.readWaysBack(settled: true)
check(store.needsWayBack, "no vault is made for it: a key that is nowhere is no way back")
store = phone(before)
store.client!.doors = []
await store.readWaysBack(settled: true)
check(!store.needsWayBack, "the passkey of before the vault still opens its backup")
store.inVault = true
check(store.needsWayBack, "that backup is gone")

// "Only this device" is for the only one there is: not beside others, nor where their number is not known.
@MainActor func nudge(_ devices: Int?, _ status: YoBackupStatus = .onlyThisDevice) -> WaysBack.Nudge {
  WaysBack([], status, ownDoors: [], devices: devices).nudge
}
check(nudge(1) == .onlyThisDevice, "the only one")
for devices in [2, 3, nil] as [Int?] { check(nudge(devices) == .onlyLinkedDevices, "\(String(describing: devices)) called the only one") }
check(nudge(1, .safe) == .none && nudge(1, .keychainOnly) == .secondWay, "a way back")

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

// A recovery key that came with the vault, from 1.0.3 at once or by way of 1.1.0-RC1: whatever this phone said of it, it
// is not confirmed. Typed, it is, as it is; another one is not.
for saved in [true, false, nil] as [Bool?] {
  store = phone({ $0.client!.doors = [key("mine", made: 5), keychain] }, saved: saved)
  await store.refreshVault()
  check(!store.vaultRecoveryKeyConfirmed, "said by nobody, saved \(String(describing: saved))")
  check(!RecoveryRules.keySaved(vault: true, confirmed: store.vaultRecoveryKeyConfirmed, saved: store.wordsSaved, onScreen: false),
    "its screen says Saved")
  for wrong in ["", "other"] {
    let ok = try await store.confirmRecoveryKey(wrong)
    check(!ok && !store.vaultRecoveryKeyConfirmed, "another key confirms it")
  }
  let ok = try await store.confirmRecoveryKey("mine")
  check(ok && store.vaultRecoveryKeyConfirmed && store.client!.doors.filter { $0.kind == 1 }.map(\.id) == [Data("mine".utf8)], "typed")
}
// Turned off on another device: its screen follows the vault. A new key on the screen: whether it was saved from there.
check(RecoveryRules.keySaved(vault: true, confirmed: true, saved: false, onScreen: false), "confirmed on another device")
check(RecoveryRules.keySaved(vault: false, confirmed: false, saved: true, onScreen: true), "no vault")
check(!RecoveryRules.keySaved(vault: true, confirmed: true, saved: false, onScreen: true), "a new one, not saved yet")
check(!RecoveryRules.keySaved(vault: false, confirmed: false, saved: true, onScreen: false), "not on this phone")

// Saved on its screen without a connection: noted at the next start, unless another key took its place.
for replaced in [false, true] {
  store = phone {
    $0.client!.doors = [key("1", made: 8), keychain]
    $0.client!.offline = true
  }
  store.markWordsSaved(true)
  for _ in 0..<100 where UserDefaults.standard.data(forKey: "recovery.confirming") == nil { await Task.yield() }
  for _ in 0..<100 { await Task.yield() }
  check(!store.vaultRecoveryKeyConfirmed, "not there yet")
  store.client!.offline = false
  if replaced { store.client!.doors = [key("2", made: 9), keychain] }
  await store.refreshVault()
  check(store.vaultRecoveryKeyConfirmed == !replaced, "replaced \(replaced)")
}
check(!RecoveryRules.keyOn(vault: true, confirmed: false, secured: true, saved: true, here: true), "on as the vault notes it")
check(RecoveryRules.keyOn(vault: true, confirmed: true, secured: true, saved: false, here: true), "also from another device")
check(RecoveryRules.keyOn(vault: false, confirmed: false, secured: true, saved: true, here: true), "no vault")

// Signing out: in a vault its doors say whether a way back is left, not that this account once came in through a passkey.
store = phone(before)
store.client!.doors = [YoVaultDoor(kind: 2, id: Data([1]), createdMs: 1, credential: Data([7])), keychain]
await store.refreshVault()
check(store.hasWayBack, "its passkey")
store.client!.doors = [keychain]
await store.refreshVault()
check(store.account!.secured && !store.hasWayBack, "the last passkey removed, and nobody is told")
store.client!.doors = [key("mine", made: 60), keychain]
await store.refreshVault()
check(store.vaultHasRecoveryKey && !store.hasWayBack, "a key nobody has: turned off, or never saved")
store.client!.doors[0].confirmed = true
await store.refreshVault()
check(store.hasWayBack, "the recovery key is left")
store.client!.doors = [YoVaultDoor(kind: 2, id: Data([1]), createdMs: 1, credential: Data([7])), key("mine", made: 60)]
await store.refreshVault()
check(store.hasWayBack, "both")
// One of before the vault, not confirmed yet; and without a vault what this phone knows.
store = phone(before)
await store.refreshVault()
check(store.passkeyToConfirm && store.hasWayBack, "one of before the vault")
store.inVault = true
check(store.passkeyToConfirm && !store.hasWayBack, "the backup it opened is gone")
// One made here and not tried to the end: no door, and gone with the sign-out.
store = phone()
await store.refreshVault()
store.passkeys.cancels = true
try? await store.addVaultPasskey()
check(store.pendingPasskey != nil && store.passkeyToConfirm && !store.hasWayBack, "made, not tried")
store.passkeys.cancels = false
try await store.confirmVaultPasskey()
check(store.pendingPasskey == nil && store.hasWayBack, "tried: its door")
// The rule itself. Without a vault only what this phone knows; in one, never that.
@MainActor func back(
  vault: Bool = true, inVault: Bool = false, passkeys: Int = 0, key: Bool = false, before: Bool = false, taken: Bool = false,
  secured: Bool = false
) -> Bool {
  RecoveryRules.hasWayBack(
    vault: vault, inVault: inVault, passkeys: passkeys, recoveryKey: key, passkeyBefore: before, passkeyTaken: taken, secured: secured)
}
check(!back() && !back(secured: true) && !back(vault: false, passkeys: 1, key: true, before: true), "none")
check(back(vault: false, secured: true) && back(passkeys: 1) && back(key: true) && back(before: true), "each one alone")
check(back(inVault: true, passkeys: 1) && back(inVault: true, key: true) && !back(inVault: true, before: true), "the old backup gone")
check(!back(before: true, taken: true), "its place was taken, and that one removed")
for secured in [true, false] {
  store = phone { $0.hasVault = false; $0.account = Account(byCode: secured) }
  check(store.hasWayBack == secured, "no vault, secured \(secured)")
}
names.forEach(UserDefaults.standard.removeObject)
print("vault ways: ok")
