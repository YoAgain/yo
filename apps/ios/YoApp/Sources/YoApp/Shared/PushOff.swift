// Sign-out's "stop waking this phone": the signed-out device's push registration cleared at the hub, confirmed
// (`YoClient.pushOff`). Not confirmed at once (offline, the hub away): the state is kept aside in the App Group
// (`folder`: outside the sign-out's wipe, never opened as an account) and asks again (`pushOffParked`) at the next
// launch, foreground, network change and push, until the hub confirms. Else every Yo to the signed-out account woke
// this phone with "You may have received a Yo".
import Foundation
import YoCore

enum PushOff {
  /// The folder in the App Group the sign-out leaves (`LocalReset.wipe`).
  static let folderName = "yo-pushoff"
  static var folder: URL? { ShareBridge.container?.appending(path: folderName, directoryHint: .isDirectory) }
  private static let files = ["tables.sqlite", "tables.sqlite-wal", "tables.sqlite-shm"]

  static var pending: Bool {
    folder.map { FileManager.default.fileExists(atPath: $0.appending(path: files[0]).path) } ?? false
  }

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

  /// The shared state's files copied aside, while the caller holds the turn and before the sign-out clears them.
  @discardableResult
  static func park() -> Bool {
    guard let folder, let state = SharedStateFile.folder else { return false }
    let manager = FileManager.default
    remove()
    do {
      try manager.createDirectory(at: folder, withIntermediateDirectories: true,
        attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
      for name in files where manager.fileExists(atPath: state.appending(path: name).path) {
        try manager.copyItem(at: state.appending(path: name), to: folder.appending(path: name))
      }
      SharedStateFile.excludeFromBackup(folder)
      return pending
    } catch {
      Diagnostics.recordUnreported(error)
      remove()
      return false
    }
  }

  static func remove() {
    if let folder { try? FileManager.default.removeItem(at: folder) }
  }

  /// The state kept aside asks again; gone once the hub confirmed (or it never will). One process at a time (a lock
  /// next to it); off the main thread: it waits for the network.
  static func retry() {
    guard pending, let folder, let lockURL = ShareBridge.container?.appending(path: folderName + ".lock") else { return }
    let fd = open(lockURL.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
    guard fd >= 0 else { return }
    defer { close(fd) }
    guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { return }  // another process asks now
    defer { flock(fd, LOCK_UN) }
    guard pending else { return }
    let key: Data
    do {
      guard let found = try StateKey.shared() else { return remove() }  // no key: the copy never opens
      key = found
    } catch {
      return  // locked since a restart: later
    }
    let done: Bool
    do {
      let db = try StateDb.openFresh(
        path: folder.appending(path: files[0]).path, stateKey: key, diagnostics: StateFailureCounts())
      done = pushOffParked(transport: HubTransport(base: Hub.url, timeout: 15), db: db, stateKey: key)
    } catch YoError.State {
      done = true  // not this key's state: it never opens
    } catch {
      done = false  // the file not readable now (a passing failure): later
    }
    if done { remove() }
  }

  /// Taken once: the first of the answer and the time.
  private final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var taken = false
    func take() -> Bool { lock.withLock { defer { taken = true }; return !taken } }
  }
}
