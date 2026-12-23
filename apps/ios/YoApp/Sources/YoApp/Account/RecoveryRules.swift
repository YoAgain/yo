import Foundation

/// Saving could put a recovery key in another's place: asked first. `sure`: the hub said there is one.
struct RecoveryReplaces: Error, Equatable {
  let sure: Bool
}

/// A recovery key is stored without asking only on the hub's word of just now that there is no other (Android's
/// RecoveryRules).
enum RecoveryRules {
  /// `hasBackup`: nil when the hub does not say.
  static func question(hasBackup: Bool?) -> RecoveryReplaces? {
    hasBackup == false ? nil : RecoveryReplaces(sure: hasBackup == true)
  }

  /// The hub's refusal of a first backup: another was made meanwhile, or it does not know the request; else nil.
  static func refused(_ status: UInt16) -> RecoveryReplaces? {
    switch status {
    case 409: RecoveryReplaces(sure: true)
    case 404, 405: RecoveryReplaces(sure: false)
    default: nil
    }
  }

  /// Refused by the hub itself: nothing was stored. Anything else (no answer, 5xx, 408) leaves it unknown.
  static func surelyNotThere(_ status: UInt16) -> Bool { (400..<500).contains(status) && status != 408 }

  /// Whether the recovery key is on, the same on every screen: with the vault its own note, which the account's devices
  /// share, else what this phone knows.
  static func keyOn(vault: Bool, confirmed: Bool, secured: Bool, saved: Bool, here: Bool) -> Bool {
    vault ? confirmed : secured && saved && here
  }

  /// Whether the vault's note that the person has the key is made up for: for the one saved on its screen here (`noted`,
  /// its door), whose note did not get there; and for the one saved before the vault (`savedBefore`), whose door came
  /// with it, in the moment a keychain door was made. Any other may be another device's that nobody has seen.
  static func confirms(
    confirmed: Bool, door: Data, made: UInt64, noted: Data?, savedBefore: Bool, keychains: [UInt64]
  ) -> Bool {
    !confirmed && (door == noted || savedBefore && keychains.contains(made))
  }

  /// A passkey the account has that is no door of the vault yet: one of before the vault, which only the backup of
  /// before knows, or one made here and not tried to the end (`pending`). `taken`: the vault had passkeys already.
  static func passkeyToConfirm(vault: Bool, doors: Int, before: Bool, taken: Bool, pending: Bool) -> Bool {
    vault && (pending || before && !taken && doors == 0)
  }
}
