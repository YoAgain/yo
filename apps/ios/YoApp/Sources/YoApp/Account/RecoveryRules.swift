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

  /// The red dot "secure your account": the iCloud Keychain does not have the account and the person has no way back of
  /// their `own`. Not known yet (`keychain` nil) is no "no": no dot flashes at the start or as an account begins.
  static func needsWayBack(keychain: Bool?, own: Bool) -> Bool { keychain == false && !own }

  /// Whether the vault has a recovery key (`door`) that nobody said they have: told beside its switch, which is off.
  static func keyNotConfirmed(vault: Bool, door: Bool, on: Bool) -> Bool { vault && door && !on }

  /// Whether the vault's note that the person has the key is made up for: only for the one saved on its screen here
  /// (`noted`, its door), whose note did not get there. That a key came with the vault says nothing: `recovery.saved` is
  /// true as well after a sign-out, for an account signed in by a way that shows no key. The person types such a one
  /// (`confirmRecoveryKey`).
  static func confirms(confirmed: Bool, door: Data, noted: Data?) -> Bool { !confirmed && door == noted }

  /// Whether the key's screen says "Saved". `onScreen`: the key is there, else only the vault's note tells.
  static func keySaved(vault: Bool, confirmed: Bool, saved: Bool, onScreen: Bool) -> Bool {
    onScreen ? saved : vault && confirmed
  }

  /// Whether to ask for a passkey the account has already before one is made, which may take its place. Only where there
  /// surely is none (`noPasskeyBefore`, or it was asked: `settled`) nothing is asked.
  static func asksForPasskey(toConfirm: Bool, settled: Bool) -> Bool { toConfirm || !settled }

  /// Whether the account surely had no passkey before its vault: it began here without one (`none`) and this phone moved
  /// it (`moved`) as its only device (`devices`; nil: not known). Another device may have made one.
  static func noPasskeyBefore(none: Bool, moved: Bool, devices: Int?) -> Bool { none && moved && devices == 1 }

  /// A passkey the account has that is no door of the vault yet: one of before the vault, which only the backup of
  /// before knows, or one made here and not tried to the end (`pending`). `taken`: the vault had passkeys already.
  static func passkeyToConfirm(vault: Bool, doors: Int, before: Bool, taken: Bool, pending: Bool) -> Bool {
    vault && (pending || before && !taken && doors == 0)
  }

  /// Whether anything but this phone brings the account back. `secured`: what this phone knows, for an account without
  /// a vault. `recoveryKey`: one the person said they have; the door of a key turned off, or never saved, opens for
  /// nobody. `passkeyBefore`: one of before the vault still does, as long as its backup is there (`inVault`: gone). One
  /// made here and not tried to the end is no way back: the hub knows no door of it, and signing out forgets it.
  static func hasWayBack(
    vault: Bool, inVault: Bool, passkeys: Int, recoveryKey: Bool, passkeyBefore: Bool, passkeyTaken: Bool, secured: Bool
  ) -> Bool {
    guard vault else { return secured }
    return passkeys > 0 || recoveryKey || !inVault
      && passkeyToConfirm(vault: true, doors: passkeys, before: passkeyBefore, taken: passkeyTaken, pending: false)
  }
}
