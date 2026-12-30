// The account (spec 2, 4.2, 2.4): username, user id, account key, and the backup opened by passkey PRF or recovery key.
import AuthenticationServices
import CryptoKit
import Foundation
import Observation
import Security
import SwiftUI
import UIKit
import UserNotifications
import YoCore
import os

let accountLog = Logger(subsystem: "app.justyo", category: "account")

/// The account's secret is not here: the core's sealed state, the backup and the iCloud Keychain hold it.
struct Account: Codable, Equatable {
  var username: String
  var userID: Data
  var byPasskey: Bool
  var byCode: Bool? = false
  var codeAuth: Bool? = nil
  var passkeyAuth: Bool? = nil
  /// Nil: a 12-word account whose backup no longer opens (spec 2.4).
  var backupVersion: Int? = Account.backupVersion

  static let backupVersion = 3

  var secured: Bool { byPasskey || byCode == true }
}

/// Usernames (spec 2.2): the rules are the core's; names are compared by skeleton ("Y0GPT" is "YoGPT").
enum Username {
  static func problem(_ name: String) -> String? {
    if name.isEmpty { return "Type a name." }
    if name.count > 16 { return "Use no more than 16 characters." }
    if !usernameValid(name: name) { return "Use at least one letter or emoji." }
    return nil
  }

  /// What a field keeps of what is typed. Japanese keyboards hand the field kana and full-width letters while a word
  /// is still being written ("i" arrives as "い"): read as Latin first, else every key press empties the field.
  static func clean(_ typed: String) -> String { usernameCanonical(typed: latin(typed)) }

  static func latin(_ typed: String) -> String {
    let japanese = typed.unicodeScalars.contains { (0x3040...0x30FF).contains($0.value) || (0xFF01...0xFF9F).contains($0.value) }
    guard japanese else { return typed }
    var text = typed.applyingTransform(.latinToHiragana, reverse: true) ?? typed
    text = text.applyingTransform(.latinToKatakana, reverse: true) ?? text
    return text.applyingTransform(.fullwidthToHalfwidth, reverse: false) ?? text
  }

  static func skeleton(_ name: String) -> String { usernameSkeleton(name: name) }
}

/// The recovery key (spec 2.4): libsignal's account entropy pool, 64 characters a–z and 0–9, shown in 16 blocks of 4.
enum RecoveryCode {
  static func make() -> String { YoCore.newRecoveryKey() }

  static func parse(_ typed: String) -> String? {
    if let key = recoveryKeyParse(typed: typed) { return key }
    let kept = typed.lowercased().filter { ($0.isASCII && ($0.isLetter || $0.isNumber)) }
    guard kept.count >= 64 else { return nil }
    return recoveryKeyParse(typed: String(kept.suffix(64)))
  }

  static func blocks(_ key: String) -> [String] {
    stride(from: 0, to: key.count, by: 4).map { start in
      let from = key.index(key.startIndex, offsetBy: start)
      return String(key[from..<(key.index(from, offsetBy: 4, limitedBy: key.endIndex) ?? key.endIndex)])
    }
  }

  static func shown(_ key: String) -> String { blocks(key).joined(separator: " ") }
}

/// The backup (spec 2.4): the core makes and opens the record (`YoBackup`); this is what its key K seals.
enum BackupRecord {
  /// One salt for all Yo passkeys, so a new phone asks once before it knows who it is.
  static let prfSalt = Data(SHA256.hash(data: Data("yo backup v1".utf8)))

  static func newKey() -> Data { SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) } }

  /// The secret sits inside the account's JSON, as in backups made while `Account` still held it.
  struct Sealed: Codable {
    var account: Account
    var accountKey: Data
    var code: String?

    private enum CodingKeys: String, CodingKey { case account, code }
    private enum SecretKeys: String, CodingKey { case accountKey }
  }
}

extension BackupRecord.Sealed {
  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    account = try c.decode(Account.self, forKey: .account)
    accountKey = try c.nestedContainer(keyedBy: SecretKeys.self, forKey: .account).decode(Data.self, forKey: .accountKey)
    code = try c.decodeIfPresent(String.self, forKey: .code)
  }

  func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    let inner = c.superEncoder(forKey: .account)
    try account.encode(to: inner)
    var secret = inner.container(keyedBy: SecretKeys.self)
    try secret.encode(accountKey, forKey: .accountKey)
    try c.encodeIfPresent(code, forKey: .code)
  }
}

/// One passkey door in the account's vault (Oy spec 2.6, kind 2).
struct VaultPasskey: Sendable, Identifiable, Equatable {
  let id: Data
  let created: Date
  let confirmed: Bool
  let name: String?
  let credential: Data?

  init(_ door: YoVaultDoor) {
    id = door.id
    created = Date(timeIntervalSince1970: Double(door.createdMs) / 1000)
    confirmed = door.confirmed
    name = door.name.flatMap { $0.isEmpty ? nil : $0 }
    credential = door.credential.flatMap { $0.isEmpty ? nil : $0 }
  }

  var displayName: String { name ?? "Passkey" }

  var addedText: String { created.formatted(date: .abbreviated, time: .omitted) }
}

@MainActor @Observable
final class AccountStore {
  /// Set while a sign-in waits for the person to choose the device that goes for this one (`chooseToGo`).
  private(set) var fullAccount: FullAccount?
  @ObservationIgnored private var choice: CheckedContinuation<UInt8?, Never>?
  var supportUnread: UInt32 = 0 { didSet { supportRevision &+= 1 } }
  private var supportRevision: UInt64 = 0
  /// The thread goes by the install id, not the account: none yet (nothing written, or Send Crashes switched off) is
  /// no thread.
  func refreshSupport() async {
    guard let install = InstallID.existing else { supportUnread = 0; return }
    let revision = supportRevision
    do {
      let thread = try await Hub.run { try helpThread(transport: Hub.transport, install: install) }
      guard revision == supportRevision else { return }
      supportUnread = thread.unread
    } catch {}  // keep the last known count while offline
  }

  /// Counts the accounts that left this phone. What takes a while notes it at its start and is over once it changed: also
  /// if the same person is in again by then. Not so where only the client was opened anew: the same account still.
  @ObservationIgnored private(set) var session = 0

  private(set) var account: Account? {
    didSet {
      if let was = oldValue?.userID, was != account?.userID {
        session += 1
        RoundTripProbe.shared.forget()
      }
      UserDefaults.standard.set(try? JSONEncoder().encode(account), forKey: Self.key)
      // Not removed here: an account taken to another phone stays in the iCloud Keychain.
      if let account, let secret { SyncedAccount.save(account, secret: secret, inVault: inVault) }
    }
  }

  private(set) var client: YoClient? {
    didSet { if let client { followRemovals(client) } }
  }
  private var secret: Data?
  /// This iPhone knows that the account is its vault's (`YoClient.inVault`, kept here: a save asks no lock of the core).
  private var inVault = false
  private(set) var hasVault = false
  private(set) var vaultPasskeys: [VaultPasskey] = []
  private(set) var vaultRecoveryKeyConfirmed = false
  /// The vault has a recovery key's door: the key itself is the person's alone, never on this phone (issue #20).
  private(set) var vaultHasRecoveryKey = false

  var keychainRecoveryActive: Bool {
    guard let account, let secret, !SyncedAccount.needsSave(account.userID),
      let item = SyncedAccount.load(account.userID) else { return false }
    // With the vault the item holds the keychain door in place of the account key (Oy spec 2.6).
    return (item.accountKey == secret || syncedItemDoor(item: item) != nil) && item.signedOut != true
  }

  /// A client just opened or registered, with what the main thread needs of it: read where it was made, off the main
  /// thread. Once it is in use a network step may hold its lock, and a question would wait for the hub's answer.
  private struct Opened: Sendable {
    let client: YoClient
    let secret: Data
    let userID: Data?
    let username: String?
    let inVault: Bool
    let hasVault: Bool
    let doors: [YoVaultDoor]

    init(_ client: YoClient) {
      self.client = client
      secret = client.accountSecret()
      userID = Hub.bytes(client.userId())
      username = client.username()
      inVault = client.inVault()
      hasVault = client.hasVault()
      doors = client.vaultDoors()
    }
  }

  private func use(_ opened: Opened) {
    client = opened.client
    keychainHas = nil
    secret = opened.secret
    inVault = opened.inVault
    // Known at once: the recovery screens may open before the first `refreshVault`.
    hasVault = opened.hasVault
    vaultPasskeys = opened.doors.filter { $0.kind == 2 }.map(VaultPasskey.init)
    vaultHasRecoveryKey = opened.doors.contains { $0.kind == 1 }
    vaultRecoveryKeyConfirmed = opened.doors.contains { $0.kind == 1 && $0.confirmed }
    Attestation.start(opened.client)
  }

  private(set) var wordsSaved: Bool = UserDefaults.standard.object(forKey: "recovery.saved") as? Bool ?? true {
    didSet { UserDefaults.standard.set(wordsSaved, forKey: "recovery.saved") }
  }

  func markWordsSaved(_ saved: Bool) {
    wordsSaved = saved
    // The vault notes the recovery key's door as confirmed (Oy spec 2.6), at the next `refreshVault` that gets there.
    if saved, let client {
      Task {
        let door = try? await Hub.run { client.vaultDoors().first { $0.kind == 1 }?.id }
        guard client === self.client, wordsSaved else { return }
        if let door { UserDefaults.standard.set(door, forKey: Self.confirming) }
        await refreshVault()
      }
    }
  }
  /// The recovery key's door saved on its screen here, for the vault's note.
  private static let confirming = "recovery.confirming"

  /// A passkey made here and not tried yet: tried again instead of making another, which would take its place.
  private(set) var pendingPasskey = UserDefaults.standard.data(forKey: "passkey.pending")
    .flatMap({ try? JSONDecoder().decode(Passkeys.Made.self, from: $0) })
  {
    didSet { UserDefaults.standard.set(pendingPasskey.flatMap { try? JSONEncoder().encode($0) }, forKey: "passkey.pending") }
  }
  /// The vault had a passkey: one of before is none to confirm any more, also once the last is removed.
  private var passkeyTaken = UserDefaults.standard.bool(forKey: "passkey.taken") {
    didSet { UserDefaults.standard.set(passkeyTaken, forKey: "passkey.taken") }
  }
  /// The account began on this phone, and no passkey was made here since; until the vault is here.
  private var passkeyNone = UserDefaults.standard.bool(forKey: "passkey.none") {
    didSet { UserDefaults.standard.set(passkeyNone, forKey: "passkey.none") }
  }
  /// No passkey of before the vault is left that a new one could take the place of: there was none, or it was confirmed.
  private var passkeySettled = UserDefaults.standard.bool(forKey: "passkey.settled") {
    didSet { UserDefaults.standard.set(passkeySettled, forKey: "passkey.settled") }
  }
  var asksForPasskey: Bool { RecoveryRules.asksForPasskey(toConfirm: passkeyToConfirm, settled: passkeySettled) }

  /// The person has the vault's recovery key: typed, it is noted there; none is made. False: it is not that one.
  func confirmRecoveryKey(_ typed: String) async throws -> Bool {
    guard let key = RecoveryCode.parse(typed) else { return false }
    let current = try await hub { client in
      try client.vaultSync()
      guard client.recoveryKeyDoorCurrent(recoveryKey: key) else { return false }
      try client.confirmDoor(kind: 1)
      return true
    }
    await refreshVault()
    return current
  }

  var passkeyToConfirm: Bool {
    RecoveryRules.passkeyToConfirm(
      vault: hasVault, doors: vaultPasskeys.count, before: passkeyBefore, taken: passkeyTaken, pending: pendingPasskey != nil)
  }
  private var passkeyBefore: Bool { account?.byPasskey == true && account?.passkeyAuth == true }

  /// Whether a way back is left once signed out here. In a vault its doors say it: a recovery key made there, or on
  /// another device, is not in `secured`, and that stays true once the last passkey was removed.
  var hasWayBack: Bool {
    RecoveryRules.hasWayBack(
      vault: hasVault, inVault: inVault, passkeys: vaultPasskeys.count, recoveryKey: vaultRecoveryKeyConfirmed,
      passkeyBefore: passkeyBefore, passkeyTaken: passkeyTaken, secured: account?.secured == true)
  }

  /// The one rule of the red dot "secure your account" (Android `needsWayBack`), on the Yo button and along the way in
  /// Settings: nothing at all brings the account back. iOS tells no app whether the iCloud Keychain is switched on: an
  /// item that is in it and opens the account counts, so where it is off no dot shows, and nothing says "Is Set Up".
  var needsWayBack: Bool { RecoveryRules.needsWayBack(keychain: keychainHas, own: hasOwnWay) }

  /// A way back the person has themselves, on any phone: a passkey or a recovery key they saved.
  /// One of before the vault too, as long as its backup is there (`hasWayBack`).
  var hasOwnWay: Bool { (hasVault ? hasWayBack : passkeyBefore) || recoveryKeyOn }

  /// The recovery key can bring the account back, and the person has it: the switch and the dot alike.
  var recoveryKeyOn: Bool {
    RecoveryRules.keyOn(
      vault: hasVault, confirmed: vaultRecoveryKeyConfirmed, secured: account?.secured == true, saved: wordsSaved,
      here: recoveryKeyHere)
  }

  /// What `needsWayBack` rests on of the keychain, read off the main thread: whether the iCloud Keychain item opens the
  /// account (nil: not known yet) and whether the recovery key of an account without a vault is on this phone.
  private var keychainHas: Bool?
  private var recoveryKeyHere = true

