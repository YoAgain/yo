import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

final class Background: @unchecked Sendable {
  private let gate = NSLock()
  private var expiry: (@Sendable () -> Void)?
  private var ended = 0
  func begin(_ expire: @escaping @Sendable () -> Void) -> @Sendable () -> Void {
    gate.withLock { expiry = expire }
    return { self.gate.withLock { self.ended += 1 } }
  }
  func expire() { gate.withLock { expiry }?() }
  var ends: Int { gate.withLock { ended } }
}

let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: directory) }
let url = directory.appendingPathComponent("state.lock")
let probe = open(url.path, O_RDWR | O_CREAT, 0o600)
precondition(probe >= 0)
defer { close(probe) }
func isFree() -> Bool {
  let free = flock(probe, LOCK_EX | LOCK_NB) == 0
  if free { flock(probe, LOCK_UN) }
  return free
}

// A refused background task never gets a flock and never runs the protected work.
SharedAccess.hold = { _ in nil }
precondition(SharedAccess.take(url) == nil)
precondition(isFree())

let background = Background()
SharedAccess.hold = { background.begin($0) }
let turn = SharedAccess.take(url)!
precondition(!isFree())
precondition(turn.holds, "a turn taken holds")
background.expire()
precondition(isFree(), "expiry gives the other process the lock before ending background time")
precondition(!turn.holds, "a turn taken back never writes again (the core asks `held` before each write)")
precondition((try? turn.perform { preconditionFailure("late save") }) == nil)
let task = URLSession.shared.dataTask(with: URL(string: "https://example.invalid")!)
do {
  try turn.start(task)
  preconditionFailure("a revoked turn must not start another request")
} catch {}
precondition(task.state == .suspended)
turn.finish()
precondition(background.ends == 1)
precondition(SharedAccess.current == nil)

// A new turn after expiry is independent of the revoked one and can read state again.
let recovered = SharedAccess.take(url)!
let recoveredValue = try recovered.perform { 42 }
precondition(recoveredValue == 42)
// Its requests share one short budget, so the other process waiting for the turn is not kept past its wait by a
// request on a dead connection; a shorter timeout asked for stays.
precondition(recovered.requestTimeout(70) <= SharedAccess.requestBudget)
precondition(recovered.requestTimeout(70) > SharedAccess.requestBudget - 1)
precondition(recovered.requestTimeout(2) == 2)
recovered.finish()

// A turn held long tells which requests it made and how many of each, the most first: the step that made them.
let busy = SharedAccess.take(url)!
for place in ["GET v1/keys", "POST v1/inbox", "POST v1/inbox", "PUT v1/groups", "POST v1/inbox", "GET v1/keys"] {
  busy.note("HubTransport.request " + place, seconds: 0.1)
}
precondition(busy.made == "3 POST v1/inbox, 2 GET v1/keys, 1 PUT v1/groups", busy.made)
busy.finish()

// It tells the step it was longest at and whether it worked or waited. While it is held the lock's file names both, for
// one that waits in vain; given back, the file is empty.
let long = SharedAccess.take(url)!
long.doing("lib.rs:1 waits for lib.rs:2")
usleep(1_100_000)
long.doing("lib.rs:1")
func mark() -> String { (try? String(contentsOf: url, encoding: .utf8)) ?? "?" }
precondition(mark().hasSuffix(" lib.rs:1"), mark())
precondition(long.story.hasSuffix(", 1 s at lib.rs:1 waits for lib.rs:2") && long.story.hasPrefix("cpu 0.0 s"), long.story)
let other = SharedAccess.Lifetime()
let waited = DispatchSemaphore(value: 0)
DispatchQueue.global().async {
  other.run { precondition(SharedAccess.take(url, within: 0.05) == nil) }
  waited.signal()
}
waited.wait()
precondition(SharedAccess.keptBy?.hasPrefix("kept by check for ") == true && SharedAccess.keptBy!.hasSuffix(" s, at lib.rs:1"),
  SharedAccess.keptBy ?? "nobody")
long.finish()
precondition(mark().isEmpty, mark())
// Taken back: empty as well, and a step told later writes nothing into the next one's.
let taken = SharedAccess.take(url)!
taken.doing("lib.rs:3")
background.expire()
taken.doing("lib.rs:4")
precondition(mark().isEmpty, mark())
taken.finish()
// A process killed in its turn: the next one says so, once.
try "YoNotify 5 lib.rs:7".write(to: url, atomically: false, encoding: .utf8)
// Found days later: it ended when its file was written last, not now.
let died = Int(Date.now.timeIntervalSince1970) - 5 * 86_400
try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: Double(died))], ofItemAtPath: url.path)
let after = SharedAccess.take(url)!
precondition(after.endedInTurn == "YoNotify at lib.rs:7", after.endedInTurn ?? "nothing")
precondition(after.endedAt == died, "\(after.endedAt ?? 0)")
after.finish()
let again = SharedAccess.take(url)!
precondition(again.endedInTurn == nil)
again.finish()

