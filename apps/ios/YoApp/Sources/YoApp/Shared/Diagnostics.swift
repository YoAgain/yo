// Opt-in diagnostics contain code metadata only. Never serialize an error's description or userInfo.
import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import YoCore

/// The one place that decides which network failures and hub answers are expected, never reported as problems: the
/// phone offline or timing out, a request cancelled, the phone's clock, the update the hub asks for (426), a limit,
/// the device replaced, a signed request's first 401 (the core signs again and retries), and answers the core takes as
/// protocol outcomes, the proxy in front of the hub with the hub away (502, 504: a deploy's restart; 520: the edge's
/// answer for an origin's reply empty or cut), a TLS handshake or
/// answer broken on the way (-1200 without a refused certificate, -1017, a socket's POSIX error: a captive portal, a bad
/// network). A problem, reported: a 401 left after that retry, the hub failing (500, 503), a certificate refused, a
/// storage failure, a message that does not decrypt.
/// Android mirrors it (CrashReports.noise).
enum Noise {
  static func status(_ status: UInt16, method: String, route: String, signed: Bool) -> Bool {
    if signed && status == 401 { return true }
    // A 410: this device was replaced, which the app shows. 426: the app asks for the update. A limit, or no room
    // now (inbox, blobs or disk): try later.
    if [410, 426, 429, 507].contains(status) { return true }
    // The proxy in front of the hub while the hub restarts (a deploy) or answers late: the core tries again. 520:
    // Cloudflare's for an origin's answer empty or cut, passing; the hub logs its own failures.
    if [502, 504, 520].contains(status) { return true }
    switch method {
    case "GET":
      // A username checked while typed, no storage yet, or no backup behind the chosen passkey or key.
      if route.hasPrefix("/v1/username/") { return status == 400 || status == 409 }
      if route == "/v1/storage" || route.hasPrefix("/v1/backup/") { return status == 404 }
      // The services' catalog of a hub from before it, or a logo not there (any more).
      if route == "/v1/services" || route.hasPrefix("/v1/services/") { return status == 404 }
      fallthrough
    case "DELETE":
      // A photo or video no longer there: the core says unavailable.
      return route.hasPrefix("/v1/blobs/") && status == 404
    case "PUT":
      // The core merges newer storage, or takes a blob stored by a try whose answer was lost as stored.
      return (route == "/v1/storage" || route.hasPrefix("/v1/blobs/")) && status == 409
    case "POST":
      // An open upload's number of fetches (Oy spec 4.3): gone already (404), or named before (409). The core also asks
      // with an id of no blob whether the hub knows such uploads: 404 is its yes.
      if route.hasPrefix("/v1/blobs/") { return status == 404 || status == 409 }
      // No such name or no commitment told: invited instead.
      if route == "/v1/lookup" || route == "/v1/group-credential" { return status == 404 }
      // A name too short or taken at sign-up: the person picks another.
      if route == "/v1/register" { return status == 400 || status == 409 }
      // The account was deleted ("Not on Yo") or its device changed (send again to the one named), or the key shown
      // is not the recipient's any more or they take no requests (403: the core sends it again identified).
      if route.hasPrefix("/v1/inbox/"), route != "/v1/inbox/ack" { return [403, 404, 409].contains(status) }
      // One message for a group (Oy spec 3.4): switched off at the hub (404: sent pairwise at once) or endorsements
      // expired (403: refreshed and sent again).
      if route == "/v1/group-send" { return status == 403 || status == 404 }
      // Removed from the group or it ended (403, 404), or another member changed it (apply to that revision).
      return route.hasPrefix("/v1/groups/") && [403, 404, 409].contains(status)
    default: return false
    }
  }

  /// Whether an answer inside OHTTP (`HubTransport.opened`) is a problem, by `status`'s rules. Who signed it is not told
  /// there: a request that does not go anonymous names the account, so its first 401 (a wrong phone clock) is expected
  /// too; one left after the core's retry is reported as the core's error (`Refused/401`). Never a report's own upload.
  /// `later`: the mesh's (`503` with `Retry-After`: an election, a node just gone), counted as expected
  /// unless it stays (`Laters`).
  static func reported(_ status: UInt16, method: String, path: String, anonymous: Bool, later: Bool = false) -> Bool {
    let route = path.split(separator: "?", maxSplits: 1).first.map(String.init) ?? path
    guard status >= 400, !ownUpload(route), !(later && status == 503) else { return false }
    return !Self.status(status, method: method, route: route, signed: !anonymous)
  }