  /// `settled`: the vault's step is through, so an item that is not there now is none. Before, its door may be about to
  /// come, and nothing is said.
  func readWaysBack(settled: Bool = false) async {
    guard let account, let client, let secret else { return }
    let id = account.userID
    // Not readable now (locked) is not none: what was known stays.
    guard
      let (here, item) = await Task.detached(priority: .utility, operation: { () -> (Bool, SyncedItem?)? in
        do { return (try RecoveryWords.read().saved != nil, try SyncedAccount.read(id)) } catch { return nil }
      }).value
    else { return }
    // Signed out on another iPhone the item is still there, and the Sign In card has it.
    var opens = false
    if let item, !SyncedAccount.needsSave(id) {
      let door = syncedItemDoor(item: item)
      let current = try? await Hub.run {
        door.map { client.keychainDoorCurrent(secret: $0) } ?? (item.accountKey == secret && !client.vaultEnforced())
      }
      guard let current else { return }
      opens = current
    }
    guard client === self.client, self.account?.userID == id else { return }
    recoveryKeyHere = here
    // In a vault that is not here yet its passkeys and key are not known; none is made where the backup of before opens
    // without a key here (`vaultStep`), and then this is all there is.
    let vaultKnown = hasVault || !inVault || account.secured && !here
    if opens || (settled || keychainHas != nil) && vaultKnown { keychainHas = opens }
  }

  func declinePasskey() { passkeyTurnedOff = true }

  /// Skipped or turned off on purpose: not asked for again (no guide).
  private(set) var passkeyTurnedOff: Bool = UserDefaults.standard.bool(forKey: "passkey.turnedOff") {
    didSet { UserDefaults.standard.set(passkeyTurnedOff, forKey: "passkey.turnedOff") }
  }

  private static let key = "account"

  private static func passkeyName(_ account: Account) -> String {
    Hub.isDevApp ? "\(account.username) (Dev)" : account.username
  }
  private let passkeys = Passkeys()
  private var securing: (k: Data, code: String)?
  private var newPasskey: Data?
  private var registering = false
  /// The person cancelled the sign-in under way (`cancelSignIn`).
  private var cancelled = false
  /// The client a door is being made with (`keepDoor`): a signed-out account's that still waits is not the next one's.
  private var keepingDoor: YoClient?
  /// Restored and storage not seen yet: its app icon is this phone's to take (`takeStorage`).
  private var restored = false
  private var storing: Task<Void, Never>?
  private var storageWriteGeneration: UInt64 = 0
  /// A registration waits for the signed-out state's deletion (`reset`).
  private var deleting: Task<Void, Never>?
  private var friendsSeeded: Bool = UserDefaults.standard.object(forKey: "storage.seeded") as? Bool ?? false {
    didSet { UserDefaults.standard.set(friendsSeeded, forKey: "storage.seeded") }
  }

  /// Until then a list without friends may only not have them yet (the add row keeps Group and Invite closed).
  private(set) var storageRead = false

  private(set) var updating = false
  private(set) var updateStalled = false

  func retryUpdate() {
    updateStalled = false
    openNow()
  }
  @ObservationIgnored var leaving: @MainActor () -> Void = {}
  /// `reset` wipes the media files: what waited in memory for them goes too.
  @ObservationIgnored var wiping: @MainActor () -> Void = {}
  /// What waits in the app itself, not with the core (`YoApp`).
  @ObservationIgnored var unsentHere: @MainActor () -> Int = { 0 }

  init() {
    let saved = UserDefaults.standard.data(forKey: Self.key)
    account = saved.flatMap { try? JSONDecoder().decode(Account.self, from: $0) }
    updating = KeychainV1.pending(account: account, saved: saved)
    if account != nil {
      // Opened when the first scene connects; a background launch opens only on demand (`openNow`), because the
      // Action button's Yo (YoSend) opens the state itself and would wait for ours.
      Launch.whenScene { [weak self] in self?.openNow() }
    }
    Launch.whenActive { [weak self] in self?.openNow() }
    // A closed client: opened again at once; its `Closed` reported only if that fails.
    Hub.onClosed = { [weak self] report in
      Task { @MainActor in
        guard let self, await self.reopenClosed() else { return report() }
      }
    }
  }

  @ObservationIgnored private var reopening: Task<Bool, Never>?

  /// The client closed under the app: its state another device's or account's now (a second registration in this
  /// process, as an interrupted sign-up tried again) or gone. Opened again from the state as it is now, at once rather
  /// than after `watchState`'s probes; one opening for all the steps that found it closed. True when a client is open
  /// again: their `Closed` was no problem. (`Closed` comes only from a closed client: with the current one open, it was
  /// an older client's, opened again already.)
  func reopenClosed() async -> Bool {
    if let reopening { return await reopening.value }
    if let open = client, !open.isClosed() { return true }
    guard let closed = client, account != nil, !opening else { return false }
    let task = Task { @MainActor () -> Bool in
      let session = self.session
      opening = true
      defer { opening = false }
      client = nil
      do {
        try await openOnce()
      } catch {
        // A soft restart never resets the account or replaces its sealed state.
        if session == self.session, account != nil, client == nil { client = closed }
      }
      return client.map { !$0.isClosed() } ?? false
    }
    reopening = task
    let opened = await task.value
    reopening = nil
    return opened
  }

  /// `wake`: a try under way that waits for its next round (up to 30 s, begun maybe in a launch in the background for a
  /// push) goes on now: back in front, or "Offline" tapped. The state probe does not wake it (its backoff holds).
  func openNow(wake: Bool = false) {
    guard client == nil else { return }
    guard !opening else {
      if wake { openRetry.wake() }
      return
    }
    Task { await open() }
  }
  @ObservationIgnored private let openRetry = OpenRetry()

  /// The core, opened now if it is not open: awaited up to `seconds` while `still` holds (a cold start, a push).
  func clientSoon(seconds: Int, while still: () -> Bool = { true }) async -> YoClient? {
    openNow()
    for _ in 0..<seconds * 10 where client == nil && still() { try? await Task.sleep(for: .milliseconds(100)) }
    return client
  }

  /// Read-only probes retry refused turns. Reopen from the same sealed file and key after repeated failures.
  func watchState() async {
    var failures = 0
    while !Task.isCancelled {
      if UIApplication.shared.applicationState == .background {
        do { try await Task.sleep(for: .seconds(1)) } catch { return }
        continue
      }
      if let client {
        do {
          _ = try await Hub.run { try client.groups() }
          if client === self.client {
            failures = 0
            Availability.shared.local = false
          }
        } catch YoError.Save(message: "Busy") {
          // iOS gave no time for this access. Try on the next probe.
        } catch YoError.Closed where client === self.client {
          // Closed under the app: opened again now (the step's report goes only if that fails), not after 3 probes.
          if await reopenClosed() { failures = 0 }
        } catch {
          // No room: on iOS SQLite does not even read then. Nothing is wrong with this client, and closed it would not open
          // before there is room; the banner says why, not "Offline".
          if await MediaStorage.isFull(for: error) {
            if client === self.client {
              failures = 0
              Availability.shared.local = false
              if Problems.shared.shown == nil { Problems.shared.report(.storageFull) }
            }
          } else if client === self.client, !Task.isCancelled, UIApplication.shared.applicationState != .background {
            Availability.shared.local = true
            failures += 1
            if failures >= 3, !opening {
              failures = 0
              let session = self.session
              opening = true
              StuckOffline.trail.note("account state: reopened after 3 failed reads")
              self.client = nil
              do {
                try await openOnce()
              } catch {
                // A soft restart never resets the account or replaces its sealed state.
                if session == self.session, account != nil, self.client == nil { self.client = client }
              }
              opening = false
            }
          }
        }
      } else {
        Availability.shared.local = account != nil && !noRoom
        // No client and nobody opening it (a soft restart that gave up): open it again, never wait for a relaunch.
        if account != nil, !broken, !updating { openNow() }
      }
      do { try await Task.sleep(for: .seconds(2)) } catch { return }
    }
  }

  /// Retried with backoff while the state is not readable yet (before first unlock, passing errors, the storage full),
  /// however long that lasts: the state is there, and nothing of it goes for that (`storageInTheWay`). A state that is
  /// gone or surely damaged: `broken`, sign in again (`recover`). A device replaced since: out.
  private func open() async {
    guard !opening else { return }
    opening = true
    defer { opening = false }
    updating = KeychainV1.pending(account: account, saved: UserDefaults.standard.data(forKey: Self.key))
    if updating, await KeychainV1.readSignedIn() == true { updating = false }
    if updating {
      await migrate()
      if updating { return }
    }
    openRetry.start()
    var tries = 0
    var damagedSince: ContinuousClock.Instant?
    var damagedTries = 0
    let session = self.session
    while client == nil, account != nil, !broken, session == self.session {
      do {
        try await openOnce()
        if KeychainV1.hasOldState {
          if var current = account, let item = SyncedAccount.load(current.userID) {
            current.backupVersion = Account.backupVersion
            current.byPasskey = item.byPasskey
            current.byCode = item.byCode
            current.codeAuth = item.codeAuth
            current.passkeyAuth = item.passkeyAuth
            if let key = item.recoveryKey { Diagnostics.attempt({ try RecoveryWords.save(key) }) }
            account = current
          }
          await KeychainV1.discardOldState()
        }
        Availability.shared.local = false
        noRoom = false
        accountLog.notice("opened")
        StuckOffline.trail.note("account opened")
        if let c = client { cleanupOwnDevice(c) }
        return
      } catch where session != self.session {
        return  // signed out meanwhile: whatever that one's state said is nothing about the next account
      } catch YoError.Replaced {
        accountLog.error("open: replaced")
        keepUnsent(of: nil)
        reset()
        replacedHere = true
        removedInactiveHere = false
        return
      } catch YoError.State where account.flatMap({ SyncedAccount.load($0.userID) }) != nil {
        accountLog.error("open: state does not open, signing in again from the iCloud Keychain")
      // A state that does not open (e.g. an older build's): re-register as a new device from the iCloud Keychain.
        return await recover()
      } catch let error as YoError where !Self.notNow(error) {
        brokenWhy = "\(error)"
        accountLog.error("open: \(self.brokenWhy, privacy: .public) (try \(tries + 1))")
        if await Self.surely(&tries) { broken = true }
      } catch Unopened.gone {
        brokenWhy = await Task.detached { Self.missing() }.value
        accountLog.error("open: \(self.brokenWhy, privacy: .public) (try \(tries + 1))")
        if await Self.surely(&tries) { broken = true }
      } catch {
        await lookForRoom(after: error)
        guard session == self.session else { return }
        Availability.shared.local = !noRoom
        // Only a database that says itself it is damaged, for 30 s, is given up. A full storage, a locked phone or a
        // refused access (iOS gives none its background time) say nothing about it: 30 s of those deleted the state and
        // registered the phone again, with the Yos not sent yet.
        if Self.damaged(error), UIApplication.shared.isProtectedDataAvailable, Self.onScreen {
          damagedTries += 1
          let now = ContinuousClock.now
          if damagedSince == nil { damagedSince = now }
          if damagedTries >= 3, let since = damagedSince, since.duration(to: now) >= .seconds(30) {
            brokenWhy = "the account's database is damaged"
            broken = true
            accountLog.error("open: \(self.brokenWhy, privacy: .public); recovering")
            // Without the account's item nothing here signs in again: the person decides (`AccountAlert`).
            if brokenNeedsKey { return }
            return await recover()
          }
        } else {
          damagedSince = nil
          damagedTries = 0
        }
        accountLog.notice("open: not now: \(String(describing: error), privacy: .public)")
        StuckOffline.trail.note("account open: not now (\(StuckOffline.kind(of: error))), again in \(Int(openRetry.next)) s")
        await openRetry.wait(most: noRoom ? 5 : 30)
      }
    }
  }

  /// The state's own error, not its storage's.
  nonisolated private static func damaged(_ error: any Error) -> Bool {
    guard let error = error as? YoError, case .Save = error else { return false }
    return !storageInTheWay(error: error)
  }

  /// This phone's storage is full, so the account's state does not open: the banner says so in place of "Offline" until
  /// it opened. It goes on by itself once there is room.
  @ObservationIgnored private(set) var noRoom = false {
    didSet {
      if noRoom { Problems.shared.report(.storageFull, stays: true) }
      else if oldValue { Problems.shared.resolve(.storageFull) }
    }
  }
  private func lookForRoom(after error: (any Error)? = nil) async {
    let session = self.session
    let full: Bool
    if let error, Problems.problem(of: error) == .storageFull || StorageFullGate.isFull(error) {
      full = true
    } else {
      full = await Task.detached { StorageFullGate.noRoom(in: SharedStateFile.container ?? StateFile.folder) }.value
    }
    if session == self.session { noRoom = full }
  }

  /// A full disk or an unfinished registration: never a reason to sign in again, which would replace this device.
  nonisolated private static func notNow(_ error: YoError) -> Bool { retryLater(error: error) }

  /// A scene of Yo's in front (active or not): not a background launch, nor Yo left.
  private static var onScreen: Bool {
    UIApplication.shared.connectedScenes.contains { $0.activationState != .background && $0.activationState != .unattached }
  }

  /// Broken only on the third try in a row: extensions may hold the file or keychain briefly (a burst of pushes).
  private static func surely(_ tries: inout Int) async -> Bool {
    tries += 1
    guard tries >= 3 else {
      try? await Task.sleep(for: .seconds(2))
      return false
    }
    return true
  }

  /// "Sign In Again" replaces this phone's device at the hub, so with the hub down it waits instead of signing out.
  static func hubAnswers() async -> Bool {
    var request = URLRequest(url: Hub.url.appending(path: ".well-known/yo-hub"), timeoutInterval: 8)
    request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
    guard let (_, response) = await Diagnostics.attempt({ try await HubTransport.publicData(for: request) }) else { return false }
    return (response as? HTTPURLResponse)?.statusCode == 200
  }

  // MARK: A device the hub no longer takes (HubRefusals)

  enum Refused { case canSignIn, needsKey }
  /// Said over the list (`AccountAlert`), with the way back; nothing of the account goes by itself.
  private(set) var refused: Refused?
  /// "Not Now": until Yo comes to the front again.
  private(set) var refusedLater = false
  func refusedNotNow() { refusedLater = true }
  func refusedAskAgain() { refusedLater = false }

  private static let refusalsKey = "account.hubRefusals"
  @ObservationIgnored private lazy var refusals: HubRefusals? = UserDefaults.standard.data(forKey: Self.refusalsKey)
    .flatMap { try? JSONDecoder().decode(HubRefusals.self, from: $0) }