// Why iOS ended Yo: faults alone. An ordinary end, or one with a crash report of its own, makes no report at all: any
// report counts against the phone in Error-free, an expected one too.
precondition(AppExits.told(["normal": 9, "memory pressure": 4, "abnormal": 1, "watchdog": 0], front: false).isEmpty)
precondition(AppExits.told(["normal": 9, "watchdog": 1, "locked file": 2], front: false) == [
  .init(place: "in the background", code: "locked file", count: 2), .init(place: "in the background", code: "watchdog", count: 1),
])
// An end in a turn is told with the one fault it surely belongs to: the app's, in that payload's time, no other end there.
func day(_ number: Double) -> Date { Date(timeIntervalSince1970: number * 86_400) }
func note(_ who: String, _ at: Double) -> String { SharedAccess.endedNote(who, at: Int(at * 86_400)) }
func traced(_ notes: [String], _ counts: [String: Int]) -> String {
  AppExits.detail(notes, of: "Yo", told: AppExits.told(counts, front: false), all: counts.values.reduce(0, +), from: day(100), to: day(101))
}
let ended = note("Yo at lib.rs:7", 100.5)
precondition(traced([ended], ["watchdog": 1]) == "ended in its turn: Yo at lib.rs:7")
precondition(traced([ended], ["locked file": 1]) == "ended in its turn: Yo at lib.rs:7")
precondition(traced([ended], ["locked file": 1, "memory pressure": 3]).isEmpty, "perhaps another lock's, the note another end's")
precondition(traced([ended, note("YoNotify at lib.rs:9", 100.6), note("Yo at lib.rs:9", 102)], ["watchdog": 1]).hasSuffix("lib.rs:7"))
precondition(traced([note("Yo at lib.rs:7", 99.5)], ["watchdog": 1]).isEmpty, "before the payload's time")
precondition(traced([note("Yo at lib.rs:7", 101.5)], ["watchdog": 1]).isEmpty, "after the payload's time")
precondition(traced([note("YoNotify at lib.rs:7", 100.5)], ["watchdog": 1]).isEmpty, "an extension's")
precondition(traced([ended, note("Yo at lib.rs:9", 100.6)], ["watchdog": 1]).isEmpty, "two ends in a turn")
precondition(traced([ended], ["watchdog": 1, "normal": 1]).isEmpty, "perhaps closed by the person")
precondition(traced([ended], ["locked file": 2]).isEmpty && traced([ended], ["locked file": 1, "watchdog": 1]).isEmpty, "two faults")
precondition(AppExits.left([ended, note("Yo at lib.rs:9", 102)], after: day(101)) == [note("Yo at lib.rs:9", 102)], "told once")

// A sign-in makes many requests in a row in one turn, and no other process waits for it: a slow hub gets longer. Once
// Yo leaves the front (or its background time ends) the lock is free at once all the same, whatever budget is left:
// never a lock held into the suspension (0xdead10cc). The next turn has the short budget again.
let signingIn = SharedAccess.take(url)!
signingIn.budget = SharedAccess.signInBudget
precondition(signingIn.requestTimeout(70) > 50 && signingIn.requestTimeout(70) <= 60)
precondition(signingIn.requestTimeout(15) == 15)
background.expire()
precondition(isFree(), "left the front: free at once")
precondition(!signingIn.holds && (try? signingIn.perform { 1 }) == nil)
signingIn.finish()
let afterwards = SharedAccess.take(url)!
precondition(afterwards.requestTimeout(70) <= SharedAccess.requestBudget)
afterwards.finish()

// Expiry waits for an atomic disk operation, but never waits for the rest of the core's turn.
let disk = SharedAccess.take(url)!
let entered = DispatchSemaphore(value: 0)
let release = DispatchSemaphore(value: 0)
let written = DispatchSemaphore(value: 0)
let revoked = DispatchSemaphore(value: 0)
DispatchQueue.global().async {
  try! disk.perform {
    entered.signal()
    release.wait()
    precondition(!isFree())
  }
  written.signal()
}
entered.wait()
DispatchQueue.global().async { background.expire(); revoked.signal() }
precondition(!isFree())
release.signal()
written.wait()
revoked.wait()
precondition(isFree())
disk.finish()

