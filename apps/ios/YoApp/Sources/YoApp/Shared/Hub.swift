// The hub through the Rust core (spec 4): which hub, HTTP for the core, the state file and its key. Every core call
// blocks (the core does one at a time): `Hub.run` takes it off the main actor.
import CryptoKit
import Foundation
import Observation
import os
import QuartzCore
import Security
import Synchronization
import YoCore

enum Hub {
  static let live = URL(string: "https://hub.justyo.app")!
  static let dev = URL(string: "https://dev.justyo.app")!

  /// "Yo Dev" (and its extensions) talks to the dev hub, "Yo" to the live one: two apps side by side.
  static let isDevApp = Bundle.main.bundleIdentifier?.split(separator: ".").contains("dev") == true

  /// Accounts are kept under its name (SyncedAccount).
  static var home: URL { isDevApp ? dev : live }
  /// Yo Dev only: YO_HUB lets dev/sim take the hub away while the accounts stay the dev hub's.
  static var url: URL {
    guard isDevApp, let other = ProcessInfo.processInfo.environment["YO_HUB"].flatMap(URL.init(string:)) else {
      return home
    }
    return other
  }
  static var transport: HubTransport { HubTransport(base: url) }

  /// Sender-certificate trust roots (spec 4.1): in use and an offline spare, then those of the service seed and its
  /// spare, for the hub's change to a server certificate from the seed. A hub with none fails closed: no sealed
  /// Yo opens and every Yo goes identified.
  static let trustRoots: [String: [String]] = [
    "hub.justyo.app": [
      "yj7lt_zG5IrePgCcIsK7gQoVqFDsmOBfUvO4NyK1GF0",  // live: the root in use
      "mJjpj2WXfUy95PRcuA4tl9b_gZxJzRZhyGFq9iVglHU",  // live: the spare, kept offline
      "3HgYx_QG93vH7s0dffekiDtUJklV1p2OLc8fJJUtjU8",  // live: from the service seed
      "PDd2kPaQ6tFNeL6SjMIrdOFrXIRr5a6aGnAD4pF8mgc",  // live: from the spare seed
    ],
    "dev.justyo.app": [
      "kKVskVCuVwESdvLeYWAEVAQmT9mdwvkQ2uhOlnxXO3Q",  // dev: the root in use
      "Fj-t9EAOsTDPSHPT1Y39FdbcIvl2I7aEEdqlcRAQc0c",  // dev: the spare, kept offline
      "9YVoNTbrmBmKdRfmALnZkjI9_JUuJ3qJjTnRpy6z5zE",  // dev: from the service seed (no spare seed)
    ],
  ]

  /// zkgroup public params (spec 3.4). A hub with none fails closed: no groups.
  static let zkParams: [String: String] = [
    // live (`oy zk public`)
    "hub.justyo.app":
      "ALb95DB0Ug3_2sTqjQrBkwhU80zTvUUOepEXF_UIP94kpNslgM89eclAFgszuPloThXdfYihyreYIu_4EH7R8yoOGMKgWiIwxjUcjjuX-n664-nDWet72Epx7NRonkZpBtCTv5Wdy6KVNrRwyb6gS5K3kkOLza9T2wx-jUUri-Q4auRulgrLoJ5WTldL5x2HIXeLvv2lQHjEfvbKUKl3dm-A92r8aHYBP2nsoAykAJ5U4oWvsDRGTnLdtMy-CIM4O5TuZLI7NB6mLOUSsCJKU4cZgz0LsglhzS6V9Jsa64kZzoIsqOIqJm9a-zsRCo7zkWTDRK1C5M77AtPil6OdejogIsru0LXoD74GYO0OjY8XEMPrxcRdqrcVUb1mhFxIGwJxGkaEx9Z-a0q4Oti8mO11d0R1OrTBrM8R_SAuo_FnlKRAkyHrya3EsJGeUenYsNgeYkGV8Dw2QZdKTJZKQHPQHnl1HuT0XJU8QzsXMTFMymujijlIPgF3-5X0TKqPE86rDH2fzXcmfo2nsckJ560DRW8VA2jV3wcKPa3i_hFqJklg7iqMm9Zi-s0dkLxgY6GK69MspMf5imJ7eVYLzlIY2Dr9AxIDIytElgpXsugufEtCC4gBn2N2dpfC6qiQKOpZ7_TL3wmFiFayGsplxPz4alSfEPvfEceIU0x7ZzxlfPsBh48ne0GtldAyg4v8t0C2Pmz5qZSVqQSfbhu_AS3O2gVOeRf1E0wqBkfuz97PPbX0R_MpUD9FmAFC2DTnTkS4kU-ygDsFRDe8bRTTHoXNfn9Caby2jlp5ZQKSfipR_HmLO5mG8PwyxzP5EQ0PVcBIozgHanfhgSUku_cXiDFOxLZfbhALRp3yWAYnG5myHGnLJhzld8RJtIxsJ0QnAA",
    // dev
    "dev.justyo.app":
      "AABte-FyyNG7G0rm_Swi9dLOf6khh32C0-TmfHELCW5J4k4m_beuhn-LDZ6GFT19xzzza_-DQfEKUPdsKy99Knl4FgkgVTu8j8yZP5JoagLdul10PyCTaUcx649Z-JJuUWidD_T_ZYOgvSS61z9QixJQB6LAB_k0AYFY563qzWItEncY_vD68l2OUM1aTDNuXO6QeT0MgeRwrlsqLhF10C2SMQJotdkaEOGAMdr4E261qG0CNuVEua6ojEXs7BXCOpTIPvZhkxQf6N2-WWXVXyrm65kQSDkE32SYFSTxhP9dNNdVop_SDJE24rMYPJy1SH5DD1gs7Y67w0RNQIooUHmaUn3WlOjHXFMgwHpDDMGlDuMqgEMkz1D-ArhgAoYsXG6LduuWJgSRWi3KED6jZRm2QCUpd_LIkZKR2vmQp_Y68IvRf_myayJE33VuqTbfT0jp9KBeiJuIOdqubZBWb2vG_jI0ihgyFRJPTrFtpW0iv1tpngyN0m7_V3I-jUlzIGQSJRJDvDvlEvKPMDeA9Sc2Nh5tRY3JiMTqcFwCVMsbCujL_mhC4VBfXUFy-urGdLiqdTBZF53mInuT_yR8VFoSPLeTi7mHnRSlACAnh_GFnE80FlbXVEbW8EdMXzwycwLy3GajU4z0wOLmeI58jYlwZw8A-dNcB2CHG4zBwpkTiD2ZHZcdAL4kSljBUqE2Tml9cfKtGzqcvH7zrxOhjCL6Sn9IyV36TVf6lKf-oRjDHsPHP9pSp3apVZfG1dEdRQr2UEvHRHla3C8jQrte8e02zrqQwG0KxsUTueOVgiVsWtaUV3YohIHtxbSUOljwoaA-iRmPQsvUHgcpL2UoOghIMYvKSbwRIde_-NYhyQVSCBpcgz5bhRbHcc-uS_j7Qg",
  ]

