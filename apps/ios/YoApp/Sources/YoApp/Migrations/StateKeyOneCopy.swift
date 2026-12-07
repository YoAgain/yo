// Remove once no install from before 1.1 is left (YoAgain/yo#20: one State Key copy, the App Group's).
// Builds before the App Group kept the state key in the app's own keychain group; moving the state into the group
// copied the key there and left the app's own copy. From 1.1 the group's is the only one: the app's own copy goes,
// once, here. The decision is plain Swift (tests/state-key-one-copy.sh runs it on Linux); the keychain's part is
// StateKeyOneCopyKeychain.swift.
import Foundation

/// Where the state key may lie, as the migration sees it. Reads throw when the keychain does not answer now (before
/// the first unlock, a passing error): never taken for "none".
protocol StateKeySlots {
  /// The App Group's item: the one copy the app and its extensions read.
  func group() throws -> Data?
  /// The app's own item, in its own keychain group (no extension reads it).
  func own() throws -> Data?
  /// Adds the group's item; never replaces one there.
  func addGroup(_ key: Data) throws
  /// Deletes the app's own item, and only that one.
  func deleteOwn() throws
  /// What each extension noted of the group's key it opened the state with: executable name → fingerprint.
  func seenByExtensions() -> [String: String]
}

enum StateKeyOneCopy {
  /// The notification service: the extension that opens the state most often. The share sheet and the controls hold
  /// the same keychain group (the App Group's) and read it the same way.
  static let witness = "YoNotify"

  enum Outcome: Equatable {
    /// One copy: the group's (or no key at all).
    case done
    /// Both hold the same key; the notification service has not read the group's yet (asked again at the next start).
    case waitingForExtension
    /// The own copy is another key than the group's: it may still open something sealed before the group had a key
    /// (old state, media manifests), so it stays.
    case keptAnotherKey
    /// No group copy to verify yet (`prepare` copies it).
    case noGroupCopy
    /// The keychain did not answer, or did not take a change: nothing more now, the next start again.
    case notNow
  }

  /// Before the app opens its state: only the own copy (a move into the group cut off before it wrote the key there)
  /// is copied into the group, so the app and the extensions can open the state. Never deletes anything. True when
  /// the group holds the own copy now. The group is read first: one read on a start with a group copy.
  @discardableResult
  static func prepare(_ slots: StateKeySlots) -> Bool {
    do {
      guard try slots.group() == nil, let own = try slots.own() else { return false }
      try slots.addGroup(own)
      return try slots.group() == own
    } catch {
      return false
    }
  }

  /// After the app opened its state with the group's key, at each start, idempotent: killed between any two keychain
  /// calls, the next start finds what was done and goes on. The own copy is deleted only when it is the same key as
  /// the group's (so whatever read the own one finds the same bytes in the group), the app read the group's, and the
  /// notification service read that same key there.
  static func run(_ slots: StateKeySlots, fingerprint: (Data) -> String) -> Outcome {
    do {
      guard let own = try slots.own() else { return .done }
      guard let group = try slots.group() else { return .noGroupCopy }
      guard own == group else { return .keptAnotherKey }
      guard slots.seenByExtensions()[witness] == fingerprint(group) else { return .waitingForExtension }
      try slots.deleteOwn()
      return try slots.own() == nil ? .done : .notNow
    } catch {
      return .notNow
    }
  }
}
