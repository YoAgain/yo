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
}