  /// Right after a client is made.
  static func pin(_ client: YoClient) {
    guard let host = url.host() else { return }
    let roots = (trustRoots[host] ?? []).compactMap { Data(base64URL: $0) }.filter { $0.count == 32 }
    if roots.isEmpty {
      print("Yo: no trust root pinned for \(host): sealed Yos do not open, Yos go identified (Hub.trustRoots)")
    }
    Diagnostics.attempt({ try client.setTrustRoots(keys: roots) })
    if let params = zkParams[host].flatMap({ Data(base64URL: $0) }), !params.isEmpty {
      Diagnostics.attempt({ try client.setZkParams(params: params) })
    } else {
      print("Yo: no group params pinned for \(host): no groups (Hub.zkParams)")
    }
  }

  /// A blocking core call on a core thread (CoreThreads): blocked on Swift's few shared threads, a burst of calls would
  /// stall everything else async (the inbox's long wait too).
  static func run<T: Sendable>(reportErrors: Bool = true, file: String = #fileID, line: Int = #line, place: String = #function, _ work: @escaping @Sendable () throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { done in
      CoreThreads.start {
        do { done.resume(returning: try work()) }
        catch {
          if reportErrors {
            let report: @Sendable () -> Void = { Diagnostics.recordUnreported(error, file: file, line: line, place: place) }
            // A client closed under the app (its state another device's or account's now): the account store opens
            // it again first, and reports it only if that fails (`AccountStore.reopenClosed`).
            if case YoError.Closed = error, let closed = onClosed { closed(report) } else { report() }
          }
          done.resume(throwing: error)
        }
      }
    }
  }

  /// Installed by the account store (the app; extensions have none): what a `Closed` from `run` does before it is
  /// reported, given the report to make if the client could not be opened again.
  nonisolated(unsafe) static var onClosed: (@Sendable (_ report: @escaping @Sendable () -> Void) -> Void)?


  /// The user id's 32 hex digits as 16 bytes (a passkey's user handle, the backup's id, spec 2.4).
  static func bytes(_ id: String) -> Data? {
    let digits = Array(id.utf8)
    guard digits.count == 32 else { return nil }
    var bytes = Data()
    for i in stride(from: 0, to: 32, by: 2) {
      guard let byte = UInt8(String(decoding: digits[i..<i + 2], as: UTF8.self), radix: 16) else { return nil }
      bytes.append(byte)
    }
    return bytes
  }
}

/// The `Yo-App` header (spec 4.1), and whether the hub said this build is too old (426).
@MainActor @Observable
final class AppUpdate {
  static let shared = AppUpdate()
  private(set) var needed = false

  /// "ios/202611140619": the build as crash reports name it.
  nonisolated static let header = "ios/" + (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0")
  /// What goes on the wire (OyIP 4.1, YoIP 4.1): the app `yo`, the header and, for a release, its version
  /// ("yo/ios/202611241344 1.0.0-RC36"). CI writes YoVersion from the release tag into the app's Info.plist; an
  /// extension reads its app's. Builds of main have none.
  nonisolated static let wire: String = {
    let app = Bundle.main.bundleURL.pathExtension == "appex"
      ? Bundle(url: Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent()) : Bundle.main
    let named = "yo/" + header
    guard let version = app?.object(forInfoDictionaryKey: "YoVersion") as? String, !version.isEmpty else { return named }
    return named + " " + version
  }()

  nonisolated static func tooOld() {
    Task { @MainActor in shared.needed = true }
  }

  /// The hub is asked again (`HubTransport.reconnect`): the update screen goes until another 426.
  func cleared() { needed = false }
}

/// The app's trail of its way to the hub for a stuck "Offline" report (StuckOffline, OfflineTrail): set by the app, nil
/// in the extensions. Routes without ids, statuses and error classes only.
enum HubTrail {
  nonisolated(unsafe) static var note: (@Sendable (String) -> Void)?
  /// A request starts (method, path: the trail keeps the route without ids, kind): its token for `ended`.
  nonisolated(unsafe) static var started: (@Sendable (String, String, String) -> Int)?
  nonisolated(unsafe) static var ended: (@Sendable (Int, String) -> Void)?
}

/// A transport one request of which can be given less time than its own.
protocol TimedTransport: HttpTransport {
  /// `limit`: seconds until it ends as lost, whatever it waits for.
  func request(method: String, path: String, headers: [Header], body: Data, limit: TimeInterval?) -> HttpResult
}

/// Blocking HTTP for the core (which runs off the main actor, `Hub.run`).
final class HubTransport: TimedTransport {
  /// After a 426 nothing more is sent by this process; retry loops stop on `unsupported`.
  private static let tooOld = Atomic<Bool>(false)
  /// The hub answered a request (the app ends its "No Connection" banner, `Problems`); nil in the extensions.
  nonisolated(unsafe) static var answered: (@Sendable () -> Void)?

  static var unsupported: Bool { tooOld.load(ordering: .relaxed) }
  /// How the last request to a YoIP route went (Status's Privacy Relay): 0 none yet, 1 inside OHTTP, 2 direct.
  private static let relay = Atomic<UInt8>(0)
  /// The last YoIP request went inside OHTTP (spec 4.1); nil before any.
  static var viaOhttp: Bool? {
    switch relay.load(ordering: .relaxed) {
    case 1: true
    case 2: false
    default: nil
    }
  }
  /// TLS refused the hub's certificate for its dates: the phone's clock is off (the core's `clock:`, "Check Your
  /// Phone's Date & Time").
  /// The TLS failure carries the hub's certificate and it fails its trust evaluation (another certificate in the way:
  /// a proxy or a wrong one). Without a trust the handshake broke before one came: the network's.
  static func certificateRefused(_ error: NSError) -> Bool { refusal(error) != nil }

  /// Why the hub's certificate failed its trust evaluation (TLSRefusal: a foreign root, another name, other); nil
  /// when it did not, or no trust came (the handshake broke before one: the network's).
  static func refusal(_ error: NSError) -> TLSRefusal? {
    guard error.domain == NSURLErrorDomain,
      let value = error.userInfo[NSURLErrorFailingURLPeerTrustErrorKey],
      CFGetTypeID(value as CFTypeRef) == SecTrustGetTypeID()
    else { return nil }
    var failure: CFError?
    guard !SecTrustEvaluateWithError(value as! SecTrust, &failure) else { return nil }
    return TLSRefusal(trustCode: failure.map { Int(CFErrorGetCode($0)) })
  }

