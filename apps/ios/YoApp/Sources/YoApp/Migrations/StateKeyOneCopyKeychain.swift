// Remove with StateKeyOneCopy.swift: the keychain's part of the one-time step. The app's own item is found and deleted
// by its own access group (never the group's); the extensions note their reads of the group's key (StateKey.noteRead).
import Foundation
import OSLog

extension StateKeyOneCopy {
  /// Before the app opens its state (`AccountStore.openShared`): the own copy into the group where the group has none.
  /// Only for a build with an App Group: one without keeps its own key (Yo Dev from dev/push.sh).
  static func beforeOpening() {
    guard let slots = KeychainSlots.here() else { return }
    if prepare(slots) { log("copied into the group") }
  }

  /// After the app opened its state with the group's key; off the main thread. One keychain read once done.
  static func atStart() {
    guard let slots = KeychainSlots.here() else { return }
    let outcome = run(slots, fingerprint: StateKey.fingerprint)
    if outcome != .done { log(String(describing: outcome)) }
  }

  private static func log(_ what: String) {
    Logger(subsystem: "app.justyo", category: "account").notice("state key, one copy: \(what, privacy: .public)")
  }

  private struct KeychainSlots: StateKeySlots {
    let ownGroup: String

    /// The app's own access group, for a build with an App Group; nil elsewhere or while it is not known yet.
    static func here() -> KeychainSlots? {
      guard SharedStateFile.app, let own = Keychain.ownGroup(), own != ShareBridge.group else { return nil }
      return KeychainSlots(ownGroup: own)
    }

    func group() throws -> Data? { try StateKey.shared() }
    func own() throws -> Data? { try StateKey.copy(in: ownGroup) }
    func addGroup(_ key: Data) throws { try StateKey.addShared(key) }
    func deleteOwn() throws { try StateKey.deleteCopy(in: ownGroup) }
    func seenByExtensions() -> [String: String] { StateKey.seenByExtensions() }
  }
}
