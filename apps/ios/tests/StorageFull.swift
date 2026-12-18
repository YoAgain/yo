import Foundation

#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

func check(_ ok: Bool, _ what: String, line: Int = #line) {
  guard ok else { print("FAILED line \(line): \(what)"); exit(1) }
}

// A write that failed for want of room: Foundation's own error, or the system's beneath it.
check(StorageFullGate.isFull(NSError(domain: NSCocoaErrorDomain, code: NSFileWriteOutOfSpaceError)), "640")
check(StorageFullGate.isFull(NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))), "ENOSPC")
check(StorageFullGate.isFull(NSError(domain: NSCocoaErrorDomain, code: NSFileWriteUnknownError,
  userInfo: [NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))])), "ENOSPC beneath")
// Any other failure is no full phone.
check(!StorageFullGate.isFull(NSError(domain: NSCocoaErrorDomain, code: NSFileWriteNoPermissionError)), "locked")
check(!StorageFullGate.isFull(NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES))), "EACCES")
check(!StorageFullGate.isFull(NSError(domain: "other", code: 640)), "other domain")

// Told once, not at each failed write; again only after a write went through meanwhile, which also takes it away.
var gate = StorageFullGate()
check(!gate.written(), "nothing told, nothing to take away")
check(gate.failed(), "the first failure tells")
check(!gate.failed() && !gate.failed(), "told once")
check(gate.written(), "a write went: the hint goes")
check(!gate.written(), "gone once")
check(gate.failed(), "full again: told again")
print("storage full: ok")