  static func badDates(_ error: NSError) -> Bool {
    guard error.domain == NSURLErrorDomain else { return false }
    if error.code == NSURLErrorServerCertificateHasBadDate || error.code == NSURLErrorServerCertificateNotYetValid {
      return true
    }
    // Under App Transport Security iOS says only "TLS failed" (-1200, seen for an expired certificate in iOS 26):
    // the dates are in the trust's own verdict, which the error carries.
    guard error.code == NSURLErrorSecureConnectionFailed || error.code == NSURLErrorServerCertificateUntrusted,
      let value = error.userInfo[NSURLErrorFailingURLPeerTrustErrorKey],
      CFGetTypeID(value as CFTypeRef) == SecTrustGetTypeID()
    else { return false }
    var failure: CFError?
    guard !SecTrustEvaluateWithError(value as! SecTrust, &failure), let failure else { return false }
    let code = CFErrorGetCode(failure)
    return code == CFIndex(errSecCertificateExpired) || code == CFIndex(errSecCertificateNotValidYet)
  }

  let base: URL
  /// The inbox waits up to a minute; the notification extension has 30 s in all.
  let timeout: TimeInterval

  /// The notification service's alone: its requests after the inbox's answer end in time.
  private let followUps: FollowUps?

  init(base: URL, timeout: TimeInterval = 70, followUps: FollowUps? = nil) {
    self.base = base
    self.followUps = followUps
    self.timeout = timeout
    // Oblivious HTTP to the hub's pinned key (spec 4.1); Yo Dev goes direct with YO_DIRECT=1 (a hub before Oy v0.8.0). The app
    // names itself inside the wrapping too: the hub takes that one first.
    useApp(wire: AppUpdate.wire)
    useHub(url: base.absoluteString, direct: Hub.isDevApp && ProcessInfo.processInfo.environment["YO_DIRECT"] == "1")
    // The nearest node's relay host, kept across launches in the group's container (the extensions share it).
    let folder = ShareBridge.container ?? URL.applicationSupportDirectory
    useRelayStore(path: folder.appending(path: "oy-relay").path(percentEncoded: false))
    // The network (the hub's host, as the pins) and the app an account identity is bound to (Oy spec 2.6); a vault
    // the hub no longer has is made again only by Yo Dev away from the live hub (a test network), never by the
    // store app.
    let host = base.host()?.lowercased()
    if let host { try? setVaultScope(network: host, app: "yo") }
    allowVaultRemake(allowed: Hub.isDevApp && host != nil && host != Hub.live.host()?.lowercased())
  }

  /// The status inside a wrapped request's answer (outside it is 200): this build too old, the hub's errors.
  func opened(method: String, path: String, status: UInt16) {
    let sends = OuterSends.take("\(method) \(path)")
    let route = path.split(separator: "?", maxSplits: 1).first.map(String.init) ?? path
    guard route != "/v1/attest", route != "/v1/attest/challenge" else { return }
    if status == 426 {
      Self.tooOld.store(true, ordering: .relaxed)
      AppUpdate.tooOld()
      if !Noise.ownUpload(route) {
        Diagnostics.record(NSError(domain: "HTTP", code: 426), place: "HubTransport.opened \(method) \(route)")
      }
    }
    let place = "HubTransport.request \(method) " + path.split(separator: "/").prefix(2).joined(separator: "/")
    let later = openedLater()
    let counted = Self.laters.withLock { $0.counted(method: method, path: path, later: later) }
    if Noise.reported(status, method: method, path: path, anonymous: anonymousRequest(method: method, path: path),
      later: later) {
      // With what became of each of its sends (a replay or not).
      if status == 400 {
        CountedErrors.record(domain: "HTTP", place: place, code: "400", details: sends)
        return
      }
      Diagnostics.record(NSError(domain: "HTTP", code: Int(status)), place: place)
    } else if let counted {
      // One that stays is a problem, one report a day (`Laters`).
      CountedErrors.record(domain: "HTTP", place: counted.place, code: counted.lasts ? "503 lasting" : "503 later",
        expected: !counted.lasts)
    }
  }

  private static let laters = Mutex(Laters())

  /// Signed and anonymous requests never share a connection, cookies, cache or credentials (spec 1).
  /// The two lines' sessions, replaced by `reconnect`: a session from before a suspension (or another network) may
  /// keep connections that are dead without saying so; new sessions start from nothing.
  private static let sessions = HubSessions { plain() }

  /// The inbox's waits under way; cut off by `reconnect`.
  private static let polls = Mutex<[URLSessionTask]>([])
  /// Its looks without waiting; cut off by `renewed`.
  private static let looks = Mutex<[URLSessionTask]>([])
  private static let probe = HubProbe(sessions) { response in
    if case .failed = said(response) { false } else { true }
  }
  /// The app is in front (never set in an extension): only there a silent nearest node is looked for.
  static let front = Atomic(false)
  /// Requests that left the phone, a byte of them at least, and were never answered, or with a 5xx, which a server in
  /// between may say: whether the hub has what they brought nobody knows. Not an upload's, nor the inbox's long wait.
  static var lost: Int { unanswered.load(ordering: .acquiring) }
  private static let unanswered = Atomic(0)
  private static let nodes = SilentNodes(there: there)
  private static let uploads = StuckUploads(there: there)
  /// Whether the hub's shared name answers on a connection nobody had before.
  @Sendable private static func there() async -> Bool {
    guard front.load(ordering: .relaxed) else { return false }
    var request = URLRequest(url: Hub.url, timeoutInterval: 5)
    request.httpMethod = "HEAD"
    let started = ContinuousClock.now
    guard let http = try? await sessions.freshData(for: request).1 as? HTTPURLResponse,
      HubAnswer.of(status: UInt16(clamping: http.statusCode), retryAfter: false) == .reached,
      front.load(ordering: .relaxed) else { return false }
    // First: what ends now says nothing about the hub.
    Availability.reached(started: started)
    HubTrail.note?("silent, and the hub answers")
    return true
  }
  /// What may be asked twice and is answered at once: a delivery (it keeps its number), a lookup, a plain read.
  private static func due(_ method: String, _ path: String, look: Bool) -> Bool {
    switch method {
    case "POST": path.hasPrefix("/v1/inbox/") || path == "/v1/group-send" || path == "/v1/lookup"
    case "GET": look || ["/v1/devices", "/v1/storage", "/v1/vault", "/v1/username/"].contains { path.hasPrefix($0) }
    default: false
    }
  }
  /// New sessions after the probe found the ones of before silent: the inbox asks anew (the app).
  nonisolated(unsafe) static var renewed: (@Sendable () -> Void)?

