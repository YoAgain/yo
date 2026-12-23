// The group's key and database for a registration (`StateAside`). The app's alone: an extension never registers.
import Foundation
import Security
import YoCore

enum RegistrationDatabase {
  private static func misfit(_ error: any Error) -> Bool {
    if case YoError.State = error { true } else { false }
  }

  /// `unlocked`: the phone is unlocked now. Else a key not found beside a database may only be out of reach.
  static func open(unlocked: Bool) throws -> (db: StateDb, key: Data) {
    guard let folder = SharedStateFile.folder, let container = SharedStateFile.container else { throw YoError.State }
    if !unlocked, StateStorage.exists(folder), try StateKey.shared() == nil {
      throw Keychain.Failure(status: errSecInteractionNotAllowed)
    }
    let key = try StateKey.makeShared()
    let aside = container.appending(path: "yo-state-aside", directoryHint: .isDirectory)
    let db = try StateAside.open(
      folder, aside: aside, misfit: misfit,
      keyStands: { try unlocked && StateKey.shared() == key },
      opensOtherwise: { opens(folder, withoutKey: key) },
      turn: { work in
        guard SharedStateFile.take(within: 3) else { throw SharedAccess.unavailable }
        defer { SharedStateFile.give() }
        try work()
      },
      moved: {
        SharedStateFile.excludeFromBackup(aside)
        CountedErrors.record(domain: "StateAside", place: "RegistrationDatabase", code: "moved", expected: true)
      },
      open: { try SharedStateFile.database() })
    return (db, key)
  }

  /// Whether the app's own key of before the App Group, or one of another group, opens it. Not known now: yes.
  private static func opens(_ folder: URL, withoutKey key: Data) -> Bool {
    let own: Data?
    do { own = try StateKey.load() } catch { return true }
    for other in [own].compactMap({ $0 }) + StateKey.others() where other != key {
      do {
        _ = try StateDb.openFresh(
          path: folder.appending(path: "tables.sqlite").path, stateKey: other, diagnostics: StateFailureCounts())
        return true
      } catch {
        if !misfit(error) { return true }
      }
    }
    return false
  }
}