  /// A report's own upload: whatever becomes of it is never reported, or that report would fail the same way and tell
  /// of itself for ever.
  static func ownUpload(_ route: String) -> Bool { route == "/v1/help/error" || route == "/v1/help/crash" }

  // A "bad URL" for the fixed hub address can come from a proxy or VPN. An answer that does not parse (-1017) is a
  // captive portal's or a cut connection's.
  private static let offline: Set<Int> = [
    NSURLErrorBadURL, NSURLErrorTimedOut, NSURLErrorCannotFindHost, NSURLErrorCannotConnectToHost,
    NSURLErrorNetworkConnectionLost, NSURLErrorDNSLookupFailed, NSURLErrorNotConnectedToInternet,
    NSURLErrorInternationalRoamingOff, NSURLErrorDataNotAllowed, NSURLErrorCannotParseResponse,
  ]

  /// `refused`: the hub's certificate failed its trust evaluation. Without that, a TLS failure (-1200) is the
  /// network's (a handshake cut on a bad network, seen dozens of times on one phone), not the certificate's.
  static func urlError(domain: String, code: Int, badDates: Bool, refused: Bool = false) -> Bool {
    // A socket's own failure under the request (a connection reset, 80 as the network changed).
    if domain == NSPOSIXErrorDomain { return true }
    guard domain == NSURLErrorDomain else { return false }
    if code == NSURLErrorSecureConnectionFailed { return badDates || !refused }
    return code == NSURLErrorCancelled || offline.contains(code) || badDates
  }

  static func fallback(_ code: String) -> Bool {
    ["network", "clock", "hubStatus/426", "hubStatus/429", "hubStatus/502", "hubStatus/504", "hubStatus/520"].contains(code)
  }
}

/// The hub's "later" (`503` with `Retry-After`) by request. One is expected: an election or a node just gone is over in
/// moments, and the next try is answered. One that stays is a problem (a node stuck, the mesh without a majority), and
/// nothing else would tell of it: the core hands a `503` on at the first one, so its error (`Refused/503`) says no more.
struct Laters {
  /// As long and as often the same request is answered so, without another answer in between.
  static let lasting: Duration = .seconds(300)
  static let least = 3
  /// Further apart than this they are not one failure (a request made once a day).
  static let apart: Duration = .seconds(3600)
  private var runs: [String: (first: ContinuousClock.Instant, last: ContinuousClock.Instant, count: Int)] = [:]

  struct Counted { let place: String, lasts: Bool }

  /// Takes in an answer inside OHTTP: a "later" with the place it counts at, by its route (without what follows the
  /// `?`: the inbox asked with and without waiting is one request). A report's own upload counts nowhere.
  mutating func counted(method: String, path: String, later: Bool, now: ContinuousClock.Instant = .now) -> Counted? {
    let route = path.split(separator: "?", maxSplits: 1).first.map(String.init) ?? path
    guard !Noise.ownUpload(route) else { return nil }
    let place = "HubTransport.request \(method) " + route.split(separator: "/").prefix(2).joined(separator: "/")
    let lasts = lasts(place, later: later, now: now)
    return later ? Counted(place: place, lasts: lasts) : nil
  }

  /// Takes in an answer to `place` (method and route, never an id): whether "later" has stayed too long there.
  mutating func lasts(_ place: String, later: Bool, now: ContinuousClock.Instant = .now) -> Bool {
    guard later else {
      runs[place] = nil
      return false
    }
    var run = runs[place] ?? (first: now, last: now, count: 0)
    if run.last.duration(to: now) > Self.apart { run = (first: now, last: now, count: 0) }
    run.last = now
    run.count += 1
    runs[place] = run
    return run.count >= Self.least && run.first.duration(to: now) >= Self.lasting
  }
}

enum Diagnostics {
  private struct LegacyCrash: Codable { let id: UUID; let date: Date; let text: String }