  /// Back in front or on another network: the connections from before (often dead after a suspension, where a request
  /// would hang until its timeout) are not used again, and the inbox's wait from before is cut off to be asked anew.
  static func reconnect() {
    // A 426 holds until here: asked again in front or on another network (a real one comes back at once).
    if tooOld.exchange(false, ordering: .relaxed) {
      Task { @MainActor in AppUpdate.shared.cleared() }
    }
    let generation = sessions.replace()
    dropPolls()
    HubTrail.note?("reconnect: sessions \(generation)")
  }

  /// Nothing came for a sign-up (`SignUpLine`): what starts after this goes on new sessions.
  static func renew() {
    if sessions.renew(from: sessions.generation) { HubTrail.note?("connections replaced: sign-up") }
  }

  /// Out of front: the inbox's wait is cut off, not carried open into the suspension.
  static func dropPolls() {
    for task in polls.withLock({ polls in defer { polls.removeAll() }; return polls }) { task.cancel() }
  }

  /// A public, account-free request primes the same pool used by sealed deliveries. It also says whether the hub can be
  /// reached (`Availability`): "Offline" goes as soon as the hub answers, whatever else waits meanwhile. Silent for 5 s, or
  /// after a failure for 1 s, a fresh connection is asked too; that one failing never says "Offline" (`HubProbe`).
  static func warmAnonymous() async {
    var request = URLRequest(url: Hub.url, timeoutInterval: 10)
    request.httpMethod = "HEAD"
    let failed = await MainActor.run { Availability.shared.remote }
    guard await probe.ask(request, fresh: HubProbe.fresh(failed: failed), told: { told($0, started: $1) }) else { return }
    // Only the inbox's own requests end: a Yo or a photo on its way goes on where it is.
    dropPolls()
    for task in looks.withLock({ looks in defer { looks.removeAll() }; return looks }) { task.cancel() }
    HubTrail.note?("silent connections: sessions \(sessions.generation)")
    renewed?()
  }

  private static func told(_ answer: HubProbe.Answer, started: ContinuousClock.Instant) {
    switch answer {
    case .success(let response):
      switch said(response) {
      case .reached, .later: Availability.reached(started: started)
      case .failed(let hub): Availability.network(true, clock: false, started: started, hub: hub)
      }
    case .failure(let error):
      // Cut off by `reconnect` or the phase's end (cancelled): says nothing about the hub.
      guard (error as? URLError)?.code != .cancelled else { return }
      Availability.network(true, clock: badDates(error as NSError), started: started)
    }
  }

  /// The mesh's "later" (`request`) and a refusal such as 507 are answers too (HubAnswer).
  private static func said(_ response: URLResponse) -> HubAnswer {
    let http = response as? HTTPURLResponse
    return HubAnswer.of(status: UInt16(clamping: http?.statusCode ?? 0),
      retryAfter: http?.value(forHTTPHeaderField: "Retry-After") != nil)
  }

  /// An account-free request of the app's own (the hub's `.well-known` files) on the anonymous line's warm
  /// connection, never a session of its own.
  static func publicData(for request: URLRequest) async throws -> (Data, URLResponse) {
    try await sessions.anonymousData(for: request)
  }

  /// One session per line for the process: its HTTP/2 connection stays open between requests (no new TCP+TLS for the
  /// next Yo); `reconnect` drops it after a suspension or a network change.
  private static func plain() -> URLSessionConfiguration {
    let config = URLSessionConfiguration.ephemeral
    // Each request has its own timeout (the inbox's wait 70 s); a blob on a slow line may take longer, never 7 days.
    config.timeoutIntervalForResource = 300
    config.waitsForConnectivity = false
    config.httpCookieStorage = nil
    config.httpShouldSetCookies = false
    config.urlCache = nil
    config.urlCredentialStorage = nil
    return config
  }

  /// A path's URL at the hub; at the nearest node's relay host instead (Oy spec 4.1 Relay) only for an OHTTP post or a
  /// ticket transfer: everything else stays with the hub's own host, whatever the core says.
  static func url(_ path: String, base: URL, relay: String?) -> URL? {
    guard let url = URL(string: path, relativeTo: base)?.absoluteURL else { return nil }
    guard let relay, path == "/v1/ohttp" || path.hasPrefix("/v1/blobs/t/"),
      var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)
    else { return url }
    parts.host = relay
    return parts.url ?? url
  }

  func request(method: String, path: String, headers: [Header], body: Data) -> HttpResult {
    request(method: method, path: path, headers: headers, body: body, limit: nil)
  }

