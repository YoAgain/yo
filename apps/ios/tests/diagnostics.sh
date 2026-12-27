#!/usr/bin/env bash
# Run the real diagnostic queue with a recording transport: opt-in, privacy, counts, retry and opt-out.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
cat > "$out/YoCore.swift" <<'SWIFT'
public enum YoError: Error {
  case Network(message: String), Refused(status: UInt16), NotOnYo, Blocked, GroupEmpty, MediaClosed, Outdated, Unconfirmed, Held, Replaced
  case Clock, Protocol(message: String), State, Save(message: String), DeviceLimit, Closed
}
SWIFT
swiftc -module-cache-path "$out/modules" -swift-version 6 -emit-library -emit-module -module-name YoCore "$out/YoCore.swift" -o "$out/libYoCore.so"
cat > "$out/main.swift" <<'SWIFT'
import Foundation
import Synchronization
import YoCore

enum Keychain { struct Failure: Error {} }
enum CountedErrors {
  static let calls = Mutex(0)
  static func record(domain: String, place: String, code: String, expected: Bool) { calls.withLock { $0 += 1 } }
}
enum AppUpdate { static let header = "ios/test" }
enum Hub {
  static let transport = Transport()
}
enum ShareBridge {
  static let group = "app.justyo.diagnostics-test"
  nonisolated(unsafe) static var container: URL? = URL(fileURLWithPath: CommandLine.arguments[1])
}
enum PushOff { static let folderName = "push-off" }
enum OwnDeviceCleanup { static let fileName = "own-device" }
enum SharedAccess { static let endedKey = "exit.inTurn" }
struct Transport {
  struct State { var online = true; var refuse = false; var bodies: [Data] = []; var installs: Set<String> = []; var calls = 0 }
  static let state = Mutex(State())
}
func newInstallId() -> String { UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased() }
// The core's help call: the install id in its header, the queued JSON as the body.
func helpDiagnostic(transport: Transport, install: String, crash: Bool, report: String) throws -> UInt16 {
  precondition(!crash && install.count == 32)
  return Transport.state.withLock {
    $0.calls += 1
    if !$0.online { return 503 }
    if $0.refuse { return 400 }
    $0.bodies.append(Data(report.utf8))
    $0.installs.insert(install)
    return 204
  }
}
func eventually(_ check: () -> Bool) {
  for _ in 0..<500 {
    if check() { return }
    usleep(10_000)
  }
  preconditionFailure("queue did not reach expected state")
}
// Expected: the update asked for, a limit. Problems: a refused signature, the hub failing, a broken TLS handshake.
precondition(Noise.status(426, method: "GET", route: "/v1/inbox", signed: true) && Noise.status(429, method: "GET", route: "/v1/inbox", signed: true))
precondition(Noise.status(502, method: "GET", route: "/v1/inbox", signed: true) && Noise.status(504, method: "PUT", route: "/v1/blobs/x", signed: true))
precondition(!Noise.status(503, method: "GET", route: "/v1/inbox", signed: true))
precondition(Noise.status(401, method: "GET", route: "/v1/inbox", signed: true))
precondition(!Noise.status(401, method: "GET", route: "/v1/inbox", signed: false))
// Inside OHTTP the same: the first 401 of a phone with a wrong clock carries the hub's time, the core signs again. One
// left after that comes as the core's error (`Refused/401` below). A request that names nobody has none to expect.
precondition(!Noise.reported(401, method: "GET", path: "/v1/storage", anonymous: false))
precondition(!Noise.reported(401, method: "GET", path: "/v1/inbox?wait=0&split=1", anonymous: false))
precondition(Noise.reported(401, method: "POST", path: "/v1/inbox/abc", anonymous: true))
precondition(!Noise.reported(404, method: "POST", path: "/v1/group-send", anonymous: true))
precondition(!Noise.reported(404, method: "POST", path: "/v1/blobs/abc?fetches=0", anonymous: false))
precondition(!Noise.reported(409, method: "POST", path: "/v1/blobs/abc?fetches=2", anonymous: false))
precondition(Noise.reported(500, method: "POST", path: "/v1/blobs/abc?fetches=2", anonymous: false))
precondition(!Noise.reported(404, method: "GET", path: "/v1/services", anonymous: true))
precondition(!Noise.reported(404, method: "GET", path: "/v1/services/ifttt.png?v=1", anonymous: true))
precondition(Noise.reported(500, method: "GET", path: "/v1/services", anonymous: true))
precondition(!Noise.reported(403, method: "POST", path: "/v1/group-send", anonymous: true))
precondition(Noise.reported(500, method: "POST", path: "/v1/group-send", anonymous: true))
precondition(Noise.reported(403, method: "GET", path: "/v1/vault", anonymous: false))
precondition(Noise.reported(503, method: "GET", path: "/v1/inbox?wait=25", anonymous: false))
// The mesh's "later" (503 with `Retry-After`: an election, a node just gone): the core tries again. A 503 without it (a
// hub that stopped) and every other failure stay problems.
precondition(!Noise.reported(503, method: "GET", path: "/v1/help", anonymous: true, later: true))
precondition(!Noise.reported(503, method: "PUT", path: "/v1/push", anonymous: false, later: true))
precondition(Noise.reported(500, method: "PUT", path: "/v1/push", anonymous: false, later: true))
precondition(!Noise.reported(200, method: "GET", path: "/v1/vault", anonymous: false))
// A "later" that stays (a node stuck, the mesh without a majority) is a problem: the same request answered so at least
// three times over five minutes, nothing else in between. An election, or one now and then, is not.
do {
  let start = ContinuousClock.now
  var laters = Laters()
  func at(_ seconds: Int, _ place: String = "PUT v1/push", later: Bool = true) -> Bool {
    laters.lasts(place, later: later, now: start + .seconds(seconds))
  }
  precondition(!at(0) && !at(5) && !at(10) && !at(299), "an election: over within minutes")
  precondition(at(300) && at(305), "five minutes on: it stays")
  precondition(!at(306, "GET v1/inbox"), "another request has its own count")
  precondition(!at(310, later: false) && !at(311) && !at(400) && !at(610), "answered once: from the start")
  precondition(at(611))
  precondition(!at(20_000) && !at(20_400), "hours apart: not one failure, and twice is not enough")
  precondition(at(20_500))
}
// As the transport counts them: a request by its route, whatever it asks for ("?wait=25", "?wait=0" are the inbox's), so
// an answer to either ends the count.
do {
  let start = ContinuousClock.now
  var laters = Laters()
  func got(_ seconds: Int, _ path: String, method: String = "GET", later: Bool = true) -> Laters.Counted? {
    laters.counted(method: method, path: path, later: later, now: start + .seconds(seconds))
  }
  let once = got(0, "/v1/inbox?wait=25&split=1")
  precondition(once?.place == "HubTransport.request GET v1/inbox" && once?.lasts == false)
  precondition(got(1, "/v1/inbox?wait=0&split=1", later: false) == nil)
  precondition(got(200, "/v1/inbox?wait=25&split=1")?.lasts == false)
  precondition(got(400, "/v1/inbox?wait=25&split=1")?.lasts == false, "answered in between")
  precondition(got(500, "/v1/inbox?wait=0&split=1")?.lasts == true, "one request, however it waits")
  // A report's own upload counts nowhere: it neither makes the help's other requests last nor ends their count.
  for second in [0, 200, 400] { precondition(got(second, "/v1/help/error", method: "POST") == nil) }
  precondition(got(410, "/v1/help/messages", method: "POST")?.lasts == false, "the first of its own")
  precondition(got(420, "/v1/help/crash", method: "POST", later: false) == nil)
  precondition(got(500, "/v1/help/messages", method: "POST")?.lasts == false)
  precondition(got(710, "/v1/help/messages", method: "POST")?.lasts == true)
}
precondition(!Noise.reported(500, method: "POST", path: "/v1/help/error", anonymous: true))
// A report's own upload answered 426 is not reported either: that report would be answered 426 as well, and so on.
precondition(Noise.ownUpload("/v1/help/error") && Noise.ownUpload("/v1/help/crash"))
precondition(!Noise.ownUpload("/v1/help/messages") && !Noise.ownUpload("/v1/inbox"))
precondition(Noise.urlError(domain: NSURLErrorDomain, code: NSURLErrorSecureConnectionFailed, badDates: false))
precondition(!Noise.urlError(domain: NSURLErrorDomain, code: NSURLErrorSecureConnectionFailed, badDates: false, refused: true))
precondition(Noise.urlError(domain: NSPOSIXErrorDomain, code: 80, badDates: false) && Noise.urlError(domain: NSURLErrorDomain, code: NSURLErrorCannotParseResponse, badDates: false))
precondition(Noise.status(404, method: "POST", route: "/v1/lookup", signed: true))
// A delivery refused for its key or a recipient taking no requests: the core sends it again identified.
precondition(Noise.status(403, method: "POST", route: "/v1/inbox/abc", signed: true))
precondition(!Noise.status(403, method: "POST", route: "/v1/inbox/ack", signed: true))
precondition(!Noise.status(403, method: "GET", route: "/v1/vault", signed: true))
precondition(!Noise.status(404, method: "GET", route: "/v1/support", signed: true))
precondition(!Noise.status(500, method: "GET", route: "/v1/inbox", signed: true))
// Cloudflare's 520 (the origin's answer empty or cut): the edge's, like 502 and 504; the hub logs its own.
precondition(Noise.status(520, method: "GET", route: "/v1/inbox?wait=0&split=1", signed: true))
precondition(Noise.status(520, method: "PUT", route: "/v1/blobs/x", signed: false))
precondition(Noise.urlError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut, badDates: false))
precondition(!Noise.urlError(domain: "other", code: NSURLErrorTimedOut, badDates: true))
precondition(Noise.fallback("network") && !Noise.fallback("decrypt") && !Noise.fallback("hubStatus/503"))
precondition(Noise.fallback("hubStatus/520") && !Noise.fallback("hubStatus/500"))
// The phone's own clock wrong: expected, as on Android; nothing else is.
precondition(Noise.fallback("clock") && !Noise.fallback("other") && !Noise.fallback("timeout"))
let defaults = UserDefaults.standard
InstallID.defaults.set(["1 Yo at lib.rs:7"], forKey: SharedAccess.endedKey)
Diagnostics.clear()
precondition(InstallID.defaults.object(forKey: SharedAccess.endedKey) == nil, "the ends in a turn stayed")
defaults.set(false, forKey: "crashReports.on")
Diagnostics.recordUnreported(YoError.Network(message: "offline"))
precondition(CountedErrors.calls.withLock { $0 } == 0)
Diagnostics.record(NSError(domain: "test", code: 1))
usleep(50_000)
precondition(Transport.state.withLock { $0.calls } == 0)
eventually { Diagnostics.pending("error").count == 1 }
defaults.set(true, forKey: "crashReports.on")
for _ in 0..<12 {
  Diagnostics.record(NSError(domain: "test", code: 17, userInfo: [NSLocalizedDescriptionKey: "PRIVATE_SENTINEL", "token": "PRIVATE_SENTINEL"]))
}
Diagnostics.recordUnreported(YoError.Refused(status: 429))
Diagnostics.recordUnreported(YoError.Refused(status: 401))
eventually { Transport.state.withLock { $0.bodies.count } == 14 }
for body in Transport.state.withLock({ $0.bodies }) {
  precondition(!String(decoding: body, as: UTF8.self).contains("PRIVATE_SENTINEL"))
  let payload = try! JSONSerialization.jsonObject(with: body) as! [String: String]
  precondition(Set(payload.keys) == Set(["app", "os", "model", "domain", "code", "place", "uuid"]))
  precondition(payload["app"] == "ios/test")
}
let last = try! JSONSerialization.jsonObject(with: Transport.state.withLock { $0.bodies.last! }) as! [String: String]
precondition(last["code"] == "Refused/401")
// Cases by name, not their NSError number ("9" was Replaced); a session's libsignal text never leaves.
precondition(Diagnostics.name(.Replaced) == "Replaced" && Diagnostics.name(.State) == "State")
precondition(Diagnostics.name(.Protocol(message: "protocol: storage version")) == "Protocol/protocol: storage version")
precondition(Diagnostics.name(.Protocol(message: "session: PRIVATE_SENTINEL.1")) == "Protocol/session")
// A save by the core's fixed words: its class and SQLite's extended code, never another text.
precondition(Diagnostics.name(.Save(message: "Io/5386")) == "Save/Io/5386")
precondition(Diagnostics.name(.Save(message: "Busy")) == "Save/Busy" && Diagnostics.name(.Save(message: "Full")) == "Save/Full")
precondition(Diagnostics.name(.Save(message: "the turn on the state ended")) == "Save/TurnEnded")
precondition(Diagnostics.name(.Save(message: "an older state")) == "Save/Stale")
precondition(Diagnostics.name(.Save(message: "Io/PRIVATE_SENTINEL")) == "Save/Io")
precondition(Diagnostics.name(.Save(message: "PRIVATE_SENTINEL")) == "Save/Other")
// AVFoundation's unknown error (-11800) wherever it comes from (camera, trimmer, export): with the error beneath it by
// domain and code, which alone names the cause; never a description. Any other error: its own code alone.
let beneath = NSError(domain: "NSOSStatusErrorDomain", code: -12746, userInfo: [NSLocalizedDescriptionKey: "PRIVATE_SENTINEL"])
precondition(Diagnostics.code(of: NSError(domain: "AVFoundationErrorDomain", code: -11800,
  userInfo: [NSUnderlyingErrorKey: beneath])) == "-11800/NSOSStatusErrorDomain -12746")