  private func keepRefusals(_ now: HubRefusals?) {
    refusals = now
    UserDefaults.standard.set(now.flatMap { try? JSONEncoder().encode($0) }, forKey: Self.refusalsKey)
  }

  /// The hub answered this device's own request: whatever it refused before is over.
  func hubTook() {
    if refusals != nil { keepRefusals(nil) }
    if refused != nil { refused = nil }
    if refusedLater { refusedLater = false }
  }

  /// The inbox failed with `error`: a 401 left after the core signed anew counts, anything else says nothing.
  func hubRefused(_ error: any Error, client: YoClient) async {
    guard case YoError.Refused(401) = error, client === self.client, let account else { return }
    var now = refusals.flatMap { $0.user == account.userID ? $0 : nil } ?? HubRefusals(user: account.userID)
    now.refused(at: .now)
    keepRefusals(now)
    guard refused == nil, now.lasts(at: .now), await Self.hubAnswers(),
      client === self.client, refusals == now
    else { return }
    accountLog.error("the hub no longer takes this device")
    refused = SyncedAccount.load(account.userID) == nil ? .needsKey : .canSignIn
  }

  /// "Sign In Again", tapped: the hub is asked once more first. This device's state goes aside, whole, while the
  /// account's item in the iCloud Keychain signs in; it comes back if that fails (`StateReturn`).
  func signInAgain() async {
    guard refused == .canSignIn, !opening, let client, let account else { return }
    do {
      _ = try await Hub.run(reportErrors: false) { try client.ownDevices() }
      return hubTook()
    } catch YoError.Refused(401) {
    } catch {
      refusedLater = true  // not now (offline, the hub away): said again when Yo comes back
      return
    }
    guard client === self.client, self.account == account else { return }
    guard let item = SyncedAccount.load(account.userID) else {
      refused = .needsKey
      return
    }
    let session = self.session
    opening = true
    defer { opening = false }
    self.client = nil
    do {
      try await Hub.run(reportErrors: false) { try RegistrationDatabase.away() }
    } catch {
      self.client = client
      refusedLater = true
      return
    }
    var next = Refused.canSignIn
    do {
      if try await restore(synced: item, replacing: account) {
        hubTook()
        Task.detached(priority: .userInitiated) { client.close() }
        _ = try? await Hub.run { try RegistrationDatabase.done() }
        return
      }
      next = .needsKey  // no such door at the hub
    } catch AccountError.hub(let error) where retryLater(error: error) {
    } catch AccountError.tooMany {
    } catch is CancellationError {
    } catch { next = .needsKey }
    accountLog.error("sign in again: did not go, the state before is back")
    guard session == self.session, self.account == account else { return }
    self.client = nil
    do {
      try await Hub.run { try RegistrationDatabase.back() }
      try await openOnce()
    } catch {
      accountLog.error("sign in again: \(String(describing: error), privacy: .public)")  // `watchState` opens it
    }
    refused = next
    refusedLater = next == .canSignIn
  }

  private(set) var brokenWhy = ""

  nonisolated private static func missing() -> String {
    let file = SharedStateFile.app ? "shared" : (StateFile.exists ? "file" : "no file")
    let key = SharedStateFile.app ? ((try? StateKey.shared()) == nil ? "no key" : "key") : ((try? StateKey.load()) == nil ? "no key" : "key")
    return "gone: \(file), \(key)"
  }

  private(set) var hubDown = false

  private var opening = false
  private(set) var broken = false {
    didSet { brokenNeedsKey = broken && account.map { SyncedAccount.load($0.userID) == nil } ?? false }
  }
  /// Nothing here signs the account in again: said before the tap.
  private(set) var brokenNeedsKey = false

  private enum Unopened: Error { case notNow, gone }

  nonisolated private static func openShared(_ transport: HubTransport) throws -> Opened {
    try Perf.timed("launch.core.open") { () throws -> Opened in
      if SharedStateFile.app {
        // A "Sign In Again" that Yo was ended in: the state before comes back unless the new one is in.
        try RegistrationDatabase.settle()
        // The app's own copy from before the App Group into the group where it has none (issue #20; deletes nothing).
        StateKeyOneCopy.beforeOpening()
        // Shared with the extensions: opened without the turn; each step that may write takes it (SharedState.swift).
        guard let key = try StateKey.shared() else { throw Unopened.gone }
        let db = try SharedStateFile.database()
        guard try db.hasState() else { throw Unopened.gone }
        let client = try YoClient.openDb(
          transport: transport, db: db, stateKey: key, guest: false, lock: SharedStateFile())
        Hub.pin(client)
        return Opened(client)
      }
      guard StateFile.exists, let key = try StateKey.load() else { throw Unopened.gone }
      let db = try StateFile.database()
      guard try db.hasState() else { throw Unopened.gone }
      let client = try YoClient.openDb(transport: transport, db: db, stateKey: key, guest: false, lock: nil)
      Hub.pin(client)
      return Opened(client)
    }
  }

  private func openOnce() async throws {
    let session = self.session
    let transport = Hub.transport
    // No state or key under a known account (an app put back, an iCloud Keychain account on a new phone): `open`
    // tries three times and then signs in again, as the person is shown; counted as expected, not a problem.
    let opened = try await Hub.run(reportErrors: false) { () throws -> Opened in
      do { return try Self.openShared(transport) }
      catch Unopened.gone {
        CountedErrors.record(domain: "AccountStore.Unopened", place: "Account.openOnce", code: "gone", expected: true)
        throw Unopened.gone
      } catch {
        Diagnostics.recordUnreported(error)
        throw error
      }
    }
    guard self.client == nil, account != nil, session == self.session else { return }
    // Another user than the one shown (an interrupted update sign-in): forget the old one first.
    if let id = opened.userID, let current = account, current.userID != id {
      await leave()
      guard self.client == nil, account == current else { return }
      account = Account(username: opened.username ?? current.username, userID: id, byPasskey: false)
    }
    use(opened)
    Perf.mark("launch.client")
    // Into the iCloud Keychain only if missing: this phone may have been replaced meanwhile, and the current phone's
    // item must not be overwritten. One whose last change the keychain did not take is written again.
    if let account {
      Perf.timed("launch.keychain.synced") {
        saveSynced(account, opened.secret)
      }
    }
    Task { await addAuthKeys() }
    Task {
      await vaultStep()
      await rescueWords()
    }
    // The state opened with the group's key: the app's own copy from before the App Group goes, once (issue #20).
    Task.detached(priority: .utility) { StateKeyOneCopy.atStart() }
  }

  private func saveSynced(_ account: Account, _ secret: Data) {
    SyncedAccount.save(
      account, secret: secret, onlyIfMissing: !SyncedAccount.needsSave(account.userID), inVault: inVault)
    keychainRevision += 1
  }

  /// Counts the saves into the iCloud Keychain: neither its item nor `needsSave` is observed (`keychainRecoveryActive`).
  private var keychainRevision = 0
  /// Counts the account's devices that came or went, as this one hears of it.
  private var deviceRevision = 0
  func devicesChanged() { deviceRevision += 1 }
  /// The account's devices on their way out (Settings › Devices).
  let removed = RemovedDevices()

  private func followRemovals(_ client: YoClient) {
    removed.open(client.userId(), client: { [weak self] in self?.client }, wentOut: { [weak self] in self?.devicesChanged() })
  }

  /// In front again with the account not in the iCloud Keychain yet: locked then, or in a vault whose door is not here.
  func saveSyncedAgain() async {
    guard let account, client != nil else { return }
    let due = SyncedAccount.doorDue(account.userID)
    guard due || SyncedAccount.needsSave(account.userID) || keychainHas == nil else { return }
    // Not heard from the hub yet: asked now, the account key waits for it.
    if inVault || due || !DeviceLinking.heard { await vaultStep() }
    if self.account == account, let secret { saveSynced(account, secret) }
  }

  private struct VaultState: Sendable {
    let hasVault: Bool
    let passkeys: [VaultPasskey]
    let recoveryKeyConfirmed: Bool
    var hasRecoveryKey = false
    /// Heard from the vault itself meanwhile (`vaultSync`): the old path is off.
    var inVault = false
  }

  /// What the ways back rest on (`WaysBack`), as far as this store has it: any of it changed, and Security reads them
  /// again. The vault here, its recovery key and passkeys, this iPhone's own iCloud Keychain item, and the devices.
  var waysKey: [Int] {
    [hasVault, vaultHasRecoveryKey, vaultRecoveryKeyConfirmed, keychainRecoveryActive].map { $0 ? 1 : 0 }
      + [vaultPasskeys.count, keychainRevision, deviceRevision]
  }

  /// Refreshes vault presence and door metadata from the core off the main actor; `sync`: first the hub's vault (another
  /// device may have added or removed a passkey), the copy here if the hub cannot be reached.
  func refreshVault(sync: Bool = false) async {
    guard let client else {
      hasVault = false
      vaultPasskeys = []
      vaultRecoveryKeyConfirmed = false
      vaultHasRecoveryKey = false
      return
    }
    let noted = UserDefaults.standard.data(forKey: Self.confirming)
    guard let state = try? await Hub.run({ () -> VaultState in
      guard client.hasVault() else {
        return VaultState(hasVault: false, passkeys: [], recoveryKeyConfirmed: false)
      }
      if sync { try? client.vaultSync() }
      var doors = client.vaultDoors()
      if let key = doors.first(where: { $0.kind == 1 }),
        RecoveryRules.confirms(confirmed: key.confirmed, door: key.id, noted: noted),
        (try? client.confirmDoor(kind: 1)) != nil
      { doors = client.vaultDoors() }
      return VaultState(
        hasVault: true,
        passkeys: doors.filter { $0.kind == 2 }.map(VaultPasskey.init),
        recoveryKeyConfirmed: doors.first { $0.kind == 1 }?.confirmed == true,
        hasRecoveryKey: doors.contains { $0.kind == 1 }, inVault: client.inVault())
    }), client === self.client else { return }
    if state.inVault { inVault = true }
    hasVault = state.hasVault
    vaultPasskeys = state.passkeys
    if !state.passkeys.isEmpty { passkeyTaken = true }
    vaultRecoveryKeyConfirmed = state.recoveryKeyConfirmed
    vaultHasRecoveryKey = state.hasRecoveryKey
    // A vault let in since the start (a sibling sealed it the key): the recovery key kept here before goes now, from
    // the iCloud Keychain item too (issue #20).
    if state.hasVault, let account {
      if let kept = try? RecoveryWords.read(), !kept.mayBeHeld, kept.saved != nil || kept.staged != nil {
        RecoveryWords.delete()
      }
      SyncedAccount.dropRecoveryKey(account.userID, inVault: inVault)
    }
  }

  /// Adds a passkey door to the vault (Oy spec 2.6): creates the credential excluding existing ones, then its door
  /// (`confirmVaultPasskey`).
  func addVaultPasskey() async throws {
    guard let account, client != nil else { throw Diagnostics.failure(AccountError.noBackup) }
    let session = self.session  // not the client: it may be opened again while the passkey's screen is up
    await refreshVault(sync: true)
    try still(session)
    let excluding = vaultPasskeys.compactMap(\.credential)
    let made = try await passkeys.make(
      name: Self.passkeyName(account), userID: account.userID, excluding: excluding, securityKeys: true)
    try still(session)
    pendingPasskey = made
    try await confirmVaultPasskey()
  }

  /// Asks the passkey made here, or else one the account had before the vault, for its PRF output, and writes its door,
  /// named "Passkey N" (N = count after adding). None is made: a new one could take the place of the one of before.
  func confirmVaultPasskey() async throws {
    guard let account, client != nil else { throw Diagnostics.failure(AccountError.noBackup) }
    let session = self.session
    let pending = pendingPasskey
    let answer = try await passkeys.ask(
      salt: BackupRecord.prfSalt, only: pending?.credential, securityKeys: pending?.securityKey ?? false)
    try still(session)
    guard let prf = answer.prf, prf.count == 32 else {
      pendingPasskey = nil
      throw Diagnostics.expected(AccountError.noPRF)
    }
    guard pending != nil || answer.userID == account.userID else { throw Diagnostics.expected(AccountError.noBackup) }
    if pending == nil, vaultPasskeys.contains(where: { $0.credential == answer.credentialID }) {
      passkeySettled = true  // a door already
      return
    }
    try await hub { client in
      let next = client.vaultDoors().filter { $0.kind == 2 }.count + 1
      _ = try client.addPasskeyDoor(prf: prf, credential: answer.credentialID, name: "Passkey \(next)")
    }
    if pending == nil { passkeySettled = true }
    pendingPasskey = nil
    await refreshVault()
  }

  func removeVaultPasskey(_ id: Data) async throws {
    try await hub { try $0.removePasskeyDoor(id: id) }
    await refreshVault()
  }

  func renameVaultPasskey(_ id: Data, name: String) async throws {
    try await hub { try $0.renamePasskeyDoor(id: id, name: name) }
    await refreshVault()
  }

  /// Re-asks `/.well-known/yo-hub` once a day while Yo stays running (or after an offline start), so a hub turning
  /// `group_send` back on (or advancing the vault mode) reaches the core without a cold launch.
  func refreshFeaturesIfDue() async {
    guard let client, DeviceLinking.due else { return }
    let before = DeviceLinking.askedAt
    _ = await DeviceLinking.check(force: true)
    guard client === self.client, DeviceLinking.askedAt != before else { return }
    let groupSend = DeviceLinking.groupSend == true
    let mode: YoVaultMode = DeviceLinking.enforce == true ? .enforced : (DeviceLinking.vault == true ? .dryRun : .notShown)
    let wasInVault = inVault
    if mode == .enforced { inVault = true }
    _ = try? await Hub.run {
      try client.setGroupSend(on: groupSend)
      if mode != .notShown { try client.setVaultMode(mode: mode) }
    }
    // The old path went off just now: the iCloud Keychain's account key opens nothing any more, its door goes in.
    if inVault, !wasInVault { await vaultStep() }
  }