  /// `limit`: seconds until it ends as lost, whatever it waits for (`SignUpLine`).
  func request(method: String, path: String, headers: [Header], body: Data, limit: TimeInterval?) -> HttpResult {
    // A request wrapped in Oblivious HTTP (the core's `use_hub`): its connection and the request inside, for this app
    // only and never sent. Timeouts, turns and marks go by the request inside.
    let line = headers.first(where: { $0.name == "yo-ohttp-line" })?.value
    let inner = headers.first(where: { $0.name == "yo-ohttp-inner" })?.value.split(separator: " ", maxSplits: 1)
    let (outerMethod, outerPath) = (method, path)
    let (method, path) = inner?.count == 2 ? (String(inner![0]), String(inner![1])) : (method, path)
    // The nearest node's host (the core's, Oy spec 4.1 Relay), never sent: an OHTTP post or a ticket transfer only.
    let relayHost = headers.first(where: { $0.name == "oy-relay-host" })?.value
    let hints: Set<String> = ["yo-ohttp-line", "yo-ohttp-inner", "oy-relay-host"]
    let headers = headers.filter { !hints.contains($0.name) }
    // Discovery, admin and ticket transfers go direct either way: only the routes OHTTP serves count, help among them.
    if inner != nil {
      Self.relay.store(1, ordering: .relaxed)
    } else if outerPath.hasPrefix("/v1/"), !outerPath.hasPrefix("/v1/ohttp"), !outerPath.hasPrefix("/v1/blobs/t/"),
      !outerPath.hasPrefix("/v1/admin")
    {
      Self.relay.store(2, ordering: .relaxed)
    }
    // After a 426 nothing more goes until `reconnect`, reports neither (the hub answers them 426 too): they wait.
    guard !Self.unsupported else {
      return HttpResult(status: 426, body: Data(), error: nil, headers: [])
    }
    guard let url = Self.url(outerPath, base: base, relay: relayHost) else {
      Diagnostics.record(NSError(domain: "HubTransport", code: -1000))
      return HttpResult(status: 0, body: Data(), error: "bad path", headers: [])
    }
    var request = URLRequest(url: url, timeoutInterval: timeout)
    request.httpMethod = outerMethod
    for header in headers { request.setValue(header.value, forHTTPHeaderField: header.name) }
    OuterApp.name(&request, path: outerPath, wire: AppUpdate.wire)
    if !body.isEmpty || outerMethod != "GET" { request.httpBody = body }
    let done = DispatchSemaphore(value: 0)
    let answer = Answer()
    let start = Perf.on ? CACurrentMediaTime() : 0
    let started = ContinuousClock.now
    let signed = headers.contains(where: { $0.name.lowercased() == "yo-device" })
    // Only what names nobody goes anonymous (Oy's anonymous_request, spec 1).
    let anonymous = line.map { $0 == "anonymous" } ?? (!signed && anonymousRequest(method: method, path: path))
    let route = path.split(separator: "?", maxSplits: 1).first.map(String.init) ?? path
    // The inbox's long wait; one without waiting (`wait=0`, also `wait=0&split=1`) is an ordinary request.
    let longPoll = method == "GET" && path.hasPrefix("/v1/inbox?wait=") && !path.hasPrefix("/v1/inbox?wait=0")
    let turn = SharedAccess.current
    // A blob's fetch or ack under a turn (a media journal's lock) is not the turn's: neither cut short nor cancelled by
    // it, but still counted in it (`note`), or a slow ack read as a turn held long without any request.
    let access = anonymous && route.hasPrefix("/v1/blobs/") && (method == "GET" || method == "DELETE")
      ? nil : turn
    // Under the turn the other process waits for this one (SharedAccess.requestBudget); the inbox's wait never runs
    // in it.
    if let access, !longPoll {
      request.timeoutInterval = access.requestTimeout(timeout)
    }
    // The inbox without waiting (the look after a failure, back in front, a push's pass) answers at once, a few
    // envelopes at most: 15 s, not the long wait's 70. One on a connection dead without saying so held the inbox's
    // next look for 85 s.
    let look = method == "GET" && path.hasPrefix("/v1/inbox?wait=0")
    if look {
      request.timeoutInterval = min(request.timeoutInterval, 15)
    }
    // The second half of a page is one of them.
    let page = look && !path.contains("split=2")
    if let followUps, !page, !longPoll, !route.hasPrefix("/v1/blobs/") {
      request.timeoutInterval = followUps.timeout(request.timeoutInterval)
    }
    defer { if page { followUps?.inboxAnswered() } }
    if let limit { request.timeoutInterval = min(request.timeoutInterval, limit) }
    let task = Self.sessions.task(request, anonymous: anonymous)
    let diagnosticUpload = Noise.ownUpload(path)
    let attestation = route == "/v1/attest" || route == "/v1/attest/challenge"
    // Only static route components: never account, blob, group or username path values.
    let codePlace = "HubTransport.request \(method) " + path.split(separator: "/").prefix(2).joined(separator: "/")
    // Cut off past the largest answer: a hostile hub never fills an extension's 24 MB.
    task.delegate = Limited(diagnosticPlace: diagnosticUpload || attestation ? nil : codePlace) { data, response, error, failure in
      let http = response as? HTTPURLResponse
      let headers = http?.allHeaderFields.compactMap { key, value -> Header? in
        guard let name = key as? String else { return nil }
        return Header(name: name, value: String(describing: value))
      } ?? []
      answer.failure = failure
      answer.result =
        if let error {
          HttpResult(status: 0, body: Data(), error: error, headers: [])
        } else {
          HttpResult(status: UInt16(http?.statusCode ?? 0), body: data, error: nil, headers: headers)
        }
      DataUsage.record(sent: Int(task.countOfBytesSent), received: Int(task.countOfBytesReceived))
      if !attestation, answer.result.status == 426 {
        Self.tooOld.store(true, ordering: .relaxed)
        AppUpdate.tooOld()
      }
      done.signal()
    }
    if longPoll { Self.polls.withLock { $0.append(task) } }
    if look { Self.looks.withLock { $0.append(task) } }
    // The trail (HubTrail): the route without ids, how it went (signed or anonymous, OHTTP, a long wait, in a turn).
    let kind = [anonymous ? "anon" : "signed", inner != nil ? "ohttp" : nil, longPoll ? "wait" : nil,
      access != nil ? "turn \(Int(request.timeoutInterval)) s" : nil].compactMap { $0 }.joined(separator: ",")
    let traced = HubTrail.started?(method, path, kind)
    // Wrapped ones at the nearest node; a large one may only be slow on its way up.
    let atNode = relayHost.flatMap { node in
      inner == nil ? nil : Self.nodes.begin(task, node: node, due: body.count <= 65_536 && Self.due(method, path, look: look),
        wait: longPoll)
    }
    defer { if let atNode { Self.nodes.end(atNode) } }
    let rising = outerMethod == "PUT" && outerPath.hasPrefix("/v1/blobs/t/")
      ? Self.uploads.begin(task, node: relayHost != nil) : nil
    defer { if let rising { Self.uploads.end(rising) } }
    let leaving = rising == nil ? nil : UploadSent.current.map { told in
      StuckUploads.onceLeft(body.count, told)
    }
    defer { leaving?.cancel() }
    do {
      if let access { try access.start(task) }
      else { task.resume() }
    } catch {
      task.cancel()
      if longPoll { Self.polls.withLock { $0.removeAll { $0 === task } } }
      if look { Self.looks.withLock { $0.removeAll { $0 === task } } }
      if let traced { HubTrail.ended?(traced, "turn ended") }
      let told = HubAnswer.turnEnded(SharedAccess.endedMessage, lost: false)
      return HttpResult(status: 0, body: Data(), error: told, headers: [])
    }
    // Never waits for good: past its timeout and a margin the task is cancelled (its answer then comes as an error);
    // one that still says nothing is a failure here, and the caller tries again.
    var cut = false
    if done.wait(timeout: .now() + (limit ?? request.timeoutInterval + 10)) == .timedOut {
      cut = true
      task.cancel()
      _ = done.wait(timeout: .now() + 5)
    }
    let lost = cut || atNode?.lost == true || rising?.lost == true
    if let error = answer.result.error {
      let told = HubAnswer.told(error, failure: answer.failure, timedOut: lost)
      answer.result = HttpResult(status: 0, body: Data(), error: told, headers: [])
    }
    if answer.result.status == 0 || answer.result.status >= 500, rising == nil, !longPoll, task.countOfBytesSent > 0 {
      Self.unanswered.add(1, ordering: .acquiringAndReleasing)
    }
    if let traced {
      let status = answer.result.status
      HubTrail.ended?(traced, (cut ? "cut off, " : "") + (status > 0 ? "\(status)" : answer.failure ?? "no answer"))
    }
    let took = started.duration(to: .now).components
    let seconds = Double(took.seconds) + Double(took.attoseconds) / 1e18
    turn?.note(codePlace, seconds: seconds)
    if inner != nil {
      OuterSends.note("\(method) \(path)", node: relayHost != nil, status: answer.result.status,
        failure: answer.failure, seconds: seconds)
    }
    if longPoll { Self.polls.withLock { $0.removeAll { $0 === task } } }
    if look { Self.looks.withLock { $0.removeAll { $0 === task } } }
    if access?.expired == true {
      // Not reported: the caller tries again in its next turn.
      let told = HubAnswer.turnEnded(SharedAccess.endedMessage, lost: lost)
      return HttpResult(status: 0, body: Data(), error: told, headers: [])
    }
    if attestation { return answer.result }
    let status = answer.result.status
    if line == nil, !diagnosticUpload, status >= 400, !Noise.status(status, method: method, route: route, signed: signed) {
      Diagnostics.record(NSError(domain: "HTTP", code: Int(status)), place: codePlace)
    }
    // The mesh's "later" (503 with `Retry-After`: a device just registered or linked at another node, an election):
    // the hub answered and the caller tries again; never "Offline". A hub out of reach is Cloudflare's 52x, or no
    // answer at all.
    let retryAfter = answer.result.headers.contains { $0.name.lowercased() == "retry-after" }
    switch HubAnswer.of(status: status, retryAfter: retryAfter) {
    case .later: break
    case .reached: Availability.network(false, clock: false, started: started)
    case .failed(let hub):
      Availability.network(true, clock: answer.result.error?.hasPrefix("clock: ") == true, started: started, hub: hub)
    }
    if answer.result.status > 0 && answer.result.status < 500 { Self.answered?() }
    if Perf.on {
      let ms = (CACurrentMediaTime() - start) * 1000
      let route = path.split(separator: "/").prefix(2).joined(separator: "/")  // not the ids after it
      Perf.mark("http \(method) \(route) \(answer.result.status) " + String(format: "%.1f ms", ms))
    }
    return answer.result
  }

