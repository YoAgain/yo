// The phone's storage full as a photo or video is written (MediaStorage.write). Foundation only: tests/storage-full.sh.
import Foundation

#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// The hint "iPhone Storage Full" is told once, not at each failed write, and goes when a write went through again
/// (then a full phone later is told again).
struct StorageFullGate: Sendable {
  private var told = false

  /// No room for the write: Foundation's NSFileWriteOutOfSpaceError (640), or the system's ENOSPC, also beneath it.
  static func isFull(_ error: Error) -> Bool {
    let error = error as NSError
    if error.domain == NSCocoaErrorDomain, error.code == NSFileWriteOutOfSpaceError { return true }
    if error.domain == NSPOSIXErrorDomain, error.code == Int(ENOSPC) { return true }
    guard let beneath = error.userInfo[NSUnderlyingErrorKey] as? NSError else { return false }
    return isFull(beneath)
  }

  /// A write failed for want of room: true when the hint is to show now.
  mutating func failed() -> Bool {
    defer { told = true }
    return !told
  }

  /// A write went through: true when the hint shown is to go.
  mutating func written() -> Bool {
    defer { told = false }
    return told
  }
}