  private static let queue = DispatchQueue(label: "app.justyo.diagnostics", qos: .utility)
  private static let pendingKey = "diagnostics.reports"
  // Recursive: a write to UserDefaults can wake a SwiftUI view that reads here again on the same thread (a plain lock
  // deadlocked the app on Status, killed by the watchdog).
  private static let storage = NSRecursiveLock()
  private static let generation = "diagnostics.generation"

  // The transport handles HTTP and network diagnostics before the core retries. Keychain records at creation.
  static func recordUnreported(_ error: Error, file: String = #fileID, line: Int = #line, place: String = #function) {
    if error is Keychain.Failure { return }
    // A task cancelled (a recording or picture given up, a view gone): nothing failed.
    if error is CancellationError { return }
    // Spotlight's index unavailable or its daemon away (locked phone, low storage): updated again at the next change.
    if (error as NSError).domain == "CSIndexErrorDomain" {
      CountedErrors.record(domain: "CSIndexErrorDomain", place: "\(file):\(line) \(place)",
        code: String((error as NSError).code), expected: true)
      return
    }
    // The phone's storage full (NSFileWriteOutOfSpaceError): the device's state, no fault of the app. What could not be
    // written says so where it matters (a send not done is its banner); the database's "Full" stays a problem.
    if (error as NSError).domain == NSCocoaErrorDomain, (error as NSError).code == NSFileWriteOutOfSpaceError {
      CountedErrors.record(domain: NSCocoaErrorDomain, place: "\(file):\(line) \(place)",
        code: String(NSFileWriteOutOfSpaceError), expected: true)
      return
    }
    if let yo = error as? YoError {
      switch yo {
      // The 401 left after the core signed again and retried: a problem (Android reports it the same way).
      case .Refused(401): break
      case .Network, .Refused: return
      case .Replaced:
        // Another iPhone signed in to the account: every caller signs out and shows it; no change of the app helps.
        CountedErrors.record(domain: String(reflecting: YoError.self), place: "\(file):\(line) \(place)",
          code: "Replaced", expected: true)
        return
      case .Save(let message) where ["Busy", "TurnEnded"].contains(saveKind(message)):
        // iOS gave no background time for the database ("Busy") or took the turn back meanwhile: the receive loop's
        // save as the app left the front. Nothing was written; the step runs again in front. The database's own
        // failures ("Io/5386", "Full", "Stale", ...) stay problems.
        CountedErrors.record(domain: String(reflecting: YoError.self), place: "\(file):\(line) \(place)",
          code: name(yo), expected: true)
        return
      case .MediaClosed:
        // It waited until the upload it shares was closed: uploaded again for itself (`MediaOutbox`).
        CountedErrors.record(domain: String(reflecting: YoError.self), place: "\(file):\(line) \(place)",
          code: name(yo), expected: true)
        return
      case .NotOnYo, .Blocked, .GroupEmpty, .Clock:
        // An answer the person is shown ("Not on Yo", blocked, the group empty, the phone's date and time): about
        // them, not a fault of the app.
        CountedErrors.record(domain: String(reflecting: YoError.self), place: "\(file):\(line) \(place)",
          code: name(yo), expected: true)
        return
      case .Protocol(let message) where message.hasSuffix("not in this group"):
        // Removed from the group or it ended (the hub's 403 or 404, expected there too), or left already: the core
        // has marked it left and the list shows it so.
        CountedErrors.record(domain: String(reflecting: YoError.self), place: "\(file):\(line) \(place)",
          code: name(yo), expected: true)
        return
      default: break
      }
    }
    record(error, place: place, file: file, line: line)
  }

  static func failure<E: Error>(_ error: E, file: String = #fileID, line: Int = #line, place: String = #function) -> E {
    record(error, place: place, file: file, line: line)
    return error
  }

  /// Counted as expected, not a problem: an answer the person is shown that no change of the app makes go away (their
  /// password manager without PRF, no backup behind the passkey or key they chose).
  static func expected<E: Error>(_ error: E, file: String = #fileID, line: Int = #line, place: String = #function) -> E {
    CountedErrors.record(domain: String(reflecting: type(of: error)), place: "\(file):\(line) \(place)",
      code: String((error as NSError).code), expected: true)
    return error
  }

