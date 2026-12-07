// Sign-out's "stop waking this phone": the signed-out device's push registration cleared at the hub, confirmed
// (`YoClient.pushOff`). Not confirmed at once (offline, the hub away): the state is kept aside in the App Group
// (`folder`: outside the sign-out's wipe, never opened as an account), one entry per sign-out, and asks again
// (`pushOffParked`) at the next launch, foreground, network change and push, until the hub confirms. Else every Yo to
// the signed-out account woke this phone with "You may have received a Yo".
import Foundation
import YoCore

enum PushOff {
  /// The folder in the App Group the sign-out leaves (`LocalReset.wipe`); an entry per sign-out in it.
  static let folderName = "yo-pushoff"
  static var folder: URL? { ShareBridge.container?.appending(path: folderName, directoryHint: .isDirectory) }
  /// An entry: a snapshot of the state, one file. Written under the partial name, then moved into place.
  private static let entrySuffix = ".sqlite"
  private static let partial = ".part"

  /// The entries complete.
  private static var entries: [URL] {
    guard let folder else { return [] }
    return ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
      .filter { $0.lastPathComponent.hasSuffix(entrySuffix) }
  }

  static var pending: Bool { !entries.isEmpty }

  /// The client's push registration cleared, waiting at most `seconds` for the hub (the sign-out waits on it): true
  /// when the hub confirmed or the device is gone there.
  static func clear(_ client: YoClient, within seconds: Double) async -> Bool {
    let once = Once()
    return await withCheckedContinuation { done in
      DispatchQueue.global(qos: .userInitiated).async {
        let cleared = client.pushOff()
        if once.take() { done.resume(returning: cleared) }
      }
      DispatchQueue.global().asyncAfter(deadline: .now() + seconds) {
        if once.take() { done.resume(returning: false) }
      }
    }
  }

  /// A consistent snapshot of the shared state (`stateSnapshot`: one read transaction, whatever another process
  /// writes or checkpoints meanwhile) as a new entry, before the sign-out clears the state; earlier sign-outs' entries
  /// stay. Written under a partial name, then moved into place: a retry never reads half an entry.
  @discardableResult
  static func park() -> Bool {
    guard let folder, let state = SharedStateFile.folder else { return false }
    let manager = FileManager.default
    let name = UUID().uuidString
    let writing = folder.appending(path: name + partial)
    do {
      try manager.createDirectory(at: folder, withIntermediateDirectories: true,
        attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
      SharedStateFile.excludeFromBackup(folder)
      // Half entries of a sign-out that ended meanwhile.
      for stale in (try? manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
      where stale.lastPathComponent.hasSuffix(partial) { try? manager.removeItem(at: stale) }
      // Background time around the snapshot's SQLite access, as every state access (`StateStorage.access`): never
      // suspended with a lock on the group's database (0xdead10cc). Refused: not kept aside.
      let access = StateStorage.access
      guard access?.begin() ?? true else { throw SharedAccess.unavailable }
      defer { access?.end() }
      try stateSnapshot(from: state.appending(path: "tables.sqlite").path, to: writing.path)
      try manager.moveItem(at: writing, to: folder.appending(path: name + entrySuffix))
      return true
    } catch {
      Diagnostics.recordUnreported(error)
      try? manager.removeItem(at: writing)
      return false
    }
  }

  /// Each entry asks again; each goes once the hub confirmed (or it never will). One process at a time (a lock next to
  /// the folder); off the main thread: it waits for the network.
  static func retry() {
    guard pending, let lockURL = ShareBridge.container?.appending(path: folderName + ".lock") else { return }
    // Background time while it holds its lock and the entries open in the group (0xdead10cc); none left: later.
    let access = StateStorage.access
    guard access?.begin() ?? true else { return }
    defer { access?.end() }
    let fd = open(lockURL.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
    guard fd >= 0 else { return }
    defer { close(fd) }
    guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { return }  // another process asks now
    defer { flock(fd, LOCK_UN) }
    let key: Data
    do {
      guard let found = try StateKey.shared() else {
        // No key: no entry ever opens.
        for entry in entries { remove(entry) }
        return
      }
      key = found
    } catch {
      return  // locked since a restart: later
    }
    for entry in entries {
      let done: Bool
      do {
        let db = try StateDb.openFresh(path: entry.path, stateKey: key, diagnostics: StateFailureCounts())
        if let access { db.setAccess(access: access) }
        done = pushOffParked(transport: HubTransport(base: Hub.url, timeout: 15), db: db, stateKey: key)
      } catch YoError.State {
        done = true  // not this key's state: it never opens
      } catch {
        done = false  // the file not readable now (a passing failure): later
      }
      if done { remove(entry) }
    }
  }

  /// An entry and what SQLite may have put beside it while it was open.
  private static func remove(_ entry: URL) {
    for end in ["", "-journal", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: entry.path + end) }
  }

  /// Taken once: the first of the answer and the time.
  private final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var taken = false
    func take() -> Bool { lock.withLock { defer { taken = true }; return !taken } }
  }
}