  /// Written once before the semaphore is signalled.
  private final class Answer: @unchecked Sendable {
    var result = HttpResult(status: 0, body: Data(), error: "no answer", headers: [])
    /// The failure's class for the trail ("NSURLErrorDomain -1001"), never its text.
    var failure: String?
  }

  /// A 10 MiB blob with tag and padding is the largest answer (spec 4.1, 4.3).
  static let largestAnswer = 11 * 1024 * 1024

  /// Cancelled once the answer says or grows past `largestAnswer`; `done` runs once.
  private final class Limited: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private var data = Data()
    private var response: URLResponse?
    private var tooLarge = false
    private let diagnosticPlace: String?
    /// The answer, the error's text (the core's), and its class (the trail's: domain and code only).
    private let done: (Data, URLResponse?, String?, String?) -> Void

    init(diagnosticPlace: String?, done: @escaping (Data, URLResponse?, String?, String?) -> Void) {
      self.done = done
      self.diagnosticPlace = diagnosticPlace
    }

    func urlSession(
      _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
      completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
      self.response = response
      if response.expectedContentLength > Int64(HubTransport.largestAnswer) {
        tooLarge = true
        return completionHandler(.cancel)
      }
      completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
      guard !tooLarge else { return }
      self.data.append(data)
      if self.data.count > HubTransport.largestAnswer {
        tooLarge = true
        self.data = Data()
        dataTask.cancel()
      }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
      let dates = (error as NSError?).map(HubTransport.badDates) ?? false
      if let error = error as NSError?, let diagnosticPlace {
        let refusal = dates ? nil : HubTransport.refusal(error)
        if let refusal {
          // The hub's certificate refused (the phone's clock is right): counted by the trust's reason, once a day for
          // every route; a network's own root expected, another name or reason a problem.
          CountedErrors.record(domain: error.domain, place: TLSRefusal.place, code: refusal.code(error.code),
            expected: refusal.expected)
        } else if !Noise.urlError(domain: error.domain, code: error.code, badDates: dates) {
          Diagnostics.record(error, place: diagnosticPlace)
        }
      }
      if tooLarge {
        if let diagnosticPlace { Diagnostics.record(NSError(domain: "HubTransport", code: 413), place: diagnosticPlace) }
        done(Data(), nil, "answer too large", "too large")
      } else {
        done(data, response, error.map { (dates ? "clock: " : "") + $0.localizedDescription },
          (error as NSError?).map { "\($0.domain) \($0.code)" })
      }
    }
  }
}

/// The state database for builds without an App Group (else SharedState.swift).
enum StateFile {
  static let folder = URL.applicationSupportDirectory.appending(path: "yo-state-v3", directoryHint: .isDirectory)
  private static let opening = NSLock()
  nonisolated(unsafe) private static var opened: StateDb?

  static func database() throws -> StateDb {
    guard let key = try StateKey.load() else { throw YoError.State }
    return try StateStorage.open(folder, gate: opening, cached: &opened, key: key)
  }

  static var exists: Bool { StateStorage.exists(folder) }

  static func forget() {
    if exists { Diagnostics.attempt({ try database().clear() }) }
  }
}

/// The 32-byte state key, this device only: in the App Group's keychain group (extensions read it), Yo Dev in its own.
enum StateKey {
  private static var query: [String: Any] {
    [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: "app.justyo.state-key",
      kSecAttrAccount as String: "state",
    ]
  }

  private static var inGroup: [String: Any] {
    query.merging([kSecAttrAccessGroup as String: ShareBridge.group]) { $1 }
  }

  /// The app's own key. Nil when there is none; a keychain that does not answer now throws: never a new key for it.
  static func load() throws -> Data? { try read(query) }

  /// For a registration: the one there, else a new one, used only once it reads back as stored.
  static func make() throws -> Data {
    if let key = try Keychain.read(query), key.count == 32 { return key }
    let key = random()
    try Keychain.write(query, key, accessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly)
    return key
  }

  /// The group's key, as `load`.
  static func shared() throws -> Data? { try read(inGroup) }

  /// The copy in one access group named (the app's own, StateKeyOneCopy): never the group's by chance.
  static func copy(in group: String) throws -> Data? {
    try read(query.merging([kSecAttrAccessGroup as String: group]) { $1 })
  }

  /// The group's item added, never replacing one there (one added meanwhile is left as it is).
  static func addShared(_ key: Data) throws {
    let add = inGroup.merging([
      kSecValueData as String: key, kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
    ]) { $1 }
    let status = SecItemAdd(add as CFDictionary, nil)
    guard status == errSecSuccess || status == errSecDuplicateItem else { throw Keychain.Failure(status: status) }
  }

