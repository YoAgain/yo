import Foundation
import Testing
import YoCore

import Security

/// Which synced item lets the standalone watch in without a code (SyncedDoor.find), on items as the iPhone writes them.
/// The Simulator's keychain stands in for iCloud's; every test starts and ends without items.
@Suite(.serialized) struct SyncedDoorTests {
  let host = "door.test"
  let door = Data(repeating: 7, count: 32)

  private func put(_ user: String, _ name: String, door: Data?, signedOut: Bool = false, host: String? = nil) {
    let id = Data(stride(from: 0, to: user.count, by: 2).compactMap { UInt8(user.dropFirst($0).prefix(2), radix: 16) })
    let base = SyncedItem(
      username: name, userId: id, accountKey: door == nil ? Data(repeating: 1, count: 32) : Data(), byPasskey: false,
      byCode: false, codeAuth: nil, passkeyAuth: nil, recoveryKey: nil, signedOut: signedOut,
      version: syncedItemVersion(), legacySeed: nil)
    let item = door.flatMap { syncedItemWithDoor(item: base, secret: $0) } ?? base
    let add: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: SyncedDoor.service,
      kSecAttrSynchronizable as String: kCFBooleanTrue as Any, kSecAttrAccount as String: "\(host ?? self.host)/\(user)",
      kSecValueData as String: syncedItemEncode(item: item),
    ]
    #expect(SecItemAdd(add as CFDictionary, nil) == errSecSuccess)
  }

  private func clear() {
    let all: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: SyncedDoor.service,
      kSecAttrSynchronizable as String: kSecAttrSynchronizableAny,
    ]
    SecItemDelete(all as CFDictionary)
  }

  @Test func oneAccountWithADoor() {
    clear()
    defer { clear() }
    put("aa", "Ann", door: door)
    let found = SyncedDoor.find(host: host, left: nil)
    #expect(found?.username == "Ann")
    #expect(found?.door == door)
  }

  @Test func noneWhereAQRCodeIsNeeded() {
    clear()
    defer { clear() }
    #expect(SyncedDoor.find(host: host, left: nil) == nil, "no item")
    put("aa", "Ann", door: door, signedOut: true)
    #expect(SyncedDoor.find(host: host, left: nil) == nil, "signed out")
    put("bb", "Ben", door: door, host: "other.test")
    #expect(SyncedDoor.find(host: host, left: nil) == nil, "another hub's")
    put("cc", "Cid", door: door)
    #expect(SyncedDoor.find(host: host, left: "cc") == nil, "the account took this watch out")
    #expect(SyncedDoor.find(host: host, left: nil)?.username == "Cid")
  }

  @Test func severalAccountsNeedAChoice() {
    clear()
    defer { clear() }
    put("aa", "Ann", door: door)
    put("bb", "Ben", door: nil)  // an account from before the vault: no door, but it counts (as on the iPhone)
    #expect(SyncedDoor.find(host: host, left: nil) == nil)
  }
}