  // Use at optional local I/O boundaries, so a swallowed failure is still observable.
  @discardableResult
  static func attempt<T>(file: String = #fileID, line: Int = #line, place: String = #function, _ work: () throws -> T) -> T? {
    do { return try work() }
    catch {
      recordUnreported(error, file: file, line: line, place: place)
      return nil
    }
  }

  @discardableResult
  static func attempt<T>(file: String = #fileID, line: Int = #line, place: String = #function, isolation: isolated (any Actor)? = #isolation, _ work: () async throws -> T) async -> T? {
    do { return try await work() }
    catch {
      recordUnreported(error, file: file, line: line, place: place)
      return nil
    }
  }

  // One private, chronological queue for both kinds; consent controls upload only.
  private static func reports() -> [[String: String]] {
    let defaults = UserDefaults.standard
    let stored = defaults.array(forKey: pendingKey) as? [[String: String]] ?? []
    var rows = stored
    for (key, kind) in [("diagnostics.pending", "error"), ("crashReports.pending", "crash")] {
      if let old = defaults.stringArray(forKey: key) {
        rows += old.map { ["kind": kind, "text": $0] }
        defaults.removeObject(forKey: key)
      }
    }
    // Adopt the former Status history into this same retained store once.
    if let data = defaults.data(forKey: "crashReports.history"),
      let history = try? JSONDecoder().decode([LegacyCrash].self, from: data) {
      for record in history where !rows.contains(where: { $0["text"] == record.text }) {
        rows.append(["kind": "crash", "text": record.text, "id": record.id.uuidString,
          "at": String(record.date.timeIntervalSince1970), "sent": "1"])
      }
      defaults.removeObject(forKey: "crashReports.history")
    }
    rows = rows.map { row in
      var row = row
      if row["id"] == nil { row["id"] = UUID().uuidString }
      if row["at"] == nil { row["at"] = String(Date().timeIntervalSince1970) }
      return row
    }
    rows.sort { (Double($0["at"] ?? "") ?? 0) < (Double($1["at"] ?? "") ?? 0) }
    rows = Array(rows.suffix(500))
    // Written only when something changed: Status reads this in its body, and a write there (UserDefaults change,
    // @AppStorage) asked for the body again, endlessly: the app hung.
    if rows != stored { defaults.set(rows, forKey: pendingKey) }
    return rows
  }

  static func retainedCrashes() -> [[String: String]] {
    storage.withLock { reports().filter { $0["kind"] == "crash" } }
  }

  static func pending(_ kind: String) -> [String] {
    storage.withLock { reports().filter { $0["kind"] == kind && $0["sent"] != "1" }.compactMap { $0["text"] } }
  }

  static func append(_ text: String, kind: String, epoch: String?) {
    storage.withLock {
      guard UserDefaults.standard.string(forKey: generation) == epoch else { return }
      var rows = reports()
      rows.append(["kind": kind, "text": text, "id": UUID().uuidString, "at": String(Date().timeIntervalSince1970)])
      UserDefaults.standard.set(Array(rows.suffix(500)), forKey: pendingKey)
    }
  }

  static func markSent(_ text: String, epoch: String?) {
    storage.withLock {
      guard UserDefaults.standard.string(forKey: generation) == epoch else { return }
      var rows = reports()
      for i in rows.indices where rows[i]["text"] == text { rows[i]["sent"] = "1" }
      UserDefaults.standard.set(rows, forKey: pendingKey)
    }
  }

  static func clear() {
    Dropped.clear()
    storage.withLock {
      UserDefaults.standard.set(UUID().uuidString, forKey: generation)
      for key in [pendingKey, "diagnostics.pending", "crashReports.pending", "crashReports.seen", "crashReports.history"] {
        UserDefaults.standard.removeObject(forKey: key)
      }
      InstallID.defaults.removeObject(forKey: SharedAccess.endedKey)
    }
  }