  /// The copy in one access group named deleted (the app's own); none there is fine.
  static func deleteCopy(in group: String) throws {
    let status = SecItemDelete(query.merging([kSecAttrAccessGroup as String: group]) { $1 } as CFDictionary)
    guard status == errSecSuccess || status == errSecItemNotFound else { throw Keychain.Failure(status: status) }
  }

  /// An extension read the group's key: its fingerprint noted in the group's defaults for the app, which deletes its
  /// own copy only once an extension read the group's (StateKeyOneCopy). Changed only when it changed.
  static func noteRead(_ key: Data) {
    guard let kind = Bundle.main.object(forInfoDictionaryKey: "CFBundleExecutable") as? String, kind != "YoApp",
      let defaults = UserDefaults(suiteName: ShareBridge.group)
    else { return }
    let value = fingerprint(key)
    if defaults.string(forKey: seenPrefix + kind) != value { defaults.set(value, forKey: seenPrefix + kind) }
  }

  /// What each extension noted (`noteRead`): its executable's name → the fingerprint.
  static func seenByExtensions() -> [String: String] {
    guard let defaults = UserDefaults(suiteName: ShareBridge.group) else { return [:] }
    var seen: [String: String] = [:]
    for kind in ["YoNotify", "YoShare", "YoControls"] { seen[kind] = defaults.string(forKey: seenPrefix + kind) }
    return seen
  }

  /// A key's fingerprint, never the key: 8 bytes of its SHA-256, hex.
  static func fingerprint(_ key: Data) -> String {
    SHA256.hash(data: key).prefix(8).map { String(format: "%02x", $0) }.joined()
  }

  private static let seenPrefix = "state-key.seen."

  private static func read(_ query: [String: Any]) throws -> Data? {
    guard let key = try Keychain.read(query) else { return nil }
    guard key.count == 32 else { throw Keychain.Failure(status: errSecDecode) }
    return key
  }

  /// For a registration: without a new key when the old one is gone, every registration would fail for good.
  static func makeShared() throws -> Data {
    if let key = try shared() { return key }
    // Added, never written over one that is there after all: what reads back is the key.
    try addShared(random())
    guard let key = try shared() else { throw Keychain.Failure(status: errSecItemNotFound) }
    return key
  }

  /// Yo Dev (`Keychain.scoped`): keys of this name in the team's other groups. Older builds took the first one found,
  /// so its state may be sealed under one; tried only when its own key fails, never changed there.
  static func others() -> [Data] {
    guard Keychain.scoped, let own = Keychain.ownGroup() else { return [] }
    var find = query
    find[kSecReturnAttributes as String] = true
    find[kSecReturnData as String] = true
    find[kSecMatchLimit as String] = kSecMatchLimitAll
    var items: CFTypeRef?
    guard SecItemCopyMatching(find as CFDictionary, &items) == errSecSuccess, let found = items as? [[String: Any]]
    else { return [] }
    return found.filter { $0[kSecAttrAccessGroup as String] as? String != own }
      .compactMap { $0[kSecValueData as String] as? Data }.filter { $0.count == 32 }
  }

  private static func random() -> Data { Data((0..<32).map { _ in UInt8.random(in: .min ... .max) }) }
}

/// A keychain that does not answer now is never taken for one without the item: only `errSecItemNotFound` is "none".
enum Keychain {
  struct Failure: Error, CustomNSError {
    let status: OSStatus
    static var errorDomain: String { "Keychain" }
    var errorCode: Int { Int(status) }
    init(status: OSStatus, file: String = #fileID, line: Int = #line, place: String = #function) {
      self.status = status
      if status == errSecInteractionNotAllowed {
        // Not unlocked since a restart (or the own group not known yet): the caller waits for the unlock, as the
        // notification service says (lockedBeforeFirstUnlock). Counted, not a problem.
        CountedErrors.record(domain: Self.errorDomain, place: "\(file):\(line) \(place)", code: String(status),
          expected: true)
      } else {
        Diagnostics.record(self, place: place, file: file, line: line)
      }
    }
  }

  /// Yo Dev scopes its queries to the concrete app group set by dev/sign.sh. Older builds used the profile's
  /// wildcard default; StateKey.others tries those keys only against this app's sealed state before adopting one.
  static let scoped = Hub.isDevApp && ShareBridge.container == nil

  /// Nil while the own group is not known yet (before the first unlock): "not now", never none.
  static func own(_ query: [String: Any]) -> [String: Any]? {
    guard scoped, query[kSecAttrAccessGroup as String] == nil else { return query }
    guard let group = ownGroup() else { return nil }
    return query.merging([kSecAttrAccessGroup as String: group]) { $1 }
  }

  /// The app's default access group, probed once per launch from an item added without a group.
  static func ownGroup() -> String? {
    if let group = Bundle.main.object(forInfoDictionaryKey: "YoKeychainAccessGroup") as? String,
      !group.isEmpty { return group }
    probeLock.lock()
    defer { probeLock.unlock() }
    if let probed { return probed }
    let probe: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: "app.justyo.keychain-group",
      kSecAttrAccount as String: Bundle.main.bundleIdentifier ?? "app",
    ]
    var add = probe
    add[kSecValueData as String] = Data()
    add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
    add[kSecReturnAttributes as String] = true
    var result: CFTypeRef?
    var status = SecItemAdd(add as CFDictionary, &result)
    if status == errSecDuplicateItem {
      // Only this app adds it (its bundle id), so the one found is its own.
      var find = probe
      find[kSecReturnAttributes as String] = true
      find[kSecMatchLimit as String] = kSecMatchLimitOne
      status = SecItemCopyMatching(find as CFDictionary, &result)
    }
    guard status == errSecSuccess, let group = (result as? [String: Any])?[kSecAttrAccessGroup as String] as? String,
      !group.isEmpty
    else {
      Logger(subsystem: "app.justyo", category: "account").error("keychain: own group not known now (\(status))")
      return nil
    }
    Logger(subsystem: "app.justyo", category: "account").notice("keychain: own group \(group, privacy: .public)")
    probed = group
    return group
  }

  private static let probeLock = NSLock()
  nonisolated(unsafe) private static var probed: String?

  /// errSecInteractionNotAllowed while the own group is not known.
  @discardableResult
  static func delete(_ query: [String: Any]) -> OSStatus {
    guard let query = own(query) else { return errSecInteractionNotAllowed }
    return SecItemDelete(query as CFDictionary)
  }

  static func read(_ query: [String: Any]) throws -> Data? {
    return try Perf.timed("keychain.read") {
      guard let query = own(query) else { throw Failure(status: errSecInteractionNotAllowed) }
      var find = query
      find[kSecReturnData as String] = true
      find[kSecMatchLimit as String] = kSecMatchLimitOne
      var item: CFTypeRef?
      let status = SecItemCopyMatching(find as CFDictionary, &item)
      switch status {
      case errSecSuccess:
        guard let data = item as? Data else { throw Failure(status: errSecDecode) }
        return data
      case errSecItemNotFound:
        return nil
      default:
        throw Failure(status: status)
      }
    }
  }

  /// Updated in place (never deleted first), then read back.
  static func write(_ query: [String: Any], _ data: Data, accessible: CFString) throws {
    let status = put(query, data, accessible: accessible)
    guard status == errSecSuccess else { throw Failure(status: status) }
    guard try read(query) == data else { throw Failure(status: errSecDecode) }
  }

  static func put(_ query: [String: Any], _ data: Data, accessible: CFString) -> OSStatus {
    guard let query = own(query) else { return errSecInteractionNotAllowed }
    let attributes: [String: Any] = [kSecValueData as String: data, kSecAttrAccessible as String: accessible]
    var status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
    if status == errSecItemNotFound {
      status = SecItemAdd(query.merging(attributes) { $1 } as CFDictionary, nil)
    }
    return status
  }
}

