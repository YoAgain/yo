// What a failed sign-in from the synced account item (iCloud Keychain) does with that item: nothing. No answer of the
// hub says an account is gone for good: `409` is a name taken by another key, the account's device limit or an
// account with a vault; 5xx, `426` and the network pass. The item is kept and tried again at the next start; the
// person removes it on the sign-in page. (A hub `500` followed by a `409` took two people's items out on 4 Dec.)
import YoCore

enum SyncedRestore {
  /// Whether a sign-in from the synced item that failed with `error` takes the item out of the keychain: never.
  static func removesItem(after error: Error) -> Bool { false }

  /// Whether the account key goes into the item: without a word from the hub, unless this device knows that the account
  /// is its vault's, a vault's door is there already, or it signed in or up and the hub has not said yet
  /// whether the old path is off (`modeDue`).
  static func takesKey(storedIsDoor: Bool, inVault: Bool, modeDue: Bool) -> Bool {
    !storedIsDoor && !inVault && !modeDue
  }

  /// Whether this iPhone sees to its keychain door (the core gives the one there back while it opens the vault): it
  /// noted that one is to come (`doorDue`), or its iCloud Keychain has the account. Neither: the person took it out.
  static func keepsDoor(doorDue: Bool, inKeychain: Bool) -> Bool { doorDue || inKeychain }
}