  static func record(_ error: Error, place: String = #function, file: String = #fileID, line: Int = #line) {
    // Reflection's enum case name only, never its associated values (which can contain private data).
    let mirror = Mirror(reflecting: error)
    let domain = mirror.displayStyle == .enum ? String(reflecting: type(of: error)) : (error as NSError).domain
    let code = self.code(of: error)
    let tag = "\(file):\(line) \(place)"
    let epoch = UserDefaults.standard.string(forKey: generation)
    let uuid = UUID().uuidString
    queue.async {
      guard UserDefaults.standard.string(forKey: generation) == epoch else { return }
      let payload = ["uuid": uuid, "domain": domain, "code": code, "place": tag,
        "app": AppUpdate.header, "os": ProcessInfo.processInfo.operatingSystemVersionString, "model": model]
      guard let data = try? JSONSerialization.data(withJSONObject: payload), let text = String(data: data, encoding: .utf8) else { return }
      append(text, kind: "error", epoch: epoch)
      send(epoch: epoch)
    }
  }

  /// The code an error is reported by: a core error's case by name, another enum's case name, else its NSError code.
  /// AVFoundation's unknown error (-11800: a camera, a picked video, an export) names its cause only in the error
  /// beneath it: "-11800/<domain> <code>" of that one. Never a description.
  static func code(of error: Error) -> String {
    let mirror = Mirror(reflecting: error)
    if let yo = error as? YoError { return name(yo) }
    if mirror.displayStyle == .enum { return mirror.children.first?.label ?? String((error as NSError).code) }
    let error = error as NSError
    guard error.domain == "AVFoundationErrorDomain", error.code == -11800,
      let beneath = error.userInfo[NSUnderlyingErrorKey] as? NSError
    else { return String(error.code) }
    let domain = String(beneath.domain.map { $0 == "|" || $0.isNewline ? " " : $0 }.prefix(80))
    return "\(error.code)/\(domain) \(beneath.code)"
  }

  /// A core error's case by name, never a number (a case without values had only its NSError code). Protocol carries
  /// its reason: the core's fixed texts; a session's libsignal text (which can name an address) only as "session".
  static func name(_ error: YoError) -> String {
    switch error {
    case .Network: "Network"
    case .Refused(let status): "Refused/\(status)"
    case .Clock: "Clock"
    case .NotOnYo: "NotOnYo"
    case .Blocked: "Blocked"
    case .GroupEmpty: "GroupEmpty"
    case .MediaClosed: "MediaClosed"
    case .Outdated: "Outdated"
    case .Unconfirmed: "Unconfirmed"
    case .Held: "Held"
    case .Replaced: "Replaced"
    case .DeviceLimit: "DeviceLimit"
    case .Protocol(let message):
      "Protocol/" + (message.hasPrefix("session") ? "session" : String(message.prefix(60)))
    case .State: "State"
    case .Closed: "Closed"
    case .Save(let message): "Save/" + saveKind(message)
    }
  }

  /// A save's failure by the core's fixed words only (statedb: its class, SQLite's extended code for an I/O or other
  /// failure, "Io/5386"), never another text.
  static func saveKind(_ message: String) -> String {
    if message == "the turn on the state ended" { return "TurnEnded" }  // statedb::TURN_ENDED
    if message == "an older state" { return "Stale" }  // statedb::STALE
    let parts = message.split(separator: "/", maxSplits: 1)
    let classes = ["Busy", "Full", "Io", "InvalidDatabase", "Constraint", "UnsupportedVersion", "Sqlite"]
    guard let first = parts.first, classes.contains(String(first)) else { return "Other" }
    guard parts.count == 2 else { return String(first) }
    return Int(parts[1]).map { "\(first)/\($0)" } ?? String(first)
  }

  /// The hardware model: "iPhone17,1".
  static var model: String {
    var machine = utsname()
    uname(&machine)
    return withUnsafeBytes(of: machine.machine) { bytes in
      String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
    }
  }

  /// Anonymous crash and error reports: on unless switched off (Status › Send Crashes); one setting for both senders.
  /// Off by its file (`ReportsOff`), whatever the preferences say. Of these the app's own choice first; the extensions read
  /// the copy in the App Group.
  static var reportsOn: Bool {
    !ReportsOff.there && UserDefaults.standard.object(forKey: onKey) as? Bool ?? InstallID.defaults.object(forKey: onKey) as? Bool ?? true
  }
  private static let onKey = "crashReports.on"