  /// The vault (Oy spec 2.6): the one-time migration where the hub offers it (`notOffered` elsewhere: nothing
  /// changes), then keeping up with it. The iCloud Keychain item holds the keychain door's secret in place of the
  /// account key only once the core checked the vault at the hub.
  private func vaultStep() async {
    guard let account, let client else { return }
    try? await vaultStep(account, client)
    // The account key that waited for the hub's word: in now where the old path holds.
    if self.account == account, client === self.client, let secret, SyncedAccount.needsSave(account.userID) {
      saveSynced(account, secret)
    }
    keychainRevision += 1  // its door may be saved now
    // Signed out meanwhile: the next account's own step tells of it. The hub not heard: the item may still wait for it.
    if client === self.client { await readWaysBack(settled: DeviceLinking.heard) }
  }

  /// One step of `vaultStep` on the client it began with: nil when it failed. Throws once that is no longer the
  /// account's (signed out meanwhile): nothing of it is the next account's.
  private func ask<T: Sendable>(
    _ client: YoClient, _ work: @escaping @Sendable (YoClient) throws -> T
  ) async throws -> T? {
    let answer = try? await Hub.run { try work(client) }
    try still(client)
    return answer
  }

  private func vaultStep(_ account: Account, _ client: YoClient) async throws {
    // Nothing at all against a hub without vaults (live today): no request the app before this one did not make.
    let held = try await ask(client) { $0.hasVault() } ?? false
    if held { await refreshVault() }
    let mode = try await hearMode(client)
    if !held, mode == .notShown { return }
    let enforced = try await ask(client) { $0.vaultEnforced() } ?? false
    if enforced { inVault = true }
    let recovery = RecoveryWords.load()
    // Only the passkey opens the backup of before, and no vault takes that door over: none is made until there is a
    // recovery key here again.
    let passkeyOnly = !held && account.secured && recovery == nil
    let made: YoMigrated? =
      if passkeyOnly { nil } else { try await ask(client) { try $0.migrateToVault(recoveryKey: recovery) } }
    switch made {
    case .some(.made(let keychain)):
      // Handed out again at the next start until saved.
      let saved =
        enforced ? SyncedAccount.saveDoor(account, door: keychain) : SyncedAccount.saveDoorAside(account, door: keychain)
      if saved { _ = try await ask(client) { try $0.keychainDoorSaved() } }
    default: break
    }
    _ = try await ask(client) { try $0.vaultSync() }
    try await keepDoor(account, client)
    // The recovery key kept on this phone before the vault (for its migration): gone once the vault holds, which needs
    // only its door's public half (issue #20). From the iCloud Keychain item of before too. It is the person's alone,
    // shown once when made; a lost one is replaced by a new one.
    if try await ask(client, { $0.hasVault() }) == true {
      // One the hub never had stays until it is saved (`rescueWords`, its screen): someone may hold it.
      if let kept = try? RecoveryWords.read(), !kept.mayBeHeld { RecoveryWords.delete() }
      SyncedAccount.dropRecoveryKey(account.userID, inVault: inVault)
      if passkeyNone {
        let moved = if case .some(.made) = made { true } else { false }
        let devices = moved ? try await ask(client) { try $0.ownDevices().count } : nil
        if RecoveryRules.noPasskeyBefore(none: passkeyNone, moved: moved, devices: devices) { passkeySettled = true }
        passkeyNone = false
      }
    }
    await refreshVault()
  }

  /// The hub's mode for this build (issue #20), told to the core. The dry run until the hub has the old path off: the
  /// iCloud Keychain item of before stays as it is. The account key waits until the hub said that the old path still
  /// holds (`SyncedRestore.takesKey`). Off, and not noted by the core now (its state busy): the next step does.
  private func hearMode(_ client: YoClient) async throws -> YoVaultMode {
    let mode = await DeviceLinking.vaultMode()
    try still(client)
    let off = mode == .enforced
    if off { inVault = true }
    if DeviceLinking.heard {
      let groupSend = DeviceLinking.groupSend == true
      _ = try await ask(client) { try $0.setGroupSend(on: groupSend) }
    }
    if mode != .notShown { _ = try await ask(client) { try $0.setVaultMode(mode: off ? .enforced : .dryRun) } }
    return mode
  }

  /// This iPhone's keychain door (Oy spec 2.6), its own beside the other devices': the one its iCloud Keychain has
  /// while it opens the vault, else a new one (never made for want of an answer, or replaced by an app of before). In
  /// the dry run beside the item of before; once the old path is off in place of the account key. An item the person
  /// took out stays out (`SyncedRestore.keepsDoor`). No answer or no room: the next step tries again.
  private func keepDoor(_ account: Account, _ client: YoClient, signingIn: Bool = false) async throws {
    // One at a time: a second one, asking before the first saved its door, would make another.
    guard keepingDoor !== client else { return }
    keepingDoor = client
    defer { if keepingDoor === client { keepingDoor = nil } }
    let id = account.userID
    // Not readable now (locked): nothing known, nothing made.
    guard let (item, aside) = try? (SyncedAccount.read(id), SyncedAccount.doorAside(id)) else { return }
    guard
      SyncedRestore.keepsDoor(doorDue: SyncedAccount.doorDue(id), inKeychain: item != nil || aside != nil)
    else { return }
    let stored = item.flatMap { syncedItemDoor(item: $0) }
    let held = [stored, aside].compactMap { $0 }
    guard
      let (door, enforced) = try await ask(client, { client -> (Data, Bool)? in
        guard client.hasVault() else { return nil }
        let make = { (try client.keychainDoor(held: held), client.vaultEnforced()) }
        return signingIn ? try SharedStateFile.signingIn(make) : try make()
      }) ?? nil
    else { return }
    if enforced {
      guard door == stored || SyncedAccount.saveDoor(account, door: door) else { return }
      if aside != nil { SyncedAccount.deleteDoorAside(id) }
    } else {
      guard door == aside || SyncedAccount.saveDoorAside(account, door: door) else { return }
    }
    SyncedAccount.setDoorDue(id, false)
    _ = try await ask(client) { try $0.keychainDoorSaved() }
  }

  /// Signed in through the vault: this iPhone's keychain gets a door of its own, noted before anything can break off,
  /// and the account key only once the hub said that the old path still holds.
  private func doorToCome(_ id: Data, _ client: YoClient) async throws {
    SyncedAccount.setDoorDue(id, true)
    _ = try await hearMode(client)
  }

  func recover() async {
    // Nothing moves and no new device is saved without room: `open` goes on trying, and says why.
    await lookForRoom()
    guard !noRoom else {
      broken = false
      return
    }
    guard await Self.hubAnswers() else {
      hubDown = true
      return
    }
    hubDown = false
    guard client == nil else {
      broken = false
      return
    }
    // An old install without a key: only a key surely missing everywhere lets its old state go.
    if updating, let previous = account {
      let found = await KeychainV1.signIn(for: previous, saved: UserDefaults.standard.data(forKey: Self.key))
      guard client == nil, updating, account == previous else { return }
      guard case .missing = found else {
        broken = false
        return openNow()
      }
      updating = false
      await KeychainV1.setOldStateAside()
    }
    let item = account.flatMap { SyncedAccount.load($0.userID) }
    accountLog.error("recover: \(item == nil ? "no iCloud Keychain item" : "registering again", privacy: .public)")
    // It may open one day after all: aside, not cleared. Not moved: it stays, and so does the account (`reset` clears
    // what is there).
    if SharedStateFile.app {
      let session = self.session
      do {
        try await Hub.run { try RegistrationDatabase.setAside() }
      } catch {
        accountLog.error("recover: not put aside: \(String(describing: error), privacy: .public)")
        if session == self.session { broken = true }
        return
      }
      guard session == self.session else { return }
    }
    reset()
    if let item { _ = try? await restore(synced: item) }
  }

  /// Registers `username` (spec 4.2), or with `secret` takes that key's account back under its current name. One at a
  /// time: a second registration would replace the first. `replacing`: the account shown during migration.
  private func register(
    _ username: String, secret: Data?, legacySeed: Data? = nil, legacyStorageKey: Data? = nil,
    replacing: Account? = nil, attest: YoAttest? = nil, replace: UInt8? = nil, door: YoDoorSecret? = nil,
    linked: YoLinked? = nil, line: SignUpLine? = nil
  ) async throws -> Opened {
    // A second tap while signing in: the person is told to wait.
    guard !registering, account == replacing else { throw Diagnostics.expected(AccountError.busy) }
    guard !cancelled else { throw CancellationError() }
    registering = true
    defer {
      registering = false
      if cancelled { cancelRegistration() }
    }
    await deleting?.value  // the signed-out state goes first
    guard !cancelled else { throw CancellationError() }
    let transport: any HttpTransport = line ?? Hub.transport
    let push = Push.shared.registration
    // Beside an account shown (an old install's update) nothing is set aside.
    let unlocked = replacing == nil && UIApplication.shared.isProtectedDataAvailable
    do {
      // Its answers are kept with the state: made again after iOS took its time, it is the same device.
      let opened = try await SignInStep.run(cancelled: { self.cancelled || line?.over == true }) { try await Hub.run {
        line?.start()
        let make = { (db: StateDb, key: Data, lock: StateLock?) in
          // Linked by v2 into an account with a vault: the device takes its place in the vault (Oy spec 2.5, 2.6).
          if let linked {
            let client = try YoClient.registerLinkedDb(
              transport: transport, db: db, stateKey: key, lock: lock, linked: linked, pushPlatform: push.platform,
              pushToken: push.token)
            Hub.pin(client)
            return client
          }
          // An account with a vault: through one of its doors (Oy spec 2.6).
          if let door {
            // After DeviceLimit: in place of the device the owner picked.
            let client = try replace.map {
              try YoClient.registerThroughDoorReplacingDb(
                transport: transport, db: db, stateKey: key, lock: lock, door: door, pushPlatform: push.platform,
                pushToken: push.token, replace: $0)
            } ?? YoClient.registerThroughDoorDb(
              transport: transport, db: db, stateKey: key, lock: lock, door: door, pushPlatform: push.platform,
              pushToken: push.token)
            Hub.pin(client)
            return client
          }
          // After DeviceLimit: the saved registration finishes in place of the device the owner picked.
          let client = try replace.map {
            try YoClient.registerReplacingDb(
              transport: transport, db: db, stateKey: key, lock: lock, accountSecret: secret ?? Data(), replace: $0)
          } ?? YoClient.registerUsernameDb(
            transport: transport, db: db, stateKey: key, lock: lock, username: username, accountSecret: secret,
            legacySeed: legacySeed, legacyStorageKey: legacyStorageKey, name: nil, pushPlatform: push.platform,
            pushToken: push.token, attest: attest)
          Hub.pin(client)
          return client
        }
        let client: YoClient
        if SharedStateFile.app {
          let (db, key) = try RegistrationDatabase.open(unlocked: unlocked)
          client = try SharedStateFile.signingIn { try make(db, key, SharedStateFile()) }
        } else {
          let key = try StateKey.make()
          client = try make(StateFile.database(), key, nil)
        }
        line?.done()
        Self.ownDevice.onRegistered(
          userID: client.userId(), deviceKey: client.deviceKey())
        return Opened(client)
      } }
      cancelled = false  // its answer was on the way already
      cleanupOwnDevice(opened.client)
      RecoveryWords.unstage()  // of an account before, Yo deleted since: `secureWords` would take it up
      return opened
    } catch _ where cancelled {
      throw CancellationError()
    } catch YoError.Refused(let status) where status == 409 {
      throw AccountError.taken
    } catch YoError.Refused(let status) where status == 429 {
      throw AccountError.tooMany
    } catch let error as YoError {
      // Given up here for want of an answer: the connection, nothing that interrupted Yo.
      throw AccountError.hub(line?.over == true ? .Network(message: "no answer in time") : error)
    } catch is Keychain.Failure {
      throw AccountError.keychain
    }
  }

  /// The key is kept until the hub answered (`NewAccountKey`), so retrying after a lost answer keeps the name.
  func register(_ username: String, attest: YoAttest? = nil) async throws {
    cancelled = false
    let opened: Opened
    do {
      opened = try await register(username, secret: NewAccountKey.secret(for: username), attest: attest,
        line: StuckOffline.signUpLine("register"))
    } catch is Keychain.Failure {
      throw AccountError.keychain
    } catch AccountError.taken {
      NewAccountKey.forget(username)
      throw AccountError.taken
    }
    guard let id = opened.userID else { throw Diagnostics.failure(AccountError.noBackup) }
    use(opened)
    friendsSeeded = true
    SyncedAccount.left = nil
    account = Account(username: opened.username ?? username, userID: id, byPasskey: false)
    Task { await vaultStep() }
    // Forgotten only now: a kill before this retries the same account rather than orphaning its state.
    NewAccountKey.forget(username)
    wordsSaved = false
    passkeyTurnedOff = false
    passkeyNone = true
  }

  // MARK: Securing the name (spec 2.4)

  func createPasskey() async throws {
    guard let account else { throw Diagnostics.failure(AccountError.noBackup) }
    if !account.secured { _ = secureWords() }
    let made = try await passkeys.make(name: Self.passkeyName(account), userID: account.userID)
    guard self.account?.userID == account.userID else { throw CancellationError() }
    newPasskey = made.credential
    passkeyNone = false
  }

  /// Serialises backup changes: two at once would each put a record over the other's.
  private func backupTurn<T>(_ work: @MainActor () async throws -> T) async rethrows -> T {
    while backupBusy { await withCheckedContinuation { backupWaiting.append($0) } }
    backupBusy = true
    defer {
      backupBusy = false
      if !backupWaiting.isEmpty { backupWaiting.removeFirst().resume() }
    }
    return try await work()
  }

  private var backupBusy = false
  private var backupWaiting: [CheckedContinuation<Void, Never>] = []

  private func still(_ client: YoClient) throws {
    guard client === self.client else { throw CancellationError() }
  }

  private func still(_ session: Int) throws {
    guard session == self.session else { throw CancellationError() }
  }

  /// The account's client, waited for while it is opened again; none in time: not saved, and tried again by the person.
  private func openClient(of user: Data) async throws {
    if client?.isClosed() == true { _ = await reopenClosed() }
    let open = await clientSoon(seconds: clientWait, while: { self.account?.userID == user })
    guard account?.userID == user else { throw CancellationError() }
    if open == nil { throw Diagnostics.failure(AccountError.noBackup) }
  }
  var clientWait = 8

