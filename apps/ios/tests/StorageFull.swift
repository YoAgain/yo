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
check(gate.little() && !gate.little() && gate.told, "a little room: once, and the hint stays")
check(!gate.failed() && gate.little(), "full again meanwhile")

// Asked with a file: a folder with room, one without (SMALL_DISK: a filled tmpfs, storage-full.sh), and one that is not
// there, which says nothing about room. Nothing is left behind.
let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
check(!StorageFullGate.noRoom(in: folder), "not there")
try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
check(!StorageFullGate.noRoom(in: folder), "room")
check(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty, "nothing left")
try FileManager.default.removeItem(at: folder)
if let small = ProcessInfo.processInfo.environment["SMALL_DISK"] {
  check(StorageFullGate.noRoom(in: URL(fileURLWithPath: small)), "no room")
  print("storage full: a full disk seen")
}
// The room held for the Yos that wait: a write takes as much of it as it needs, then fails as without it; filled again
// with room.
let kept = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
let reserve = Reserve(folder: kept)
func held() -> Int { ((try? FileManager.default.contentsOfDirectory(atPath: kept.path)) ?? []).count }
check(!reserve.give(), "none yet")
reserve.fill()
check(held() == Reserve.count, "held")
let full = NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))
var tries = 0
try reserve.write { tries += 1; if tries < 4 { throw full } }
check(tries == 4 && held() == Reserve.count - 3, "as much as it needed")
var refused = false
do { try reserve.write { throw full } } catch { refused = true }
check(refused && held() == 0, "used up: the write fails")
reserve.fill()
do { try reserve.write { throw NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES)) } } catch {}
check(held() == Reserve.count, "not for another failure")
try FileManager.default.removeItem(at: kept)
if let small = ProcessInfo.processInfo.environment["SMALL_DISK"] {
  // The disk full for real, all of it taken: the slice makes the room.
  let folder = URL(fileURLWithPath: small), room = Reserve(folder: folder.appendingPathComponent("reserve"))
  try FileManager.default.removeItem(at: folder.appendingPathComponent("fill"))
  room.fill()
  FileManager.default.createFile(atPath: folder.appendingPathComponent("fill").path, contents: nil)
  let fill = try FileHandle(forWritingTo: folder.appendingPathComponent("fill"))
  while (try? fill.write(contentsOf: Data(count: 4096))) != nil {}
  // APFS still takes small files then.
  for n in 0..<5000 { guard (try? Data(count: 3000).write(to: folder.appendingPathComponent("s\(n)"), options: .atomic)) != nil else { break } }
  let yos = folder.appendingPathComponent("yos.json"), data = Data(count: 3000)
  var bare = false
  do { try data.write(to: yos, options: .atomic) } catch { bare = StorageFullGate.isFull(error) }
  check(bare, "no room without it")
  try room.write { try data.write(to: yos, options: .atomic) }
  check(try Data(contentsOf: yos) == data, "written with it")
  print("storage full: written on a full disk")
}

// A Yo that comes again after a restart is counted once.
var counted = CountedYos([])
check(counted.new(["a/1", "a/2", "a/1"]) == 2, "each once")
var after = CountedYos(counted.ids)
check(after.new(["a/2", "a/3"]) == 1, "not again after a restart")
_ = after.new((0..<700).map { "b/\($0)" })
check(after.ids.count == 500 && after.new(["b/699"]) == 0, "the newest")
print("storage full: ok")