  /// Off forgets the install id (the next help or report on makes a new one) and keeps reports on the phone. Throws if
  /// "off" could not be written (off for this run all the same) or not be removed (off still). `room`: what has room for
  /// its write on a full phone.
  static func setReportsOn(_ on: Bool, room: (() throws -> Void) throws -> Void = { try $0() }) throws {
    if on { try ReportsOff.remove() }
    let kept = Result { if !on { try ReportsOff.keep(room) } }
    UserDefaults.standard.set(on, forKey: onKey)
    InstallID.defaults.set(on, forKey: onKey)
    if !on {
      InstallID.forget()
      Dropped.clear()
      // The own report of dropped ones goes with the counts; the others stay on the phone.
      storage.withLock {
        let rows = reports()
        let kept = rows.filter { $0["sent"] == "1" || !Dropped.isOwn($0["text"] ?? "") }
        if kept != rows { UserDefaults.standard.set(kept, forKey: pendingKey) }
      }
    }
    try kept.get()
  }

  /// The extensions learn a choice made before they read the App Group's copy; an "off" without its file (of a build
  /// before, or there was no room) gets it.
  static func shareReportsChoice() {
    if !reportsOn { try? ReportsOff.keep() }
    guard let on = UserDefaults.standard.object(forKey: onKey) as? Bool,
      InstallID.defaults.object(forKey: onKey) as? Bool != on else { return }
    InstallID.defaults.set(on, forKey: onKey)
  }

  /// One queued report (its JSON, as any earlier build queued it) to the hub by the install id: true when done with it
  /// (taken, or refused for good: a 4xx but 426 and 429), false to keep it for later (no answer, 426, 429, 5xx).
  static func upload(_ text: String, crash: Bool) -> Bool {
    // Plain text from the first builds the core sends as the same report in JSON.
    guard
      let status = try? helpDiagnostic(transport: Hub.transport, install: InstallID.current, crash: crash, report: text)
    else { return false }
    if status == 204 { return true }
    let refused = (400..<500).contains(status) && status != 426 && status != 429
    // Counted for the day's own report (`Dropped`); never that report itself (it would tell of itself for ever), nor
    // once reports were turned off meanwhile.
    if refused, reportsOn, !Dropped.isOwn(text) { Dropped.add(status) }
    return refused
  }

  static func flush() {
    let epoch = UserDefaults.standard.string(forKey: generation)
    queue.async { send(epoch: epoch) }
  }

  private static func send(epoch: String?) {
    // The reports dropped before, told in one of their own once a day, through this queue (its retries).
    if reportsOn, UserDefaults.standard.string(forKey: generation) == epoch, let told = Dropped.take() {
      let payload = ["uuid": UUID().uuidString, "domain": Dropped.domain, "code": Dropped.code, "place": "Diagnostics.upload",
        "details": told, "app": AppUpdate.header, "os": ProcessInfo.processInfo.operatingSystemVersionString, "model": model]
      if let data = try? JSONSerialization.data(withJSONObject: payload), let text = String(data: data, encoding: .utf8) {
        append(text, kind: "error", epoch: epoch)
      }
    }
    while let text = pending("error").first {
      guard reportsOn,
        UserDefaults.standard.string(forKey: generation) == epoch else { return }
      guard upload(text, crash: false) else {
        queue.asyncAfter(deadline: .now() + 30) { send(epoch: epoch) }
        return
      }
      markSent(text, epoch: epoch)
    }
  }
}

/// "Send Crashes" switched off, as a small file of its own in the App Group: there is off, for the app and its extensions.
/// Not only in the preferences: a sign-out clears those, and on a full phone they may be lost, which is on again. Only the
/// person's own tap removes it (`LocalReset` leaves it).
enum ReportsOff {
  static let fileName = "reports-off"
  private static let lock = NSLock()
  /// Off in this process, whether it could be written or not.
  nonisolated(unsafe) private static var thisRun = false
  /// Yo Dev without the group keeps its own.
  private static var file: URL {
    (ShareBridge.container ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0])
      .appendingPathComponent(fileName)
  }
  private static var written: Bool { FileManager.default.fileExists(atPath: file.path) }

  static var there: Bool { lock.withLock { thisRun } || written }

  static func keep(_ room: (() throws -> Void) throws -> Void = { try $0() }) throws {
    lock.withLock { thisRun = true }
    guard !written else { return }
    try room {
      try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
      try Data().write(to: file)
    }
  }

  static func remove() throws {
    if written { try FileManager.default.removeItem(at: file) }
    lock.withLock { thisRun = false }
  }
}

