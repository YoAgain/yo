// The phone's storage full as a photo or video is written (MediaStorage.write). Foundation only: tests/storage-full.sh.
import Foundation

#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// The hint "iPhone Storage Full" begins with the first write that failed for it, not anew with each, and goes when
/// there is room again (then a full phone later is told again).
struct StorageFullGate: Sendable {
  private(set) var told = false
  private var some = false

  /// No room for the write: Foundation's NSFileWriteOutOfSpaceError (640), or the system's ENOSPC, also beneath it.
  static func isFull(_ error: Error) -> Bool {
    let error = error as NSError
    if error.domain == NSCocoaErrorDomain, error.code == NSFileWriteOutOfSpaceError { return true }
    if error.domain == NSPOSIXErrorDomain, error.code == Int(ENOSPC) { return true }
    guard let beneath = error.userInfo[NSUnderlyingErrorKey] as? NSError else { return false }
    return isFull(beneath)
  }

  /// Whether `folder` takes no more: asked with a small file, as SQLite's error does not always say it (its `-shm` file
  /// not made is 4618, whatever the reason).
  static func noRoom(in folder: URL) -> Bool {
    let file = folder.appendingPathComponent(".room-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: file) }
    do {
      try Data(count: 128 << 10).write(to: file)
      return false
    } catch { return isFull(error) }
  }

  /// A write failed for want of room: true when the hint is to show now.
  mutating func failed() -> Bool {
    defer { (told, some) = (true, false) }
    return !told
  }

  /// Little fits again: true once, for what is small to go on; the hint stays.
  mutating func little() -> Bool {
    defer { some = true }
    return told && !some
  }

  /// There is room: true when the hint shown is to go.
  mutating func written() -> Bool {
    defer { told = false }
    return told
  }
}

/// A little room held for small files, the Yos that wait (`UnsentYos`) and `ReportsOff`: once the phone is full, its writes get some of
/// it, so they outlast the process. Only for those: a database takes what it wants, when it wants. Files of their own, each
/// deleted whole: APFS gives that room back at once, that of a file cut shorter often not (measured on a full volume: 0 of
/// 319 writes went). Taken by others first: the write fails as without it.
struct Reserve: Sendable {
  static let count = 16
  static let size = 64 << 10
  let folder: URL

  private func file(_ n: Int) -> URL { folder.appendingPathComponent("\(n)") }

  func fill() {
    let manager = FileManager.default
    try? manager.createDirectory(at: folder, withIntermediateDirectories: true)
    // As much as fits.
    for n in 0..<Self.count where !manager.fileExists(atPath: file(n).path) {
      do { try Data(repeating: 1, count: Self.size).write(to: file(n)) } catch {
        try? manager.removeItem(at: file(n))
        return
      }
    }
  }

  /// False: nothing is left.
  func give() -> Bool {
    (0..<Self.count).contains { (try? FileManager.default.removeItem(at: file($0))) != nil }
  }

  /// `work`, and again with more and more of it while there is no room.
  func write(_ work: () throws -> Void) throws {
    while true {
      do { return try work() } catch {
        guard StorageFullGate.isFull(error), give() else { throw error }
      }
    }
  }
}