// Completion fences all future turns of that extension request, including work queued before expiry.
let lifetime = SharedAccess.Lifetime()
lifetime.run {
  let extensionTurn = SharedAccess.take(url)!
  lifetime.stop()
  precondition(isFree())
  precondition((try? extensionTurn.perform { 1 }) == nil)
  extensionTurn.finish()
  precondition(SharedAccess.take(url) == nil)
}
let next = SharedAccess.Lifetime()
next.run {
  let turn = SharedAccess.take(url)!
  precondition(!isFree(), "a reused extension process can serve its next request")
  turn.finish()
}

// Contention has a deadline; a failed acquisition neither unlocks another owner's flock nor leaks its task.
precondition(flock(probe, LOCK_EX | LOCK_NB) == 0)
let ends = background.ends
precondition(SharedAccess.take(url, within: 0.02) == nil)
precondition(background.ends == ends + 1)
flock(probe, LOCK_UN)
precondition(isFree())
// An in-flight request is cancelled on expiry; its late completion cannot run protected work.
final class Hanging: URLProtocol {
  static let started = DispatchSemaphore(value: 0)
  static let stopped = DispatchSemaphore(value: 0)
  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func startLoading() { Self.started.signal() }
  override func stopLoading() { Self.stopped.signal() }
}
let configuration = URLSessionConfiguration.ephemeral
configuration.protocolClasses = [Hanging.self]
let session = URLSession(configuration: configuration)
let waiting = SharedAccess.take(url)!
let request = session.dataTask(with: URL(string: "https://example.invalid")!)
try waiting.start(request)
precondition(Hanging.started.wait(timeout: .now() + 5) == .success)
background.expire()
precondition(Hanging.stopped.wait(timeout: .now() + 5) == .success)
precondition(isFree())
precondition((try? waiting.perform { 1 }) == nil)
waiting.finish()
session.invalidateAndCancel()

// One waiting in another process goes first: a newcomer lets it (a while), and a waiter says it waits.
let waitingFile = open(url.path + ".waiting", O_RDWR | O_CREAT, 0o600)
precondition(waitingFile >= 0)
func someoneWaits() -> Bool {
  let free = flock(waitingFile, LOCK_EX | LOCK_NB) == 0
  if free { flock(waitingFile, LOCK_UN) }
  return !free
}
var began = ProcessInfo.processInfo.systemUptime
let alone = SharedAccess.take(url)!
precondition(ProcessInfo.processInfo.systemUptime - began < 0.5, "nobody waiting: taken at once")
alone.finish()
precondition(flock(waitingFile, LOCK_SH | LOCK_NB) == 0)
began = ProcessInfo.processInfo.systemUptime
let polite = SharedAccess.take(url, within: 3)!
let yielded = ProcessInfo.processInfo.systemUptime - began
precondition(yielded >= SharedAccess.yieldMost * 0.9 && yielded < 2.5, "another waiting: let first, then taken")
polite.finish()
flock(waitingFile, LOCK_UN)
precondition(flock(probe, LOCK_EX | LOCK_NB) == 0)
let gotIt = DispatchSemaphore(value: 0)
DispatchQueue.global().async {
  let waiter = SharedAccess.take(url, within: 5)!
  waiter.finish()
  gotIt.signal()
}
var announced = false
for _ in 0..<200 where !announced { usleep(10_000); announced = someoneWaits() }
precondition(announced, "a waiter says it waits")
flock(probe, LOCK_UN)
precondition(gotIt.wait(timeout: .now() + 5) == .success)
precondition(!someoneWaits(), "and stops saying so once it has the lock")
close(waitingFile)

SharedAccess.hold = { expire in expire(); return {} }
precondition(SharedAccess.take(url) == nil, "expiry while beginning a task never takes the flock")
precondition(isFree())
// A turn held long is a report of its own by the step it was at, so another build's never takes its text; a sign-in's many
// requests keep nobody waiting.
let held = SharedAccess.heldReport(budget: SharedAccess.requestBudget, requests: 5, step: "lib.rs:3354 waits for lib.rs:12")
precondition(held == .init(place: "held over 5 s at lib.rs:3354 waits for lib.rs:12", code: "many requests", expected: false))
let still = SharedAccess.heldReport(budget: SharedAccess.requestBudget, requests: 0, step: "")
precondition(still == .init(place: "held over 5 s", code: "no request", expected: false))
precondition(SharedAccess.heldReport(budget: SharedAccess.signInBudget, requests: 10, step: "lib.rs:1").expected, "a sign-in")

// A crash report says which process it was (an extension's has no frame of Yo) and in which time.
precondition(AppExits.crashed("app.justyo.ios.notify", from: Date(timeIntervalSince1970: 0), to: Date(timeIntervalSince1970: 86400))
  == "app.justyo.ios.notify, 1970-01-01T00:00:00Z to 1970-01-02T00:00:00Z")

print("Shared access: refused time, expiry, request budget, waiters first, disk fencing, request cancellation, extension reuse and contention passed")