  func checkPasskey(replace: Bool = false) async throws {
    guard let credential = newPasskey, let user = account?.userID else {
      throw Diagnostics.failure(AccountError.noBackup)
    }
    guard let prf = try await passkeys.ask(salt: BackupRecord.prfSalt, only: credential).prf else {
      throw Diagnostics.expected(AccountError.noPRF)
    }
    try await retryingBusy {
      try await backupTurn {
        try await openClient(of: user)
        if try await hub({ $0.hasVault() }) {
          try await addPasskeyDoor(prf)
        } else if account?.secured == true {
          try await rewrap(.set(prf), replace: replace)
        } else {
          _ = secureWords()
          try await saveBackup(prf: prf, replace: replace)
        }
      }
    }
    newPasskey = nil
  }

  /// The vault came while the passkey's screen was open: a door of its own, the recovery key's stays as it is.
  private func addPasskeyDoor(_ prf: Data) async throws {
    guard let client else { throw Diagnostics.failure(AccountError.noBackup) }
    _ = try await hub { try $0.addPasskeyDoor(prf: prf, credential: Data(), name: "") }
    try still(client)
    account?.byPasskey = true
    account?.passkeyAuth = true
    passkeyTurnedOff = false
    await refreshVault()
  }

  /// A save the state database refused for a moment ("Busy") is tried again shortly instead of failing the step;
  /// putting the same backup again is harmless.
  private func retryingBusy(_ work: () async throws -> Void) async throws {
    var attempt = 1
    while true {
      do {
        try await work()
        return
      } catch AccountError.hub(.Save(let kind)) where kind == "Busy" && attempt < 3 {
        attempt += 1
        try await Task.sleep(for: .milliseconds(400))
      }
    }
  }

  /// The key to write down, the same until it is saved. One made here is only in memory until its save begins (`put`):
  /// it leaves its screen only once saved, so before that nobody can hold it. One staged already may be with someone.
  /// Empty while the keychain cannot be read: one may be there, and no other is made in its place.
  func secureWords() -> String {
    if securing == nil, let kept = try? RecoveryWords.read() {
      securing = (BackupRecord.newKey(), kept.staged ?? RecoveryCode.make())
    }
    return securing?.code ?? ""
  }

  /// Whether this is the key made here that is still to be saved, whatever other key the account has.
  func isUnsaved(_ key: String) -> Bool { securing?.code == key }

  /// The key saved at the hub, before it leaves its screen; throws `RecoveryReplaces` where the person is asked first
  /// (`replace`: said so). Called again while the first is under way (a second tap): waits its turn, and the key the
  /// first kept is kept.
  func keepWords(replace: Bool = false) async throws {
    guard let user = account?.userID else { throw Diagnostics.failure(AccountError.noBackup) }
    let asked = securing != nil
    try await retryingBusy {
      try await backupTurn {
        try await openClient(of: user)
        // `securing` goes only with the key saved, or with the account (`reset`), and then the account is another.
        if asked, securing == nil, account?.secured == true { return }
        try await saveBackup(prf: nil, replace: replace)
      }
    }
  }

  /// At the start: a key staged here that the hub does not have yet (shared by an app before this one, or its save's
  /// answer lost) is saved, if this is the account's only device and none can be replaced. In any doubt nothing happens
  /// until the next start; the red dot stays, the person may never have seen it.
  private func rescueWords() async {
    guard let client else { return }
    try? await backupTurn {
      guard client === self.client, account?.secured == false else { return }
      // Read once, before the hub is asked, and only this counts after it: the phone may be locked meanwhile.
      let kept = try RecoveryWords.read()
      guard let key = kept.staged, kept.saved == nil else { return }
      guard try await hub({ try $0.ownDevices().count }) == 1 else { return }
      try still(client)
      if securing == nil { securing = (BackupRecord.newKey(), key) }
      guard securing?.code == key else { return }
      do {
        try await saveBackup(prf: nil, replace: false, onlyIfThere: !kept.mayBeHeld)
      } catch is RecoveryReplaces where !kept.mayBeHeld {
        RecoveryWords.unstage(key)
      }
    }
  }

  /// `onlyIfThere`: nobody has seen the key, so it is taken over only if the hub has it already, and else dropped.
  private func saveBackup(prf: Data?, replace: Bool, onlyIfThere: Bool = false) async throws {
    guard var account, let securing, let client else { throw Diagnostics.failure(AccountError.noBackup) }
    let place = try await place(for: securing.code, of: account, by: client, replace: replace)
    if onlyIfThere, place != .done, place != .vaultDone { return RecoveryWords.unstage(securing.code) }
    let inVault = place == .vault || place == .vaultDone
    account.byPasskey = inVault ? prf != nil || !vaultPasskeys.isEmpty : prf != nil
    // A passkey for a vault is a door of its own: no recovery key nobody has seen goes in with it.
    if !inVault || prf == nil { (account.byCode, account.codeAuth) = (true, true) }
    account.passkeyAuth = account.byPasskey
    let done = prf == nil && (place == .done || place == .vaultDone)
    try await put(account, code: securing.code, passkey: prf.map { .new(prf: $0) } ?? .none, by: client,
      first: place == .first, done: done)
    // Not known to be with the person before it was on the screen or shared (`markWordsSaved`).
    wordsSaved = false
    self.account = account
    self.securing = nil
    if prf != nil { passkeyTurnedOff = false }
    if inVault, prf == nil { vaultHasRecoveryKey = true }
    if inVault { await refreshVault() }
  }

  /// Through the client the change began with. New words are staged first and settled once the hub has them, so a
  /// failure leaves the words the backup opens with here. K is the core's: the same only while both doors stay
  /// (`keep` under the same words), new with any other door (spec 2.4).
  /// `first`: only as the account's first backup. `done`: the hub has it already, only this phone does not know.
  private func put(
    _ account: Account, code: String, passkey: YoPasskeyDoor, by client: YoClient, first: Bool = false, done: Bool = false
  ) async throws {
    try still(client)
    if (try? await Hub.run { client.hasVault() }) == true {
      // Vault accounts write doors directly; passkey doors belong to PasskeysPage (only keep a new PRF if ever given).
      // The recovery key is kept nowhere, not on this phone either (issue #20): the screen that made it shows it once.
      do {
        try await Hub.run {
          if case .new(let prf) = passkey {
            _ = try client.addPasskeyDoor(prf: prf, credential: Data(), name: "")
          } else if !done {
            try client.setRecoveryKeyDoor(recoveryKey: code)
          }
        }
      } catch let error as YoError {
        throw AccountError.hub(error)
      }
      try still(client)
      RecoveryWords.delete()
      return
    }
    // The vault is there or about to be, not on this phone yet: no key is kept or sent the way of before. But where only
    // the passkey opens the backup, no vault is made until a key was saved that way (`vaultStep`).
    guard let kept = try? RecoveryWords.read() else { throw AccountError.keychain }
    let passkeyOnly = self.account?.secured == true && kept.saved == nil
    if !passkeyOnly, (try? await Hub.run { client.inVault() }) != false { throw AccountError.hub(.State) }
    try still(client)
    // Beneath an account's first passkey the key goes in unseen: not staged, or the next start would save it by itself.
    let unseen = if case .new = passkey { self.account?.secured != true } else { false }
    do {
      if !unseen, code != kept.saved { try RecoveryWords.stage(code) }
    } catch {
      throw AccountError.keychain
    }
    do {
      try await Hub.run(reportErrors: !first) {
        if done { return }
        let sealed = try JSONEncoder().encode(
          BackupRecord.Sealed(account: account, accountKey: client.accountSecret(), code: code))
        if first {
          try client.putFirstBackup(sealed: sealed, recoveryKey: code, passkey: passkey)
        } else {
          try client.putBackup(sealed: sealed, recoveryKey: code, passkey: passkey)
        }
      }
    } catch let error as YoError {
      if case .Refused(let status) = error {
        if kept.staged == nil, RecoveryRules.surelyNotThere(status) { RecoveryWords.unstage(code) }
        if first, let asks = RecoveryRules.refused(status) { throw asks }
      }
      throw AccountError.hub(error)
    }
    try still(client)
    do {
      try RecoveryWords.settle(code)
    } catch {
      throw AccountError.keychain
    }
  }

  /// Where a recovery key goes: `done`, the hub has this very one (its save's answer was lost).
  private enum Place { case first, anew, done, vault, vaultDone }

  /// Asked of the hub just before the save. Throws `RecoveryReplaces` where another key is there, or may be, and the
  /// person did not say to `replace` it.
  private func place(for code: String, of account: Account, by client: YoClient, replace: Bool) async throws -> Place {
    let user = account.userID
    let (place, asks) = try await hub { _ -> (Place, RecoveryReplaces?) in
      if client.hasVault() {
        try client.vaultSync()
        if client.recoveryKeyDoorCurrent(recoveryKey: code) { return (.vaultDone, nil) }
        let there = client.vaultDoors().contains { $0.kind == 1 }
        return (.vault, there && !replace ? RecoveryReplaces(sure: true) : nil)
      }
      if replace { return (.anew, nil) }
      let opened = try openBackup(transport: Hub.transport, userId: nil, door: .recoveryKey(key: code))
      if let opened, let sealed = try? JSONDecoder().decode(BackupRecord.Sealed.self, from: opened.sealed),
        sealed.account.userID == user, sealed.accountKey == client.accountSecret() {
        return (.done, nil)
      }
      return (.first, RecoveryRules.question(hasBackup: try client.hasBackup()))
    }
    if let asks { throw asks }
    return place
  }

  /// A step on the account's client. Cancelled where the account left this phone meanwhile, whatever came of it: what the
  /// caller notes after it would be the next account's. `evenAfter`: the answer all the same.
  private func hub<T: Sendable>(
    evenAfter: Bool = false, _ work: @escaping @Sendable (YoClient) throws -> T
  ) async throws -> T {
    guard let client else { throw Diagnostics.failure(AccountError.noBackup) }
    let session = self.session
    do {
      let answer = try await Hub.run { try work(client) }
      if !evenAfter { try still(session) }
      return answer
    } catch let error as YoError {
      if !evenAfter { try still(session) }
      throw AccountError.hub(error)
    }
  }

  private enum Door { case keep, set(Data), remove }

  /// `replace`: the person said that the key here may take another's place.
  private func rewrap(_ passkey: Door, code new: String? = nil, replace: Bool = false) async throws {
    guard var account, let client else { throw Diagnostics.failure(AccountError.noBackup) }
    let opened: YoOpenedBackup
    let code: String
    do {
      (opened, code) = try await ownBackup(account, by: client)
    } catch AccountError.noBackup {
      try still(client)
      guard let words = new ?? RecoveryWords.load() else { throw Diagnostics.failure(AccountError.noBackup) }
      var prf: Data? = if case .set(let value) = passkey { value } else { nil }
      let removing = if case .remove = passkey { true } else { false }
      // A new key where only the passkey opens the backup: asked, as that door is made anew with it.
      if new != nil, prf == nil, !removing, account.byPasskey {
        let answer = try await passkeys.ask(salt: BackupRecord.prfSalt)
        guard let value = answer.prf else { throw Diagnostics.expected(AccountError.noPRF) }
        guard answer.userID == account.userID else { throw Diagnostics.expected(AccountError.noBackup) }
        try still(client)
        prf = value
      }
      // The key here opens no backup any more, perhaps as another device made a new one: that one stays unless the
      // person says so. (`new`: its screen asked already.)
      var first = false
      if new == nil {
        do {
          first = try await place(for: words, of: account, by: client, replace: replace) == .first
        } catch is RecoveryReplaces where removing {
          throw Diagnostics.expected(AccountError.noBackup)
        }
      }
      try await makeAnew(words: words, prf: prf, removingPasskey: removing, first: first)
      if case .set = passkey { passkeyTurnedOff = false }
      if case .remove = passkey { passkeyTurnedOff = true }
      return
    }
    let record = opened.record
    let words = new ?? code
    let door: YoPasskeyDoor
    switch passkey {
    case .keep where words != code && !record.byPasskey.isEmpty:
      // New words come with a new K (spec 2.4): the passkey's door is made anew, so the passkey is asked once more.
      let answer = try await passkeys.ask(salt: BackupRecord.prfSalt)
      guard let prf = answer.prf else { throw Diagnostics.expected(AccountError.noPRF) }
      guard answer.userID == account.userID else { throw Diagnostics.expected(AccountError.noBackup) }
      try still(client)
      door = .new(prf: prf)
      account.byPasskey = true
      account.passkeyAuth = true
    case .keep where words != code:
      door = .none
      account.byPasskey = false
      account.passkeyAuth = false
    case .keep:
      door = .keep(record: record)
      account.byPasskey = !record.byPasskey.isEmpty
      account.passkeyAuth = !record.authPasskey.isEmpty
    case .set(let prf):
      door = .new(prf: prf)
      account.byPasskey = true
      account.passkeyAuth = true
    case .remove:
      door = .none
      account.byPasskey = false
      account.passkeyAuth = false
    }
    account.byCode = true
    account.codeAuth = true
    try await put(account, code: words, passkey: door, by: client)
    self.account = account
    if case .set = passkey { passkeyTurnedOff = false }
    if case .remove = passkey { passkeyTurnedOff = true }
  }

  /// Tries staged-but-unsettled words first (the hub's answer may have been lost), then the saved ones.
  private func ownBackup(_ account: Account, by client: YoClient) async throws -> (YoOpenedBackup, String) {
    guard let kept = try? RecoveryWords.read() else { throw AccountError.keychain }
    var tries = [kept.staged, kept.saved].compactMap { $0 }
    if tries.count == 2 && tries[0] == tries[1] { tries.removeLast() }
    for (index, words) in tries.enumerated() {
      do {
        let opened = try await fetchBackup(by: .recoveryKey(key: words), userID: account.userID)
        try still(client)
        Diagnostics.attempt({ try RecoveryWords.settle(words) })
        return (opened, words)
      } catch AccountError.noBackup where index < tries.count - 1 {
        try still(client)
        continue
      }
    }
    throw Diagnostics.failure(AccountError.noBackup)
  }

