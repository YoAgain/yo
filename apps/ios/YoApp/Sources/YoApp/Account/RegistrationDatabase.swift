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
    let aside = aside(in: container)
    let db = try StateAside.open(
      folder, aside: aside, misfit: misfit,
      keyStands: { try unlocked && StateKey.shared() == key },
      opensOtherwise: { opens(folder, withoutKey: key) },
      turn: inTurn,
      moved: {
        SharedStateFile.excludeFromBackup(aside)
        CountedErrors.record(domain: "StateAside", place: "RegistrationDatabase", code: "moved", expected: true)
      },
      open: { try SharedStateFile.database() })
    return (db, key)
  }

  private static func aside(in container: URL) -> URL {
    container.appending(path: "yo-state-aside", directoryHint: .isDirectory)
  }

  private static func inTurn(_ work: () throws -> Void) throws {
    guard SharedStateFile.take(within: 3) else { throw SharedAccess.unavailable }
    defer { SharedStateFile.give() }
    try work()
  }

  // `StateReturn` on the group's state.

  static func away() throws { try moving { try StateReturn.away($0, aside: $1) } }
  static func back() throws { try moving { try StateReturn.back($0, aside: $1) } }
  static func done() throws { try moving { try StateReturn.done(aside: $1) } }
  /// The state goes aside for good, with nothing sure to come in its place: still there for a later rescue.
  static func setAside() throws { try moving { folder, aside in
    guard StateStorage.exists(folder) else { return }
    try StateReturn.away(folder, aside: aside)
    try StateReturn.done(aside: aside)
  } }

  /// Before the state is opened.
  static func settle() throws {
    guard let container = SharedStateFile.container,
      FileManager.default.fileExists(atPath: aside(in: container).appending(path: "return").path)
    else { return }
    try moving { folder, aside in
      try StateReturn.settle(folder, aside: aside) {
        guard StateStorage.exists(folder) else { return false }
        return try SharedStateFile.database().registered()
      }
    }
  }

  private static func moving(_ work: (URL, URL) throws -> Void) throws {
    guard let folder = SharedStateFile.folder, let container = SharedStateFile.container else { throw YoError.State }
    let aside = aside(in: container)
    try inTurn { try work(folder, aside) }
    if FileManager.default.fileExists(atPath: aside.path) { SharedStateFile.excludeFromBackup(aside) }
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
