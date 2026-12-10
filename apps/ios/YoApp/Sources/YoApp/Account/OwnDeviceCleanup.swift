import Foundation

/// One install's record of its latest registration and the keys of previous never-fetched devices still to remove
/// (keys, not numbers: the hub gives a number again to another device).
struct OwnDeviceRecord: Codable, Equatable, Sendable {
  var userID: String
  var deviceKey: String
  var fetched: Bool
  var pendingRemove: [String]
}

/// Outcome of one best-effort `removeDevice` call.
enum OwnDeviceRemovalResult: Sendable {
  /// Removed, or permanently gone/invalid (404/400): drop from the queue.
  case done
  /// Transient failure (offline, 5xx): keep for the next start.
  case retry(String)
  /// This device itself was replaced: stop trying.
  case stop
}

/// Message shown on the welcome / sign-in screen when a device received 410.
func replacedDeviceMessage(inactive: Bool) -> String {
  if inactive {
    "This device was removed because it wasn't used for a long time. Link it again from your other device."
  } else {
    "Your account is in use on another device."
  }
}

/// Per-install tracking of this install's own device registration (a file of the App Group's, kept across a sign-out, never backed up).
/// Re-registering the same account queues its previous device for best-effort removal only if this install registered
/// it and it never completed an inbox fetch.
final class OwnDeviceCleanup: @unchecked Sendable {
  /// The record's file in the App Group's container. Never in a backup: restored to another phone, the record (as old
  /// as the backup) would have that phone remove this one's device.
  static let fileName = "own-device.json"

  private let lock = NSLock()
  private let read: () -> Data?
  private let write: (Data) -> Void

  init(read: @escaping () -> Data?, write: @escaping (Data) -> Void) {
    self.read = read
    self.write = write
  }

  convenience init(folder: URL?) {
    let file = folder?.appending(path: Self.fileName)
    self.init(
      read: { file.flatMap { try? Data(contentsOf: $0) } },
      write: { data in
        guard var file else { return }
        do {
          try data.write(to: file, options: .atomic)
          var values = URLResourceValues()
          values.isExcludedFromBackup = true
          try file.setResourceValues(values)
        } catch {
          // A record a backup might take, or none written: rather none (no device is removed then).
          try? FileManager.default.removeItem(at: file)
        }
      }
    )
  }

  private func loadLocked() -> OwnDeviceRecord? {
    guard let data = read() else { return nil }
    return try? JSONDecoder().decode(OwnDeviceRecord.self, from: data)
  }

  private func saveLocked(_ record: OwnDeviceRecord) {
    if let data = try? JSONEncoder().encode(record) { write(data) }
  }

  /// Records a completed registration and returns any pending devices to remove for `userID`.
  @discardableResult
  func onRegistered(userID: String, deviceKey: String) -> [String] {
    lock.lock()
    defer { lock.unlock() }
    let prev = loadLocked()
    var pending: [String] = []
    if let p = prev, p.userID == userID {
      if p.deviceKey == deviceKey {
        return p.pendingRemove
      }
      pending = p.pendingRemove.filter { $0 != deviceKey }
      if !p.fetched, !pending.contains(p.deviceKey) {
        pending.append(p.deviceKey)
      }
    }
    let next = OwnDeviceRecord(
      userID: userID, deviceKey: deviceKey, fetched: false, pendingRemove: pending)
    saveLocked(next)
    return pending
  }

  /// Marks this install's recorded device as having fetched the inbox at least once.
  func markFetched(userID: String, deviceKey: String) {
    lock.lock()
    defer { lock.unlock() }
    guard var record = loadLocked(), record.userID == userID, record.deviceKey == deviceKey, !record.fetched else {
      return
    }
    record.fetched = true
    saveLocked(record)
  }

  /// Whether any previous never-fetched devices are queued for removal for `userID`.
  func hasPending(userID: String) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    guard let record = loadLocked(), record.userID == userID else { return false }
    return !record.pendingRemove.isEmpty
  }

  /// Best-effort removal of queued previous never-fetched devices for `userID`.
  /// Never removes `currentKey`. Returns any transient failure descriptions for logging.
  @discardableResult
  func cleanup(
    userID: String, currentKey: String, remove: (String) -> OwnDeviceRemovalResult
  ) -> [(String, String)] {
    let queued: [String] = {
      lock.lock()
      defer { lock.unlock() }
      guard let record = loadLocked(), record.userID == userID else { return [] }
      return record.pendingRemove
    }()
    guard !queued.isEmpty else { return [] }
    var remaining: [String] = []
    var errors: [(String, String)] = []
    var stopped = false
    for key in queued {
      if key == currentKey { continue }
      if stopped {
        remaining.append(key)
        continue
      }
      switch remove(key) {
      case .done:
        break
      case .retry(let reason):
        remaining.append(key)
        errors.append((key, reason))
      case .stop:
        remaining.append(key)
        stopped = true
      }
    }
    lock.lock()
    defer { lock.unlock() }
    if var record = loadLocked(), record.userID == userID {
      // Preserve anything newly queued while network calls ran, minus what finished.
      let finished = Set(queued).subtracting(remaining)
      var updated = record.pendingRemove.filter { !finished.contains($0) && $0 != currentKey }
      for n in remaining where !updated.contains(n) { updated.append(n) }
      record.pendingRemove = updated
      saveLocked(record)
    }
    return errors
  }
}