  /// Records from before the doors' auth keys (spec 2.4) are rewrapped once, silently; retried at each start until done.
  private func addAuthKeys() async {
    await backupTurn {
      guard let account, account.secured, account.codeAuth != true, RecoveryWords.load() != nil, let client
      else { return }
      if (try? await Hub.run { client.hasVault() }) == true { return }
      // Nobody is there to be asked: where another key is, or may be, nothing is written.
      try? await rewrap(.keep)
    }
  }

  /// A new K needs fresh wraps; keep the passkey available for replacement unless explicitly removed.
  private func makeAnew(words: String, prf: Data?, removingPasskey: Bool = false, first: Bool = false) async throws {
    guard var account, let client else { throw Diagnostics.failure(AccountError.noBackup) }
    account.byCode = true
    account.codeAuth = true
    account.passkeyAuth = prf != nil
    if removingPasskey { account.byPasskey = false }
    if prf != nil { account.byPasskey = true }
    let passkey: YoPasskeyDoor = prf.map { .new(prf: $0) } ?? .none
    try await put(account, code: words, passkey: passkey, by: client, first: first)
    self.account = account
  }

  func removePasskey() async throws { try await backupTurn { try await rewrap(.remove) } }

  func newRecoveryKey() async throws -> String {
    let code = RecoveryCode.make()
    try await backupTurn {
      guard var account, let client else { throw Diagnostics.failure(AccountError.noBackup) }
      if try await hub({ $0.hasVault() }) {
        try still(client)
        // The vault draws a new key and re-seals every surviving passkey door without asking any passkey again. The
        // key goes back to be shown once and is kept nowhere (issue #20): a lost one is replaced by a new one.
        try await hub { try $0.setRecoveryKeyDoor(recoveryKey: code) }
        try still(client)
        RecoveryWords.delete()
        account.byCode = true
        account.codeAuth = true
        self.account = account
        vaultHasRecoveryKey = true
        await refreshVault()
      } else {
        try await rewrap(.keep, code: code)
      }
    }
    wordsSaved = false
    return code
  }

  // MARK: A new phone

  /// Linked from another device of the account (spec 2.5): registers as an added device with what it handed over.
  /// `replace`: after `DeviceLimit`, the device the owner chose to go for this one.
  func link(_ linked: YoLinked, replace: UInt8? = nil) async throws {
    cancelled = false
    let opened = try await register(
      linked.username, secret: linked.accountSecret, legacyStorageKey: linked.legacyStorageKey, replace: replace,
      linked: linked.vault == nil ? nil : linked)
    use(opened)
    let id = opened.userID ?? Data()
    let account = Account(username: opened.username ?? linked.username, userID: id, byPasskey: false)
    if linked.vault != nil {
      try await doorToCome(id, opened.client)
      try await keepDoor(account, opened.client, signingIn: true)
    }
    SyncedAccount.left = nil
    if linked.vault == nil { adoptByKey(account, restored: true) } else { adopt(account, restored: true) }
    // Into a vault: no recovery key on this phone or in its iCloud Keychain item (issue #20).
    if linked.vault != nil {
      RecoveryWords.delete()
      SyncedAccount.dropRecoveryKey(id, inVault: inVault)
    }
    await refreshVault()
    if linked.vault != nil { await readWaysBack(settled: true) }  // else its vault's step does
  }

  /// Given up: a registration saved but not answered goes, then its device at the hub if it got there (asked once, in
  /// the background). An account signed in stays.
  func cancelRegistration() {
    guard client == nil, account == nil, !registering else { return }
    // As a sign-out's cleanup: the next registration waits for it.
    let before = deleting
    deleting = Task.detached(priority: .userInitiated) {
      await before?.value
      let transport = Hub.transport
      let givenUp = Diagnostics.attempt { () throws -> YoGivenUp? in
        if SharedStateFile.app {
          guard let key = try StateKey.shared() else { return nil }
          return try SharedStateFile.database().giveUpRegistration(transport: transport, stateKey: key)
        }
        guard StateFile.exists, let key = try StateKey.load() else { return nil }
        return try StateFile.database().giveUpRegistration(transport: transport, stateKey: key)
      } ?? nil
      // Not waited for: a new link may start at once.
      if let givenUp { Task { try? await Hub.run(reportErrors: false) { _ = try givenUp.leave() } } }
    }
  }

  /// The person's Cancel while Yo signs in: the core tries no more, and what is saved of it goes (`register`). An answer
  /// already on its way still counts: then the account is signed in.
  func cancelSignIn() {
    cancelled = true
    chooseToGo(nil)
    Task.detached(priority: .userInitiated) {
      let database = try? SharedStateFile.app ? SharedStateFile.database() : StateFile.database()
      database?.stopTrying()
    }
  }

  /// An account at its most devices whose vault's door or backup opened: the ones to choose from (`FullAccountPage`).
  struct FullAccount: Identifiable {
    let id = UUID()
    let devices: [OwnDevice]
  }

  private func chosenToGo(_ devices: [YoDevice]) async -> UInt8? {
    guard !cancelled else { return nil }
    return await withCheckedContinuation { answer in
      choice = answer
      fullAccount = FullAccount(devices: OwnDevice.all(devices))
    }
  }

  /// The person's choice, nil: none goes, and the sign-in ends.
  func chooseToGo(_ number: UInt8?) {
    fullAccount = nil
    choice?.resume(returning: number)
    choice = nil
  }

  func restoreWithPasskey() async throws {
    cancelled = false
    let answer = try await passkeys.ask(salt: BackupRecord.prfSalt)
    guard let prf = answer.prf else { throw Diagnostics.expected(AccountError.noPRF) }
    if try await restoreThroughDoor(.passkey(prf: prf)) { return }
    try await restore(fetchBackup(by: .passkey(prf: prf), userID: answer.userID))
    wordsSaved = RecoveryWords.load() != nil  // a backup may come without its key
  }

  func restore(code: String) async throws {
    cancelled = false
    if try await restoreThroughDoor(.recoveryKey(key: code)) {
      wordsSaved = true
      return
    }
    try await restore(fetchBackup(by: .recoveryKey(key: code), userID: nil), typed: code)
    wordsSaved = RecoveryWords.load() != nil
  }

  /// A new phone through the vault's door (Oy spec 2.6); `false`: the hub has no such door (an account from before
  /// the vault, or a hub without it), the backup of before is asked. Not through the keychain: a new keychain door,
  /// written into this phone's iCloud Keychain.
  private func restoreThroughDoor(
    _ door: YoDoorSecret, synced: SyncedAccount.Item? = nil, replacing: Account? = nil
  ) async throws -> Bool {
    let opened: Opened
    do {
      // Not for the iCloud Keychain's door, which opens without the person.
      opened = try await inPlaceOfChosen(asks: synced == nil) {
        try await register(synced?.username ?? "", secret: nil, replacing: replacing, replace: $0, door: door)
      }
    } catch AccountError.hub(.NotOnYo) {
      return false
    }
    use(opened)
    let client = opened.client
    let id = opened.userID ?? Data()
    // The recovery key typed in (or one an earlier phone kept): not kept here (issue #20).
    RecoveryWords.delete()
    let doors = opened.doors
    let hasPasskey = doors.contains { $0.kind == 2 }
    let account = Account(
      username: opened.username ?? synced?.username ?? "", userID: id, byPasskey: hasPasskey,
      byCode: doors.contains { $0.kind == 1 }, passkeyAuth: hasPasskey)
    if synced == nil {
      try await doorToCome(id, client)
      try await keepDoor(account, client, signingIn: true)
    }
    SyncedAccount.left = nil
    adopt(account, restored: true)
    // The item of before (the dry run keeps it) without a recovery key, after `adopt` saved it (issue #20).
    SyncedAccount.dropRecoveryKey(id, inVault: inVault)
    await refreshVault()
    await readWaysBack(settled: true)
    return true
  }

  private func fetchBackup(by door: YoDoor, userID: Data?) async throws -> YoOpenedBackup {
    let transport = Hub.transport
    do {
      guard
        let opened = try await SignInStep.run(cancelled: { self.cancelled }, {
          try await Hub.run { try openBackup(transport: transport, userId: userID, door: door) }
        })
      else {
        throw Diagnostics.expected(AccountError.noBackup)
      }
      return opened
    } catch YoError.Refused(let status) where status == 429 {
      throw AccountError.tooMany
    } catch let error as YoError {
      throw AccountError.hub(error)
    }
  }

  /// The hub finds the account by key, not by the backup's (maybe outdated) name. `typed`: kept when the backup has
  /// no words (one made before it held them).
  private func restore(_ backup: YoOpenedBackup, typed: String? = nil) async throws {
    let sealed = try JSONDecoder().decode(BackupRecord.Sealed.self, from: backup.sealed)
    let opened = try await inPlaceOfChosen {
      try await register(sealed.account.username, secret: sealed.accountKey, replace: $0)
    }
    use(opened)
    // A different user id: the account was deleted and taken again with the same key; it has no backup yet.
    var account = sealed.account
    account.username = opened.username ?? account.username
    let id = opened.userID ?? account.userID
    let same = id == account.userID
    if !same { account = Account(username: account.username, userID: id, byPasskey: false) }
    if same, let code = sealed.code ?? typed { Diagnostics.attempt({ try RecoveryWords.save(code) }) }
    SyncedAccount.left = nil
    adoptByKey(account, restored: same)
  }

  /// `signIn`; while the account is full again, in place of the device the person chooses (`FullAccountPage`).
  private func inPlaceOfChosen(asks: Bool = true, _ signIn: (UInt8?) async throws -> Opened) async throws -> Opened {
    try await DeviceLimit.throughDoor(
      full: { error -> [YoDevice]? in
        guard asks, case AccountError.hub(.DeviceLimit(let devices)) = error else { return nil }
        return devices
      }, chosen: chosenToGo, signIn: signIn)
  }

  /// Signed in by the account key, so maybe an account of before without a vault: where the old path is off the vault is
  /// made first, then its door takes the key's place in the iCloud Keychain. Until then what is there stays, the way
  /// back should this iPhone be lost now. `replaced`: the item of an account deleted since, whose key this one has.
  private func adoptByKey(_ account: Account, restored: Bool, replaced: Data? = nil) {
    adopt(account, restored: restored)
    Task {
      await vaultStep()
      if let replaced, !SyncedAccount.needsSave(account.userID) { SyncedAccount.delete(replaced) }
    }
  }

  private func adopt(_ account: Account, restored: Bool) {
    self.restored = restored
    friendsSeeded = true
    // A words-only account had its passkey declined on the old phone: not asked for again.
    passkeyTurnedOff = account.secured && !account.byPasskey
    self.account = account
    Task { await addAuthKeys() }
  }

  /// One-time sign-in of an old install (KeychainV1), in the foreground once unlocked; retried with backoff while Yo is
  /// in front. Nothing old goes before the new state is in. Never in a background launch (a silent push): that waits
  /// for the next opening (owner's decision, PLAN).
  private func migrate() async {
    var pause = 1.0
    var tries = 0
    while updating, let previous = account, Self.inFront {
      if tries >= 6 {  // a minute or more
        updateStalled = true
        return
      }
      tries += 1
      let signedIn = await KeychainV1.readSignedIn()
      guard updating, account == previous, Self.inFront else { return }
      if signedIn == true {
        updating = false
        updateStalled = false
        return
      }
      var found = LegacyFound.notNow
      if signedIn == false {
        found = await KeychainV1.signIn(for: previous, saved: UserDefaults.standard.data(forKey: Self.key))
      }
      accountLog.notice("migrate: try \(tries, privacy: .public) signedIn \(String(describing: signedIn), privacy: .public) found \(Self.describe(found), privacy: .public)")
      // Re-checked after the keychain answered, before anything irreversible.
      guard updating, account == previous, Self.inFront else { return }
      switch found {
      case .missing:
        updateStalled = false
        brokenWhy = "no account key"
        broken = true
        return
      case .signedOut:
        // Signed out or moved to another phone: never sign in again silently (it would replace that phone).
        accountLog.notice("migrate: signed out or left, not signing in again")
        updating = false
        updateStalled = false
        return reset()
      case .signIn(let item, let storageKey) where SyncedAccount.write(item, previous: nil):
        do {
          if try await restore(synced: item, legacyStorageKey: storageKey, replacing: previous) {
            await KeychainV1.discardOldState()
            updating = false
            updateStalled = false
            broken = false
            return
          }
          accountLog.error("migrate: restore returned false")
        } catch AccountError.noBackup {
          await KeychainV1.setOldStateAside()
          updating = false
          updateStalled = false
          brokenWhy = "account gone"
          broken = true
          return
        } catch {
          accountLog.error("migrate: restore failed: \(String(describing: error), privacy: .public)")
        }
      case .signIn: accountLog.error("migrate: keychain write refused")
      case .notNow: break
      }
      // The storage full: said, and it goes on by itself, never "Update Not Finished".
      await lookForRoom()
      guard updating, account == previous else { return }
      if noRoom { (tries, pause) = (0, min(pause, 5)) }
      try? await Task.sleep(for: .seconds(pause))
      pause = min(pause * 2, 30)
    }
  }

  private static func describe(_ found: LegacyFound) -> String {
    switch found {
    case .signIn(_, let key): "signIn(storageKey: \(key != nil))"
    case .signedOut: "signedOut"
    case .missing: "missing"
    case .notNow: "notNow"
    }
  }

  private static var inFront: Bool {
    UIApplication.shared.applicationState != .background && UIApplication.shared.isProtectedDataAvailable
  }

  /// Another user comes in: what this phone kept of the previous one goes first. The old account stays shown until
  /// then, so an interrupted run redoes it at the next opening.
  private func leave() async {
    RecoveryWords.delete()
    await MediaStorage.clearAll()
    leaving()
  }