precondition(Diagnostics.code(of: NSError(domain: "AVFoundationErrorDomain", code: -11800,
  userInfo: [NSUnderlyingErrorKey: NSError(domain: "a|b\nc", code: 1)])) == "-11800/a b c 1")
precondition(Diagnostics.code(of: NSError(domain: "AVFoundationErrorDomain", code: -11800)) == "-11800")
precondition(Diagnostics.code(of: NSError(domain: "AVFoundationErrorDomain", code: -11819,
  userInfo: [NSUnderlyingErrorKey: beneath])) == "-11819")
precondition(Diagnostics.code(of: NSError(domain: "other", code: -11800, userInfo: [NSUnderlyingErrorKey: beneath])) == "-11800")
precondition(Diagnostics.code(of: YoError.Replaced) == "Replaced")
// iOS giving no time for a save is expected, counted; a database failure is a problem.
let countedBefore = CountedErrors.calls.withLock { $0 }
Diagnostics.recordUnreported(YoError.Save(message: "Busy"))
Diagnostics.recordUnreported(YoError.Save(message: "the turn on the state ended"))
// Out of a group (removed, ended, or left already): expected, counted, never a report (the count of bodies below).
let outOfGroup: YoError = .Protocol(message: "protocol: not in this group")
Diagnostics.recordUnreported(outOfGroup)
precondition(CountedErrors.calls.withLock { $0 } == countedBefore + 3)
// Replaced elsewhere is expected (signed out and shown), never a report.
Diagnostics.recordUnreported(YoError.Replaced)
// The phone's storage full (NSFileWriteOutOfSpaceError, 640): the device's state, counted, never a report.
let countedFull = CountedErrors.calls.withLock { $0 }
Diagnostics.recordUnreported(NSError(domain: NSCocoaErrorDomain, code: 640))
precondition(CountedErrors.calls.withLock { $0 } == countedFull + 1)
usleep(50_000)
precondition(Transport.state.withLock { $0.bodies.count } == 14 && Diagnostics.pending("error").isEmpty)
Transport.state.withLock { $0.online = false }
for _ in 0..<3 { Diagnostics.record(NSError(domain: "offline", code: 2)) }
eventually { Diagnostics.pending("error").count == 3 }
Transport.state.withLock { $0.online = true }
Diagnostics.flush()
eventually { Transport.state.withLock { $0.bodies.count } == 17 }
Transport.state.withLock { $0.online = false }
Diagnostics.record(NSError(domain: "discard", code: 3))
eventually { Diagnostics.pending("error").count == 1 }
defaults.set(false, forKey: "crashReports.on")
for n in 0..<510 { Diagnostics.record(NSError(domain: "bounded", code: n)) }
eventually {
  let rows = Diagnostics.pending("error")
  guard rows.count == 500,
    let first = try? JSONSerialization.jsonObject(with: Data(rows[0].utf8)) as? [String: String]
  else { return false }
  return first["code"] == "10"
}
let rows = Diagnostics.pending("error")
let first = try! JSONSerialization.jsonObject(with: Data(rows[0].utf8)) as! [String: String]
precondition(first["code"] == "10")
let ids = rows.map { (try! JSONSerialization.jsonObject(with: Data($0.utf8)) as! [String: String])["uuid"]! }
precondition(Set(ids).count == 500 && ids.allSatisfy { UUID(uuidString: $0) != nil })
Transport.state.withLock { $0.online = true }
Diagnostics.flush()
usleep(50_000)
precondition(Diagnostics.pending("error").count == 500)
let epoch = defaults.string(forKey: "diagnostics.generation")
let crash = "{\"uuid\":\"" + UUID().uuidString + "\"}"
Diagnostics.append(crash, kind: "crash", epoch: epoch)
precondition(Diagnostics.pending("error").count == 499)
precondition(Diagnostics.pending("crash") == [crash])
Diagnostics.markSent(crash, epoch: epoch)
precondition(Diagnostics.pending("crash").isEmpty)
precondition(Diagnostics.retainedCrashes().map { $0["text"]! } == [crash])
Diagnostics.flush()
precondition(Diagnostics.pending("crash").isEmpty)
Diagnostics.clear()
Diagnostics.append(crash, kind: "crash", epoch: epoch)
precondition(Diagnostics.pending("crash").isEmpty)
precondition(Diagnostics.pending("error").isEmpty)
defaults.set(["legacy"], forKey: "diagnostics.pending")
precondition(Diagnostics.pending("error") == ["legacy"])
precondition(Diagnostics.pending("error") == ["legacy"])
Diagnostics.clear()
precondition(Transport.state.withLock { $0.bodies.count } == 17)
// One install id for all of them; Send Crashes off forgets it, on again makes a new one on the next upload.
let install = Transport.state.withLock { $0.installs }
precondition(install.count == 1 && InstallID.existing == install.first)
try! Diagnostics.setReportsOn(false)
precondition(InstallID.existing == nil && !Diagnostics.reportsOn)
// What an earlier build queued (the same store; plain text from the first builds) goes out by the new id.
defaults.set(["legacy"], forKey: "diagnostics.pending")
Diagnostics.flush()
usleep(50_000)
precondition(Diagnostics.pending("error") == ["legacy"] && InstallID.existing == nil)
try! Diagnostics.setReportsOn(true)
Diagnostics.flush()
eventually { Diagnostics.pending("error").isEmpty }
// As queued: the core turns a first build's plain-text crash into JSON itself.
precondition(String(decoding: Transport.state.withLock { $0.bodies.last! }, as: UTF8.self) == "legacy")
precondition(Transport.state.withLock { $0.installs.count } == 2 && !install.contains(InstallID.existing!))
// A report the hub will never take (4xx) is done with, not kept forever at the queue's head.
Transport.state.withLock { $0.refuse = true }
let before = Transport.state.withLock { $0.calls }
Diagnostics.record(NSError(domain: "refused", code: 4))
eventually { Transport.state.withLock { $0.calls } > before && Diagnostics.pending("error").isEmpty }
Transport.state.withLock { $0.refuse = false }
Diagnostics.clear()
precondition(Transport.state.withLock { $0.bodies.count } == 18)
// A refused report is counted (a day, its last status) and told once a day in a report of its own, then forgotten.
func lastBody() -> [String: String] {
  try! JSONSerialization.jsonObject(with: Transport.state.withLock { $0.bodies.last! }) as! [String: String]
}
precondition(Dropped.counts.isEmpty, "turned off: forgotten")
Transport.state.withLock { $0.refuse = true }
let calls = Transport.state.withLock { $0.calls }
Diagnostics.record(NSError(domain: "refused", code: 5))
eventually { Transport.state.withLock { $0.calls } > calls && Diagnostics.pending("error").isEmpty }
precondition(Dropped.counts.values.map { $0 } == [[1, 400]])
Transport.state.withLock { $0.refuse = false }
Diagnostics.flush()
eventually { Transport.state.withLock { $0.bodies.count } == 19 }
let told = lastBody()
precondition(told["domain"] == "Diagnostics" && told["code"] == "dropped" && told["severity"] == nil)
precondition(told["details"]!.hasPrefix("1 on 20") && told["details"]!.hasSuffix(", last 4xx: 400"), told["details"]!)
precondition(Dropped.counts.isEmpty, "queued: forgotten")
// Once a day: drops after it wait for tomorrow's.
Transport.state.withLock { $0.refuse = true }
Diagnostics.record(NSError(domain: "refused", code: 6))
eventually { Dropped.counts.values.first?.first == 1 }
Transport.state.withLock { $0.refuse = false }
Diagnostics.record(NSError(domain: "taken", code: 7))
eventually { Transport.state.withLock { $0.bodies.count } == 20 }
precondition(lastBody()["code"] == "7" && Dropped.counts.values.first?.first == 1)
// The own report refused: forgotten, never counted (no report about itself for ever).
defaults.removeObject(forKey: "diagnostics.dropped.told")
Transport.state.withLock { $0.refuse = true }
let refusedCalls = Transport.state.withLock { $0.calls }
Diagnostics.flush()
eventually { Transport.state.withLock { $0.calls } > refusedCalls && Diagnostics.pending("error").isEmpty }
precondition(Dropped.counts.isEmpty)
Transport.state.withLock { $0.refuse = false }
// Send Crashes turned off: the counts go with it, and an own report still queued.
Transport.state.withLock { $0.refuse = true }
Diagnostics.record(NSError(domain: "refused", code: 8))
eventually { !Dropped.counts.isEmpty }
Transport.state.withLock { $0.online = false }
defaults.removeObject(forKey: "diagnostics.dropped.told")
Diagnostics.flush()
eventually { Diagnostics.pending("error").contains(where: Dropped.isOwn) }
try! Diagnostics.setReportsOn(false)
precondition(Dropped.counts.isEmpty && !Diagnostics.pending("error").contains(where: Dropped.isOwn))
Transport.state.withLock { $0.online = true }
try! Diagnostics.setReportsOn(true)
Transport.state.withLock { $0.refuse = false }
struct OldCrash: Codable { let id: UUID; let date: Date; let text: String }
let old = OldCrash(id: UUID(), date: Date(timeIntervalSince1970: 1), text: "already sent")
defaults.set(try! JSONEncoder().encode([old]), forKey: "crashReports.history")
defaults.set(["waiting"], forKey: "crashReports.pending")
precondition(Diagnostics.pending("crash") == ["waiting"])
let retained = Diagnostics.retainedCrashes()
precondition(retained.count == 2 && retained[0]["id"] == old.id.uuidString)
precondition(defaults.data(forKey: "crashReports.history") == nil)
precondition(defaults.stringArray(forKey: "crashReports.pending") == nil)
Diagnostics.markSent("waiting", epoch: defaults.string(forKey: "diagnostics.generation"))
precondition(Diagnostics.pending("crash").isEmpty && Diagnostics.retainedCrashes().count == 2)
Diagnostics.clear()
// "Off" is the person's: it outlasts a sign-out, a deleted account and preferences that are lost, in every process, until
// their own tap.
let group = InstallID.defaults, onKey = "crashReports.on"
@MainActor func lose() { for d in [defaults, group] { d.removeObject(forKey: onKey) } }
let off = ShareBridge.container!.appendingPathComponent(ReportsOff.fileName)
try! Diagnostics.setReportsOn(true)
precondition(Diagnostics.reportsOn && !FileManager.default.fileExists(atPath: off.path))
try! Diagnostics.setReportsOn(false)
lose()
precondition(!Diagnostics.reportsOn, "off, and on again by itself")
precondition(FileManager.default.fileExists(atPath: off.path), "for the other processes too")
for d in [defaults, group] { d.set(true, forKey: onKey) }
precondition(!Diagnostics.reportsOn, "whatever the preferences say")
precondition(LocalReset.stays(ReportsOff.fileName, generation: "1"), "a sign-out leaves it")
precondition(LocalReset.stays("yo-state.lock.1", generation: "1") && LocalReset.stays("push-off.lock", generation: "1"))
precondition(!LocalReset.stays("yo-state-v3", generation: "1") && !LocalReset.stays("yo-state.lock.0", generation: "1"))
// Reports held back meanwhile stay on the phone.
Diagnostics.record(NSError(domain: "held", code: 9))
eventually { Diagnostics.pending("error").count == 1 }
Diagnostics.shareReportsChoice()
precondition(Diagnostics.pending("error").count == 1)
try! Diagnostics.setReportsOn(true)
lose()
precondition(Diagnostics.reportsOn && !FileManager.default.fileExists(atPath: off.path), "their own tap")
Diagnostics.clear()
// One switched off in a build before: taken over at the start, from either copy.
for d in [defaults, group] {
  d.set(false, forKey: onKey)
  Diagnostics.shareReportsChoice()
  lose()
  precondition(!Diagnostics.reportsOn && FileManager.default.fileExists(atPath: off.path), "an earlier off")
  try! Diagnostics.setReportsOn(true)
  lose()
}
Diagnostics.shareReportsChoice()
precondition(!FileManager.default.fileExists(atPath: off.path), "never chosen: nothing to keep")
// Not written: off for this run, and the page hears why.
let place = ShareBridge.container!
ShareBridge.container = place.appendingPathComponent("a file")
try! Data().write(to: ShareBridge.container!)
var said = false
do { try Diagnostics.setReportsOn(false) } catch { said = true }
lose()
precondition(said && !Diagnostics.reportsOn, "no room for it: \(said)")
ShareBridge.container = place
Diagnostics.shareReportsChoice()
precondition(FileManager.default.fileExists(atPath: off.path), "written once there is room")
try! Diagnostics.setReportsOn(true)
InstallID.forget()
print("Diagnostics: consent, install id, every occurrence, privacy, retry, drop, drops told once a day, retention and migration passed")
SWIFT
# Only what it leaves: the wipe itself would take this computer's own folders.
{ echo 'import Foundation'; echo 'enum LocalReset {'; sed -n '/^  static func stays(/,/^  }/p' "$here/../YoApp/Sources/YoApp/App/LocalReset.swift"; echo '}'; } > "$out/reset.swift"
mkdir "$out/group"
swiftc -module-cache-path "$out/modules" -swift-version 6 -I "$out" -L "$out" -lYoCore \
  "$here/../YoApp/Sources/YoApp/Shared/Diagnostics.swift" "$out/reset.swift" "$out/main.swift" -o "$out/check"
XDG_CONFIG_HOME="$out/config" LD_LIBRARY_PATH="$out${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" "$out/check" "$out/group"
