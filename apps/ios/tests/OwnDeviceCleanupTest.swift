import Foundation

func check(_ condition: Bool, _ message: String) {
  if !condition {
    FileHandle.standardError.write(Data("FAIL: \(message)\n".utf8))
    exit(1)
  }
}

final class MemoryStore: @unchecked Sendable {
  var data: Data?
  func make() -> OwnDeviceCleanup {
    OwnDeviceCleanup(read: { self.data }, write: { self.data = $0 })
  }
}

// 1. Sign-in loop: never-fetched previous device is queued and removed; no stray device left.
do {
  let store = MemoryStore()
  let cleanup = store.make()
  check(cleanup.onRegistered(userID: "u1", deviceKey: "id1").isEmpty, "first reg has nothing pending")
  let q2 = cleanup.onRegistered(userID: "u1", deviceKey: "id2")
  check(q2 == ["id1"], "second reg queues device 1")
  var removed: [String] = []
  let errs = cleanup.cleanup(userID: "u1", currentKey: "id2") { n in
    removed.append(n)
    return .done
  }
  check(errs.isEmpty && removed == ["id1"], "device 1 removed")
  check(!cleanup.hasPending(userID: "u1"), "queue empty after removal")
}

// 2. Fetched device is never removed on re-registration.
do {
  let store = MemoryStore()
  let cleanup = store.make()
  cleanup.onRegistered(userID: "u1", deviceKey: "id1")
  cleanup.markFetched(userID: "u1", deviceKey: "id1")
  let q2 = cleanup.onRegistered(userID: "u1", deviceKey: "id2")
  check(q2.isEmpty && !cleanup.hasPending(userID: "u1"), "fetched device must never be queued")
}

// 3. Another install (separate store) never removes the first install's device.
do {
  let storeA = MemoryStore()
  let storeB = MemoryStore()
  storeA.make().onRegistered(userID: "u1", deviceKey: "id1")
  let qB = storeB.make().onRegistered(userID: "u1", deviceKey: "id2")
  check(qB.isEmpty, "other install has no record of device 1")
}

// 4. Transient failure stays queued for retry at next start; permanent done clears it.
do {
  let store = MemoryStore()
  let cleanup = store.make()
  cleanup.onRegistered(userID: "u1", deviceKey: "id1")
  cleanup.onRegistered(userID: "u1", deviceKey: "id2")
  let errs = cleanup.cleanup(userID: "u1", currentKey: "id2") { _ in .retry("offline") }
  check(errs.count == 1 && cleanup.hasPending(userID: "u1"), "transient error stays queued")

  // Next start reads the same persisted store and retries.
  let nextStart = store.make()
  check(nextStart.hasPending(userID: "u1"), "pending survives restart")
  var retried: [String] = []
  let errs2 = nextStart.cleanup(userID: "u1", currentKey: "id2") { n in
    retried.append(n)
    return .done
  }
  check(errs2.isEmpty && retried == ["id1"] && !nextStart.hasPending(userID: "u1"), "retry succeeds and clears")
}

// 5. The record's file is never in a backup (a Mac says so; on Linux: it is kept and read again).
do {
  let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
  try! FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
  OwnDeviceCleanup(folder: folder).onRegistered(userID: "u1", deviceKey: "id1")
  OwnDeviceCleanup(folder: folder).onRegistered(userID: "u1", deviceKey: "id2")
  #if canImport(Darwin)
    let file = folder.appending(path: OwnDeviceCleanup.fileName)
    check(try! file.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true, "not backed up")
    check(OwnDeviceCleanup(folder: folder).hasPending(userID: "u1"), "kept across starts")
  #endif
  try? FileManager.default.removeItem(at: folder)
}

// 6. Replaced vs removed-as-inactive copy.
check(
  replacedDeviceMessage(inactive: true)
    == "This device was removed because it wasn't used for a long time. Link it again from your other device.",
  "inactive message")
check(
  replacedDeviceMessage(inactive: false) == "Your account is in use on another device.",
  "replaced message stays unchanged")

print("ok")
