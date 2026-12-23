// A registration that finds a state database made with another key: the keychain lost the old key while the App Group
// stayed (another app of the group kept it). Nothing opens it any more, and every sign-up failed with `State` until Yo
// was deleted. It is moved aside, whole and never deleted, and the registration gets a new one. Without the core and
// the keychain (RegistrationDatabase.swift), so state-aside.sh runs it on Linux.
import Foundation

enum StateAside {
  /// `open` as it is. Only where it fails with `misfit` (the database read, its key check not this key's; never a
  /// file or keychain that does not answer), the key read again is still the one used (`keyStands`), and no other key
  /// of this app opens it (`opensOtherwise`: also true if that cannot be told now), `folder` goes to `aside` in the turn.
  static func open<DB>(
    _ folder: URL, aside: URL, misfit: (any Error) -> Bool, keyStands: () throws -> Bool,
    opensOtherwise: () -> Bool, turn: @escaping (() throws -> Void) throws -> Void, moved: () -> Void = {},
    open: () throws -> DB
  ) throws -> DB {
    do { return try open() } catch where misfit(error) {
      guard (try? keyStands()) == true, !opensOtherwise() else { throw error }
      var went = false
      try turn {
        // Another process may have made a new one meanwhile.
        do { _ = try open() } catch where misfit(error) {
          let files = FileManager.default
          try files.createDirectory(at: aside, withIntermediateDirectories: true)
          // One rename: a database never meets the write-ahead log of another.
          try files.moveItem(at: folder, to: aside.appendingPathComponent(UUID().uuidString, isDirectory: true))
          went = true
        }
      }
      if went { moved() }
      return try open()
    }
  }
}