extension Data {
  /// base64url without padding (spec 1.3).
  init?(base64URL text: String) {
    var plain = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
    plain += String(repeating: "=", count: (4 - plain.count % 4) % 4)
    self.init(base64Encoded: plain)
  }
}

/// Independent signals: a reachable hub does not hide an unavailable local state.
@MainActor @Observable
final class Availability {
  static let shared = Availability()
  var local = false {
    didSet {
      if local != oldValue { HubTrail.note?(local ? "account state not readable" : "account state readable") }
      settle()
    }
  }
  /// A request asked since Yo came to the front failed. One from before (cut off or hung by the suspension) is no sign.
  var remote = false { didSet { settle() } }
  /// Only after a moment unreachable (a launch's or a return's first try is not "offline").
  private(set) var offline = false {
    didSet { if offline != oldValue { changed?(offline, local, remote) } }
  }
  /// "Offline" shown or gone (StuckOffline; nil in the extensions): with whether the state or the hub is why.
  @ObservationIgnored var changed: ((Bool, Bool, Bool) -> Void)?
  /// The last request failed because TLS refused the hub's certificate for its dates: the phone's clock is off.
  private(set) var clock = false
  /// Unreachable for the phone's clock, not its network: the banner says to check the date and time, not "Offline".
  var wrongClock: Bool { offline && remote && clock && !local }
  private var pending: Task<Void, Never>?
  /// When the newest request that succeeded started: a failure of an older one says nothing any more.
  @ObservationIgnored private var lastSuccess: ContinuousClock.Instant?
  /// When the newest answered probe started (`reached`), and whether the last failure was the hub's own (5xx).
  @ObservationIgnored private var reachedAt: ContinuousClock.Instant?
  @ObservationIgnored private var hubFailed = false
  /// When the request whose failure set `remote` started.
  @ObservationIgnored private var failedStarted: ContinuousClock.Instant?
  @ObservationIgnored private var front = true
  @ObservationIgnored private var since = ContinuousClock.now

  /// In front again, or on another network: what failed before counts no more; only a new try can say "Offline".
  func foreground() {
    front = true
    since = .now
    remote = false
  }

  /// Out of front: nothing on screen to warn, and a failure there (the suspension) says nothing about the return.
  func background() {
    front = false
    remote = false
  }

  private func settle() {
    guard local || remote else {
      pending?.cancel()
      pending = nil
      offline = false
      return
    }
    guard !offline, pending == nil else { return }
    pending = Task { @MainActor [weak self] in
      try? await Task.sleep(for: .seconds(2))
      guard let self, !Task.isCancelled else { return }
      self.pending = nil
      self.offline = self.local || self.remote
    }
  }
  /// `hub`: the hub answered with its own error (5xx), the network is fine.
  nonisolated static func network(_ failed: Bool, clock: Bool, started: ContinuousClock.Instant, hub: Bool = false) {
    Task { @MainActor in
      if failed && (!shared.front || started < shared.since) { return }
      if failed, let last = shared.lastSuccess, started < last { return }
      // The hub was reached since this one started: its failure was its connection's (one dead after the suspension).
      if failed, !hub, let reachedAt = shared.reachedAt, started < reachedAt { return }
      if !failed { shared.lastSuccess = max(started, shared.lastSuccess ?? started) }
      shared.hubFailed = failed && hub
      shared.failedStarted = failed ? started : nil
      shared.clock = failed && clock
      shared.remote = failed
    }
  }

  /// The hub's probe (`HubTransport.warmAnonymous`) was answered: the network reaches it. "Offline" for the network
  /// goes now, also while the inbox's own request still waits on a connection from before; the hub's own error (5xx)
  /// goes too once a probe asked after it is answered (HubAnswer.probeClears), else it stands until one of its
  /// requests succeeds (before 1.1 it stood for good while nothing else succeeded: a retried upload's 5xx).
  nonisolated static func reached(started: ContinuousClock.Instant) {
    Task { @MainActor in
      shared.reachedAt = max(started, shared.reachedAt ?? started)
      guard HubAnswer.probeClears(remote: shared.remote, hubFailed: shared.hubFailed,
        failedStarted: shared.failedStarted, probeStarted: started) else { return }
      shared.hubFailed = false
      shared.clock = false
      shared.remote = false
    }
  }
}

/// Payload bytes, including media, counted once at the transport boundary. Serialised across request callbacks.
enum DataUsage {
  private static let lock = NSLock()
  static func record(sent: Int, received: Int) {
    lock.lock()
    defer { lock.unlock() }
    let defaults = UserDefaults.standard
    let month = monthKey
    for (direction, count) in [("sent", sent), ("received", received)] {
      for period in ["all", month] {
        let key = "usage.\(period).\(direction)"
        defaults.set(defaults.double(forKey: key) + Double(max(0, count)), forKey: key)
      }
    }
  }
  private static var monthKey: String {
    let parts = Calendar(identifier: .gregorian).dateComponents([.year, .month], from: .now)
    return "\(parts.year ?? 0)-\(parts.month ?? 0)"
  }
  static func total(month: Bool) -> String {
    let defaults = UserDefaults.standard
    let period = month ? monthKey : "all"
    let bytes = defaults.double(forKey: "usage.\(period).sent") + defaults.double(forKey: "usage.\(period).received")
    return format(bytes, unit: true)
  }
  private static func format(_ bytes: Double, unit: Bool) -> String {
    (bytes / 1_000_000).formatted(.number.precision(.fractionLength(1))) + (unit ? " MB" : "")
  }
}