  /// Silent restore from the iCloud Keychain (app reinstalled, new iPhone): only when exactly one eligible account is
  /// there. `fresh`: first start after install, so an earlier Sign Out does not hold it back.
  func restoreFromKeychain(fresh: Bool = false) async -> Bool {
    let candidates = SyncedAccount.all().filter {
      (fresh || $0.signedOut != true) && $0.userId != SyncedAccount.left
    }
    guard candidates.count == 1 else { return false }
    return (try? await restore(synced: candidates[0])) == true
  }

  @discardableResult
  func restore(
    synced item: SyncedAccount.Item, legacyStorageKey: Data? = nil, replacing previous: Account? = nil
  ) async throws -> Bool {
    guard account == previous else { return false }
    cancelled = false
    // The item of an account with a vault holds its keychain door, never the account key (Oy spec 2.6).
    if let door = syncedItemDoor(item: item) {
      return try await restoreThroughDoor(.keychain(secret: door), synced: item, replacing: previous)
    }
    let opened: Opened
    do {
      opened = try await register(
        item.username, secret: item.accountKey, legacySeed: item.legacySeed, legacyStorageKey: legacyStorageKey,
        replacing: previous)
    } catch {
      // Never taken out on a failure (SyncedRestore): kept, tried again at the next start.
      if SyncedRestore.removesItem(after: error) { SyncedAccount.delete(item.userId) }
      if case AccountError.taken = error { throw Diagnostics.expected(AccountError.restoreLater) }
      throw error
    }
    guard account == previous, let id = opened.userID else { return false }
    if let previous, previous.userID != id {
      await leave()
      guard account == previous else { return false }
    }
    SyncedAccount.left = nil
    use(opened)
    // Its recovery key came along, nobody saw it here: not saved until it is shown (an update keeps what was known).
    if previous == nil { wordsSaved = false }
    let same = id == item.userId
    if same, let key = item.recoveryKey { Diagnostics.attempt({ try RecoveryWords.save(key) }) }
    let restored = Account(
      username: opened.username ?? item.username, userID: id, byPasskey: same && item.byPasskey,
      byCode: same && item.byCode == true,
      codeAuth: same ? item.codeAuth : nil, passkeyAuth: same ? item.passkeyAuth : nil)
    adoptByKey(restored, restored: same, replaced: same ? nil : item.userId)
    return true
  }

  // MARK: The account's storage (spec 4.3)

  /// `arrived`: the change came with an event. Then only friends the storage has are written: `setFriend` takes a
  /// removal back, so a Yo from (or an older one to) someone removed on another device made them a friend everywhere.
  func store(_ changed: [Friend], removed: [String], arrived: Bool) {
    // Names over 64 bytes are stored by user id alone.
    let set = changed.compactMap { friend in
      friend.user.map { ($0, friend.name.utf8.count <= 64 ? friend.name : nil, UInt8(friend.color % Color.rows.count)) }
    }
    toStorage { client in
      let kept = arrived && !set.isEmpty ? Set((Diagnostics.attempt({ try ContactPages.friends(client) }) ?? []).map(\.user)) : []
      for (user, name, color) in set where !arrived || kept.contains(user) {
        Diagnostics.attempt({ try client.setFriend(user: user, name: name, color: color) })
      }
      for user in removed { Diagnostics.attempt({ try client.removeFriend(user: user) }) }
    }
  }

  func storeAppIcon(_ icon: String?, by client: YoClient?) {
    guard client === self.client else { return }
    toStorage { $0.setAppIcon(icon: icon) }
  }

  func storeLeftHanded(_ leftHanded: Bool) {
    toStorage { $0.setLeftHanded(leftHanded: leftHanded) }
  }

  private func toStorage(_ write: @escaping @Sendable (YoClient) -> Void = { _ in }) {
    guard let client else { return }
    let before = storing
    storageWriteGeneration &+= 1
    storing = Task {
      await before?.value
      // A settings or list change that did not reach the hub is said (the core keeps it and writes it later).
      do {
        try await Hub.run {
          write(client)
          try client.writeStorage()
        }
      } catch {
        Problems.shared.report(error)
      }
    }
  }

  /// The storage into the app: friends, left-handed mode, and after a restore the app icon. Settings are written only
  /// by their controls, never from here.
  func takeStorage(into friends: Friends, read: Bool = false) async {
    guard let client else { return }
    while client === self.client {
      let generation = storageWriteGeneration
      await storing?.value
      guard client === self.client else { return }
      guard generation == storageWriteGeneration else { continue }
      let known = Set(friends.all.compactMap(\.user))
      guard
        let (kept, icon, leftHanded, names) = try? await Hub.run(reportErrors: false, { () throws -> ([YoFriend], String?, Bool?, [String: String]) in
          let kept = try ContactPages.friends(client)
          var names: [String: String] = [:]
          for friend in kept where friend.name == nil && !known.contains(friend.user) {
            names[friend.user] =
              try client.contact(user: friend.user)?.handles.first ?? Diagnostics.attempt({ try client.whois(name: friend.user) }).flatMap({ $0 })?.username
          }
          return (kept, client.appIcon(), client.leftHanded(), names)
        }), client === self.client
      else { return }
      guard generation == storageWriteGeneration else { continue }
      // Pruned only by a non-empty list: an empty one may be a refused read.
      friends.take(kept, names: names, seed: !friendsSeeded, prune: !restored && !kept.isEmpty)
      friendsSeeded = true
      storageRead = true
      if let leftHanded {
        UserDefaults.standard.set(leftHanded, forKey: SettingKey.leftHanded)
      }
      guard restored, read || !kept.isEmpty || icon != nil || leftHanded != nil else { return }  // maybe not read yet
      restored = false
      if icon != UIApplication.shared.alternateIconName {
        try? await UIApplication.shared.setAlternateIconName(icon)
      }
      return
    }
  }

  // MARK: Blocking, reporting, deleting

  func setBlocked(_ who: String, _ blocked: Bool) async throws {
    try await hub { try $0.setBlocked(who: who, blocked: blocked) }
    toStorage()  // for the account's next phone
  }

  /// By the install id, not this account.
  func report(_ who: String, reason: ReportReason) async throws {
    let install = InstallID.current
    try await hub { try $0.report(who: who, reason: reason, install: install) }
  }

  /// Spec 4.2. Also tells the password manager the passkeys are no longer valid; the caller then resets.
  func deleteAccount() async throws {
    guard let account else { throw Diagnostics.failure(AccountError.noBackup) }
    // The inbox may hear of it first and sign out: the rest is to be cleaned up all the same.
    try await hub(evenAfter: true) { try $0.deleteAccount() }
    SyncedAccount.delete(account.userID)
    try? await ASCredentialUpdater().reportAllAcceptedPublicKeyCredentials(
      relyingPartyIdentifier: Passkeys.domain, userHandle: account.userID, acceptedCredentialIDs: [])
  }

  /// Marked signed out in the iCloud Keychain so no start brings it back by itself (Sign In lists it).
  func signOut() {
    guard !updating else { return }
    if let id = account?.userID { SyncedAccount.markSignedOut(id) }
    reset(fullLocalReset: true, signedOut: true)
  }

  nonisolated static let ownDevice = OwnDeviceCleanup(
    folder: FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: ShareBridge.group))

  private func cleanupOwnDevice(_ client: YoClient) {
    let userID = client.userId()
    guard Self.ownDevice.hasPending(userID: userID) else { return }
    let current = client.deviceKey()
    Task.detached(priority: .utility) {
      let errors = Self.ownDevice.cleanup(userID: userID, currentKey: current) { key in
        do {
          _ = try client.removeDeviceByKey(key: key)
          return .done
        } catch YoError.Refused(let status) where status == 404 || status == 400 {
          return .done
        } catch YoError.Replaced, YoError.Closed {
          return .stop
        } catch {
          return .retry("\(error)")
        }
      }
      for (_, reason) in errors {
        accountLog.error("own-device cleanup deferred: \(reason, privacy: .public)")
      }
    }
  }

  func replaced(_ client: YoClient) {
    guard client === self.client else { return }
    let inactive = client.removedAsInactive()
    keepUnsent(of: client)
    reset()
    replacedHere = true
    removedInactiveHere = inactive
  }

  /// Before all of it goes with `reset`: how many Yos from here nobody has, said with `replacedHere`. The most where Yo
  /// ended in between and hears of it again.
  private func keepUnsent(of client: YoClient?) {
    let now = unsentHere() + Int(client?.unsentYos() ?? 0)
    replacedUnsent = replacedHere ? max(replacedUnsent, now) : now
  }

  /// The hub said another phone took the account (410): the welcome says so, once, instead of only showing the way
  /// in as if signed out. Kept over a restart (the app may be ended before the welcome showed it).
  var replacedHere: Bool {
    get { UserDefaults.standard.bool(forKey: "account.replacedHere") }
    set { UserDefaults.standard.set(newValue, forKey: "account.replacedHere") }
  }

  /// How many Yos, photos and videos were never sent from here as `replacedHere` came.
  var replacedUnsent: Int {
    get { UserDefaults.standard.integer(forKey: "account.replacedUnsent") }
    set { UserDefaults.standard.set(newValue, forKey: "account.replacedUnsent") }
  }

  /// The hub removed this device as dormant beside another device in use (410 `inactive`).
  var removedInactiveHere: Bool {
    get { UserDefaults.standard.bool(forKey: "account.removedInactiveHere") }
    set { UserDefaults.standard.set(newValue, forKey: "account.removedInactiveHere") }
  }

  /// This phone forgets the account (the hub keeps the backup; the iCloud Keychain keeps it for the phone that has it).
  /// `signedOut`: this phone's device stays the account's at the hub, so the hub is told to stop waking the phone for
  /// it (as Android's sign-out), confirmed; else each of its Yos showed "You may have received a Yo" here. Not
  /// confirmed now, the state is kept aside and asks again until the hub confirms (`PushOff`).
  func reset(fullLocalReset: Bool = false, signedOut: Bool = false) {
    Diagnostics.clear()
    if let id = account?.userID {
      SyncedAccount.left = id
      SyncedAccount.setDoorDue(id, false)
      Push.shared.forget(id)
    }
    let old = client
    removed.close()
    account = nil
    client = nil
    secret = nil
    inVault = false
    keychainHas = nil
    recoveryKeyHere = true
    hasVault = false
    vaultPasskeys = []
    vaultRecoveryKeyConfirmed = false
    broken = false
    hubDown = false
    hubTook()
    updateStalled = false
    restored = false
    storing = nil
    storageRead = false
    friendsSeeded = false
    securing = nil
    newPasskey = nil
    passkeyTurnedOff = false
    wordsSaved = true
    pendingPasskey = nil
    passkeyTaken = false
    passkeySettled = false
    passkeyNone = false
    Availability.shared.local = false
    noRoom = false
    // Its tries to open wait up to 30 s, and nothing else opens meanwhile: over now, not in the next account's time.
    openRetry.wake()
    // Else the same account signed in again (recovery, replaced) sends the outbox's items without their files.
    wiping()
    // Registration waits for this bounded lock attempt and disk cleanup, never for a stale extension or network step.
    let before = deleting
    deleting = Task.detached(priority: .userInitiated) {
      await before?.value
      // Signed out: the hub told to stop waking this phone first, while the state is there (at most 10 s).
      var pushCleared = !signedOut
      if signedOut, let old { pushCleared = await PushOff.clear(old, within: 10) }
      await MediaStorage.clearAll()
      // Closing a client may wait for a network step; generation retirement fences its later shared writes.
      Task.detached(priority: .userInitiated) { old?.close() }
      let available = SharedStateFile.available
      let shared = available ? (try? SharedStateFile.database()) : nil
      let held = SharedStateFile.take(within: 3)
      defer { if held { SharedStateFile.give() } }
      // Retire the lock even if an extension never releases its old turn; cleared before a full wipe as well.
      SharedStateFile.rotateLock()
      // Not confirmed: the state kept aside (writers fenced now) before it is cleared, to ask again (`PushOff.retry`).
      if !pushCleared, available { PushOff.park() }
      StateFile.forget()
      // A database that no longer opens ("file is not a database") cannot be cleared: it goes, else every sign-in
      // and sign-up after registered into it and failed ("Something went wrong") until Yo was deleted.
      if available, shared.flatMap({ db in Diagnostics.attempt({ try db.clear() }) }) == nil {
        SharedStateFile.removeDatabase()
      }
      if fullLocalReset { LocalReset.wipe() }
    }
    RecoveryWords.delete()
    Stats.reset()
      // Else one tapped later would show under the next account.
    UNUserNotificationCenter.current().removeAllPendingNotificationRequests()
    UNUserNotificationCenter.current().removeAllDeliveredNotifications()
  }
}

enum AccountError: LocalizedError {
  case taken, noBackup, noPRF, tooMany, busy, keychain, restoreLater, removedInactive, hub(YoError)

  var errorDescription: String? {
    switch self {
    case .taken: "That name is taken. Try another."
    case .restoreLater: "Couldn’t restore. Try again."
    case .noBackup: "We couldn’t find your account. Try another passkey or recovery key."
    case .noPRF: "This passkey can’t be used to sign in to Yo. Try a different password manager."
    case .tooMany: "Too many tries. Try again later."
    case .busy: "Signing in already. Wait a moment."
    case .keychain: "Yo can’t use the keychain right now. Unlock your device and try again."
    case .removedInactive: replacedDeviceMessage(inactive: true)
    case .hub(let error) where SharedAccess.interrupted(error): "Yo was interrupted. Try again."
    case .hub(.Network): "Yo can’t reach its server. Check your connection and try again."
    case .hub(.Replaced): replacedDeviceMessage(inactive: false)
    case .hub(.DeviceLimit(let devices)): DeviceLimit.text(devices.count)
    case .hub(.Clock): productProblemText(problem: .wrongClock, lang: .english)
    // The raw error goes to the error log (Hub.run records it), never on screen.
    case .hub: "Something went wrong. Try again."
    }
  }
}

/// A new account's key, kept on this device until the hub answered: a retry after a lost answer uses the same key
/// and keeps the name.
enum NewAccountKey {
  private static func query(_ name: String) -> [String: Any] {
    [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: "app.justyo.new-account-key",
      kSecAttrAccount as String: Username.skeleton(name),
    ]
  }