/// Reports the hub refused for good (a 4xx but 426 and 429), dropped from the queue: counted a day (UTC) with the last
/// status, and told once a day in a report of their own ("Diagnostics"/"dropped": "N on DAY, last 4xx: X"), so a
/// refusal never hides; forgotten once that report is queued. A week at most; gone when reports are turned off.
/// Android mirrors it (`CrashReports.Dropped`).
enum Dropped {
  static let domain = "Diagnostics"
  static let code = "dropped"
  private static let key = "diagnostics.dropped"
  /// The day the last own report was queued.
  private static let toldKey = "diagnostics.dropped.told"
  private static let lock = NSLock()
  private static let days = 7

  private static func day(_ date: Date) -> String {
    let format = ISO8601DateFormatter()
    format.formatOptions = [.withFullDate]
    return format.string(from: date)
  }
  private static var today: String { day(Date()) }
  /// The oldest day still kept: a week by age, today included.
  private static var oldest: String { day(Date().addingTimeInterval(-Double(days - 1) * 86_400)) }

  /// `[day: [count, last status]]`, the last week's.
  static var counts: [String: [Int]] {
    lock.withLock { stored }
  }
  private static var stored: [String: [Int]] {
    get { (UserDefaults.standard.dictionary(forKey: key) as? [String: [Int]] ?? [:]).filter { $0.key >= oldest && $0.value.count == 2 } }
    set { UserDefaults.standard.set(newValue.isEmpty ? nil : newValue, forKey: key) }
  }

  static func add(_ status: UInt16) {
    // On the phone's log too: never only a count.
    NSLog("Yo diagnostics: a report dropped, the hub answered %d", Int(status))
    lock.withLock {
      var days = stored
      days[today] = [(days[today]?.first ?? 0) + 1, Int(status)]
      stored = days
    }
  }

  /// The own report's details, at most once a day and only with drops counted: "N on DAY, last 4xx: X; …". The
  /// counts are forgotten with it.
  static func take() -> String? {
    lock.withLock {
      let days = stored
      guard !days.isEmpty, UserDefaults.standard.string(forKey: toldKey) != today else { return nil }
      stored = [:]
      UserDefaults.standard.set(today, forKey: toldKey)
      return days.sorted { $0.key < $1.key }.map { "\($0.value[0]) on \($0.key), last 4xx: \($0.value[1])" }
        .joined(separator: "; ")
    }
  }

  /// Whether a queued report is the own one.
  static func isOwn(_ text: String) -> Bool {
    guard let fields = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else { return false }
    return fields["domain"] as? String == domain && fields["code"] as? String == code
  }

  static func clear() {
    lock.withLock {
      stored = [:]
      UserDefaults.standard.removeObject(forKey: toldKey)
    }
  }
}

/// The random install id help goes by (support thread, reports, crash and error reports; spec 4): made on first use,
/// kept on this phone alone in the App Group (the app and its extensions), never sent with the account or put in its
/// storage. Send Crashes off forgets it.
enum InstallID {
  private static let key = "help.install"
  private static let lock = NSLock()
  /// The App Group's defaults; Yo Dev without the group keeps its own.
  static var defaults: UserDefaults { UserDefaults(suiteName: ShareBridge.group) ?? .standard }

  /// The id, made now if there is none.
  static var current: String {
    lock.withLock {
      if let id = defaults.string(forKey: key) { return id }
      let id = newInstallId()
      defaults.set(id, forKey: key)
      return id
    }
  }

  /// The id if there is one: reading a thread never makes one.
  static var existing: String? { lock.withLock { defaults.string(forKey: key) } }

  static func forget() { lock.withLock { defaults.removeObject(forKey: key) } }
}