  /// A keychain that does not answer throws: a new key would lose the name to the lost try.
  static func secret(for name: String) throws -> Data {
    if let data = try Keychain.read(query(name)), data.count == 32 { return data }
    let secret = Passkeys.random(32)
    try Keychain.write(query(name), secret, accessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly)
    return secret
  }

  static func has(_ name: String) -> Bool {
    guard let query = Keychain.own(query(name)) else { return false }
    return SecItemCopyMatching(query as CFDictionary, nil) == errSecSuccess
  }

  static func forget(_ name: String) { Keychain.delete(query(name)) }
}

/// The recovery key on this phone (this device only, while unlocked). The 12 words of before are only ever deleted.
enum RecoveryWords {
  private static var query: [String: Any] {
    [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: "app.justyo.recovery-words",
      kSecAttrAccount as String: "recovery-key",
    ]
  }

  static func save(_ key: String) throws {
    try Keychain.write(query, Data(key.utf8), accessible: kSecAttrAccessibleWhenUnlockedThisDeviceOnly)
  }

  /// Nil also where the keychain cannot be read (the phone locked): nothing is deleted or replaced for it (`read`).
  static func load() -> String? { (try? Keychain.read(query)).flatMap(key) }

  struct Kept {
    let saved: String?
    let staged: String?
    /// The staged one leaves its screen only once saved: nobody has seen it.
    let unseen: Bool
    /// The hub does not have it yet, and an app before this one may have shared it.
    var mayBeHeld: Bool { staged != nil && saved == nil && !unseen }
  }

  /// All that is kept, or an error: a nil here is surely none.
  static func read() throws -> Kept {
    try Kept(
      saved: Keychain.read(query).flatMap(key), staged: Keychain.read(staged).flatMap(key),
      unseen: Keychain.read(unseen) != nil)
  }

  /// Kept beside the current key until the hub has it (`settle`), so whichever the backup opens with is here. One not
  /// staged before is noted as unseen: it leaves its screen only once saved.
  static func stage(_ key: String) throws {
    if try read().staged != key { try Keychain.write(unseen, Data([1]), accessible: kSecAttrAccessibleWhenUnlockedThisDeviceOnly) }
    try Keychain.write(staged, Data(key.utf8), accessible: kSecAttrAccessibleWhenUnlockedThisDeviceOnly)
  }

  static func settle(_ key: String) throws {
    if load() != key { try save(key) }
    unstage()
  }

  static func unstage() {
    Keychain.delete(staged)
    Keychain.delete(unseen)
  }

  /// Only while it is surely still this key.
  static func unstage(_ key: String) { if (try? read())?.staged == key { unstage() } }

  /// A key someone may hold and the hub does not have, for the words at Sign Out.
  static var unsaved: Bool { (try? read())?.mayBeHeld == true }

  static func delete() {
    Keychain.delete(query)
    unstage()
    for old in ["words", "words.new"] {
      Keychain.delete(query.merging([kSecAttrAccount as String: old]) { $1 })
    }
  }

  private static var staged: [String: Any] { query.merging([kSecAttrAccount as String: "recovery-key.new"]) { $1 } }
  private static var unseen: [String: Any] { query.merging([kSecAttrAccount as String: "recovery-key.unseen"]) { $1 } }

  private static func key(_ data: Data) -> String? { RecoveryCode.parse(String(decoding: data, as: UTF8.self)) }
}

/// Accounts in the iCloud Keychain (spec 5.1): bring one back after reinstall or on a new iPhone, and list them on Sign
/// In. One item per hub and user id; signed-out items stay, marked, and are never restored silently.
enum SyncedAccount {
  typealias Item = SyncedItem

  static var host: String { Hub.home.host() ?? Hub.home.absoluteString }

  static var base: [String: Any] {
    [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: "app.justyo.account",
      kSecAttrSynchronizable as String: kCFBooleanTrue as Any,
    ]
  }

  private static func query(_ userID: Data) -> [String: Any] {
    base.merging([kSecAttrAccount as String: "\(host)/\(userID.map { String(format: "%02x", $0) }.joined())"]) { $1 }
  }

  /// `inVault`: not the account key any more; what is there stays, and there is no backup yet (`needsSave`).
  @MainActor
  static func save(_ account: Account, secret: Data, onlyIfMissing: Bool = false, inVault: Bool) {
    try? KeychainV1.moveHostItem()
    pendingSignOut.remove(account.userID)
    // Not readable now (locked) is not none: a door may be there, and nothing is written over it.
    let stored: Item?
    do { stored = try raw(account.userID) } catch {
      pendingSave.insert(account.userID)
      return
    }
    // A door item (Oy spec 2.6): the account key never goes back into the keychain. Signed in here, it is no signed-out
    // one any more; at a start it stays as another iPhone may have marked it.
    if var item = stored, syncedItemDoor(item: item) != nil {
      if !onlyIfMissing, item.signedOut == true { item.signedOut = false }
      if write(item, previous: stored) { pendingSave.remove(account.userID) } else { pendingSave.insert(account.userID) }
      return
    }
    let previous = stored.flatMap { syncedItemUpgraded(item: $0) }
    // An item of before (Ed25519, the 12 words) counts as missing.
    let there = onlyIfMissing && previous != nil && stored?.version == syncedItemVersion()
    // The hub not heard yet, or for the old path: nothing to write, so nothing waits either.
    if there && !inVault { return }
    guard
      SyncedRestore.takesKey(storedIsDoor: false, inVault: inVault, oldPathHolds: DeviceLinking.oldPathHolds)
    else {
      // The item of before is the way back until the door is in its place: signed in here, no signed-out one.
      if !onlyIfMissing, var item = stored, item.signedOut == true {
        item.signedOut = false
        write(item, previous: stored)
      }
      pendingSave.insert(account.userID)
      return
    }
    // The recovery key is unreadable while locked: keep the one already in the item then.
    let item = Item(
      username: account.username, userId: account.userID, accountKey: secret,
      byPasskey: account.byPasskey, byCode: account.byCode,
      codeAuth: account.codeAuth, passkeyAuth: account.passkeyAuth,
      recoveryKey: RecoveryWords.load() ?? previous?.recoveryKey, signedOut: false, version: syncedItemVersion(),
      legacySeed: previous?.legacySeed)
    // Not taken now (locked, passing error): retried at the next opening (`needsSave`).
    if write(item, previous: previous) {
      pendingSave.remove(account.userID)
    } else {
      pendingSave.insert(account.userID)
    }
  }

  /// The item of before without the recovery key, once the vault holds (issue #20: kept nowhere). False: not taken
  /// now (the next vault step tries again). `inVault`: as `save`, nothing; the door takes it out with the account key.
  @discardableResult
  static func dropRecoveryKey(_ userID: Data, inVault: Bool) -> Bool {
    guard !inVault, let stored = try? raw(userID), stored.recoveryKey != nil else { return true }
    var item = stored
    item.recoveryKey = nil
    return write(item, previous: stored)
  }

  /// The account's item once it has a vault: the keychain door's secret in place of the account key and the recovery
  /// key (Oy spec 2.6). Written over the item of before. False: not taken now, or that item could not be read.
  @discardableResult
  static func saveDoor(_ account: Account, door: Data) -> Bool {
    let stored: Item?
    do { stored = try raw(account.userID) } catch {
      pendingSave.insert(account.userID)
      return false
    }
    let base = stored ?? Item(
      username: account.username, userId: account.userID, accountKey: Data(), byPasskey: account.byPasskey,
      byCode: account.byCode, codeAuth: account.codeAuth, passkeyAuth: account.passkeyAuth, recoveryKey: nil,
      signedOut: false, version: syncedItemVersion(), legacySeed: nil)
    guard let item = syncedItemWithDoor(item: base, secret: door) else { return false }
    if write(item, previous: stored) {
      pendingSave.remove(account.userID)
      return true
    } else {
      pendingSave.insert(account.userID)
      return false
    }
  }

  // The keychain door's secret in the dry run (issue #20): an item of its own (another service, which an app of before
  // never reads), synced too, beside the item of before, which stays the account's until the hub has the old path off.
  private static func asideQuery(_ userID: Data) -> [String: Any] {
    query(userID).merging([kSecAttrService as String: "app.justyo.account-door"]) { $1 }
  }

  /// Keeps the keychain door's secret beside the item of before. False: not taken now.
  static func saveDoorAside(_ account: Account, door: Data) -> Bool {
    guard let query = Keychain.own(asideQuery(account.userID)) else { return false }
    let attributes: [String: Any] = [
      kSecValueData as String: door,
      kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
      kSecAttrLabel as String: "\(Hub.isDevApp ? "Yo Dev" : "Yo") – \(account.username) (vault)",
    ]
    let updated = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
    guard updated == errSecItemNotFound else { return updated == errSecSuccess }
    return SecItemAdd(query.merging(attributes) { $1 } as CFDictionary, nil) == errSecSuccess
  }

  static func doorAside(_ userID: Data) throws -> Data? { try Keychain.read(asideQuery(userID)) }

  static func deleteDoorAside(_ userID: Data) { Keychain.delete(asideQuery(userID)) }

  static func needsSave(_ userID: Data) -> Bool { pendingSave.contains(userID) }

  /// This iPhone's own note that its keychain is to get a door (set as it signs in through the vault, gone once saved):
  /// an item that is not there says nothing, the person may have taken it out.
  static func doorDue(_ userID: Data) -> Bool { ids("account.doorDue").contains(userID) }

  static func setDoorDue(_ userID: Data, _ due: Bool) { note(userID, due, "account.doorDue") }

  private static func note(_ userID: Data, _ due: Bool, _ key: String) {
    var noted = ids(key)
    if due { noted.insert(userID) } else { noted.remove(userID) }
    setIDs(noted, key)
  }

  @discardableResult
  static func write(_ item: Item, previous: Item?) -> Bool {
    guard item != previous else { return true }
    let data = syncedItemEncode(item: item)
    let attributes: [String: Any] = [
      kSecValueData as String: data,
      kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
      kSecAttrLabel as String: "\(Hub.isDevApp ? "Yo Dev" : "Yo") – \(item.username)",
    ]
    guard let query = Keychain.own(query(item.userId)) else { return false }
    let updated = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
    guard updated == errSecItemNotFound else { return updated == errSecSuccess }
    return SecItemAdd(query.merging(attributes) { $1 } as CFDictionary, nil) == errSecSuccess
  }

  static func load(_ userID: Data) -> Item? { try? read(userID) }

  static func read(_ userID: Data) throws -> Item? { try raw(userID).flatMap(usable) }

  /// An account item of today, or a door item (Oy spec 2.6).
  private static func usable(_ item: Item) -> Item? {
    syncedItemDoor(item: item) != nil ? item : syncedItemUpgraded(item: item)
  }

  private static func raw(_ userID: Data) throws -> Item? {
    try Keychain.read(query(userID)).flatMap { syncedItemDecode(json: $0) }
  }

  static func all() -> [Item] {
    try? KeychainV1.moveHostItem()
    retryPending()
    let (signedOut, deleted) = (pendingSignOut, pendingDelete)
    return stored().filter { !deleted.contains($0.userId) }.map { item in
      var item = item
      if signedOut.contains(item.userId) { item.signedOut = true }
      return item
    }
  }

  private static func stored() -> [Item] {
    guard var find = Keychain.own(base) else { return [] }
    find[kSecReturnAttributes as String] = true
    find[kSecReturnData as String] = true
    find[kSecMatchLimit as String] = kSecMatchLimitAll
    var result: CFTypeRef?
    guard SecItemCopyMatching(find as CFDictionary, &result) == errSecSuccess, let found = result as? [[String: Any]]
    else { return [] }
    return found
      .filter { ($0[kSecAttrAccount as String] as? String)?.hasPrefix("\(host)/") == true }
      .compactMap { ($0[kSecValueData as String] as? Data).flatMap { syncedItemDecode(json: $0) } }
      .compactMap(usable)
      .sorted { $0.username.localizedCaseInsensitiveCompare($1.username) == .orderedAscending }
  }

  /// Not taken now: noted, counted as signed out, retried at the next look (`retryPending`).
  static func markSignedOut(_ userID: Data) {
    if !signOut(userID) { pendingSignOut.insert(userID) }
  }

  private static func signOut(_ userID: Data) -> Bool {
    let found: Data?
    do { found = try Keychain.read(query(userID)) } catch { return false }
    guard let found else { return true }
    guard var item = syncedItemDecode(json: found) else { return false }
    guard item.signedOut != true else { return true }
    let previous = item
    item.signedOut = true
    return write(item, previous: previous)
  }

  /// Not deleted now: noted, never offered, retried at the next look (`retryPending`).
  static func delete(_ userID: Data) {
    deleteDoorAside(userID)
    setDoorDue(userID, false)
    let status = Keychain.delete(query(userID))
    if status == errSecSuccess || status == errSecItemNotFound {
      pendingDelete.remove(userID)
    } else {
      pendingDelete.insert(userID)
    }
  }

  static func retryPending() {
    for id in pendingDelete { delete(id) }
    for id in pendingSignOut where signOut(id) { pendingSignOut.remove(id) }
  }

  private static var pendingSignOut: Set<Data> {
    get { ids("account.pendingSignOut") } set { setIDs(newValue, "account.pendingSignOut") }
  }
  private static var pendingSave: Set<Data> {
    get { ids("account.pendingSave") } set { setIDs(newValue, "account.pendingSave") }
  }
  private static var pendingDelete: Set<Data> {
    get { ids("account.pendingDelete") } set { setIDs(newValue, "account.pendingDelete") }
  }
  private static func ids(_ key: String) -> Set<Data> { Set(UserDefaults.standard.array(forKey: key) as? [Data] ?? []) }
  private static func setIDs(_ ids: Set<Data>, _ key: String) { UserDefaults.standard.set(Array(ids), forKey: key) }

  /// Never brought back here silently: else two phones on one Apple Account would take it from each other.
  static var left: Data? {
    get { UserDefaults.standard.data(forKey: "account.left") }
    set { UserDefaults.standard.set(newValue, forKey: "account.left") }
  }
}

extension SyncedItem: Identifiable {
  public var id: Data { userId }
}
