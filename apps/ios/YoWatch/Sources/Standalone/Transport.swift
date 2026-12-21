// Minimal HTTP transport, state key, state database, and hub config for the standalone watchOS spike.
import Foundation
import os
import Security
import Synchronization
import YoCore

private let standaloneLog = Logger(subsystem: "app.justyo.watch", category: "standalone")

/// Runs blocking Rust core calls off Swift's cooperative pool (a 25 s poll must not stall @MainActor), each on a
/// thread of its own with a 4 MB stack: the identity's ML-DSA-87 key expansion overflows a dispatch thread's 512 KB
/// (SIGBUS in from_seed, report 03-31 F5).
enum StandaloneCore {
  static func run<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { done in
      let thread = Thread {
        do { done.resume(returning: try work()) }
        catch { done.resume(throwing: error) }
      }
      thread.stackSize = 4 << 20
      thread.qualityOfService = .userInitiated
      thread.start()
    }
  }
}

/// Hub URL and pins for the standalone watch spike.
struct StandaloneHub: Sendable {
  let url: URL
  let trustRoots: [Data]
  let zkParams: Data?

  /// Reads the debug/simulator hub and pins from UserDefaults (passed as launch arguments: -yo_hub ...).
  /// TODO(release): use the live hub and the iPhone's pins when shipping.
  static func fromDefaults(_ defaults: UserDefaults = .standard) -> StandaloneHub? {
    #if !DEBUG
    return nil  // a release takes no hub from launch arguments
    #endif
    guard let raw = readString("yo_hub", from: defaults),
      let url = URL(string: raw),
      let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
      url.host() != nil
    else { return nil }
    let trustRoots = readList("yo_trust_roots", from: defaults).compactMap(decodeBase64URL)
    let zkParams = readString("yo_zk_params", from: defaults).flatMap(decodeBase64URL)
    return StandaloneHub(url: url, trustRoots: trustRoots, zkParams: zkParams)
  }

  func pin(_ client: YoClient) throws {
    if !trustRoots.isEmpty { try client.setTrustRoots(keys: trustRoots) }
    if let zkParams, !zkParams.isEmpty { try client.setZkParams(params: zkParams) }
  }

  private static func readString(_ key: String, from defaults: UserDefaults) -> String? {
    guard let text = defaults.string(forKey: key)?.trimmingCharacters(in: .whitespacesAndNewlines),
      !text.isEmpty, text != "null"
    else { return nil }
    return text
  }

  private static func readList(_ key: String, from defaults: UserDefaults) -> [String] {
    guard let text = readString(key, from: defaults) else { return [] }
    return text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
  }

  private static func decodeBase64URL(_ text: String) -> Data? {
    guard let data = Data(base64URL: text) else {
      standaloneLog.warning("ignoring malformed base64url pin")
      return nil
    }
    return data
  }
}

/// Blocking HTTP for the core over an ephemeral URLSession.
final class StandaloneTransport: HttpTransport {
  /// "yo/watchos/<build>" (OyIP 4.1, YoIP 4.1): the app `yo`, as the iPhone's "yo/ios/<build>" (Hub.swift
  /// AppUpdate.wire); no version, the target is never released.
  private static let appHeader: String =
    "yo/watchos/" + (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0")

  let base: URL
  let timeout: TimeInterval
  private let onUnsupported: (@Sendable () -> Void)?
  private let session: Mutex<URLSession>
  private let polls = Mutex<[URLSessionDataTask]>([])
  private let stopped = Mutex(false)

  init(base: URL, timeout: TimeInterval = 35, onUnsupported: (@Sendable () -> Void)? = nil) {
    self.base = base
    self.timeout = timeout
    self.onUnsupported = onUnsupported
    self.session = Mutex(Self.makeSession(timeout: timeout))
    // Oblivious HTTP, as the iPhone (Hub.swift): the hub refuses a direct request. The app names itself inside only.
    useApp(wire: Self.appHeader)
    useHub(url: base.absoluteString, direct: false)
    // The network (the hub's host, as the pins) and the app an account identity is bound to (Oy spec 2.6), before
    // any client is made: without it the keychain door and a link into an account with a vault fail (YoError.State).
    // As Hub.swift; a vault the hub no longer has is made again only away from the live hub (a test network).
    let host = base.host()?.lowercased()
    if let host { try? setVaultScope(network: host, app: "yo") }
    allowVaultRemake(allowed: host != nil && host != "hub.justyo.app")
  }

  func opened(method: String, path: String, status: UInt16) {
    let route = path.split(separator: "?", maxSplits: 1).first.map(String.init) ?? path
    guard route != "/v1/attest", route != "/v1/attest/challenge" else { return }
    if status == 426 {
      markUnsupported()
    }
  }

  func request(method: String, path: String, headers: [Header], body: Data) -> HttpResult {
    if stopped.withLock({ $0 }) {
      return HttpResult(status: 426, body: Data(), error: nil, headers: [])
    }
    guard path.hasPrefix("/"), !path.hasPrefix("//"), let url = URL(string: path, relativeTo: base) else {
      return HttpResult(status: 0, body: Data(), error: "bad path", headers: [])
    }

    var request = URLRequest(url: url, timeoutInterval: timeout)
    request.httpMethod = method
    // The core's hints on a wrapped request, for the app only and never sent (the nearest node's host is not used here).
    let hints: Set<String> = ["yo-ohttp-line", "yo-ohttp-inner", "oy-relay-host"]
    for header in headers where !hints.contains(header.name) {
      request.setValue(header.value, forHTTPHeaderField: header.name)
    }
    if path != "/v1/ohttp", !path.hasPrefix("/v1/blobs/t/") {
      request.setValue(Self.appHeader, forHTTPHeaderField: "Yo-App")
    }
    if !body.isEmpty || (method != "GET" && method != "HEAD") {
      request.httpBody = body
    }

    // The long wait goes wrapped: told by the request inside (`GET /v1/inbox?wait=…`).
    let inner = headers.first(where: { $0.name == "yo-ohttp-inner" })?.value ?? "\(method) \(path)"
    let longPoll = inner.hasPrefix("GET /v1/inbox?wait=") && !inner.hasPrefix("GET /v1/inbox?wait=0")
    let route = path.split(separator: "?", maxSplits: 1).first.map(String.init) ?? path
    let attestation = route == "/v1/attest" || route == "/v1/attest/challenge"

    let done = DispatchSemaphore(value: 0)
    let answer = Answer()
    // Made under the session's lock, as `reconnect` invalidates under it: a task made on an invalidated session throws
    // (the app ended on its way back to the front).
    let task = session.withLock { session in
      session.dataTask(with: request) { data, response, error in
        if let error {
          answer.set(HttpResult(status: 0, body: Data(), error: error.localizedDescription, headers: []))
        } else {
          let http = response as? HTTPURLResponse
          let responseHeaders = (http?.allHeaderFields ?? [:]).compactMap { key, value -> Header? in
            guard let name = key as? String else { return nil }
            return Header(name: name, value: String(describing: value))
          }
          answer.set(HttpResult(
            status: UInt16(http?.statusCode ?? 0),
            body: data ?? Data(),
            error: nil,
            headers: responseHeaders
          ))
        }
        done.signal()
      }
    }

    if longPoll { polls.withLock { $0.append(task) } }
    task.resume()
    var timedOut = false
    if done.wait(timeout: .now() + timeout + 10) == .timedOut {
      task.cancel()
      timedOut = done.wait(timeout: .now() + 5) == .timedOut
    }
    if longPoll { polls.withLock { $0.removeAll { $0 === task } } }

    // Past both deadlines the callback may still write: the answer is a timeout, not what it holds.
    let result = timedOut ? HttpResult(status: 0, body: Data(), error: "timed out", headers: []) : answer.get()
    if !attestation, result.status == 426 {
      markUnsupported()
    }
    return result
  }

  /// Cancels in-flight inbox long-polls when leaving the foreground.
  func cancelPolls() {
    let tasks = polls.withLock { list -> [URLSessionDataTask] in
      defer { list.removeAll() }
      return list
    }
    for task in tasks { task.cancel() }
  }

  /// Replaces the URLSession so dead sockets from before a suspension are not reused.
  func reconnect() {
    stopped.withLock { $0 = false }
    // Invalidated and replaced under one lock: no request ever makes its task on the old one after this.
    session.withLock { current in
      current.invalidateAndCancel()
      current = Self.makeSession(timeout: timeout)
    }
    cancelPolls()
  }

  private func markUnsupported() {
    let first = stopped.withLock { value -> Bool in
      guard !value else { return false }
      value = true
      return true
    }
    if first { onUnsupported?() }
  }

  private static func makeSession(timeout: TimeInterval) -> URLSession {
    let config = URLSessionConfiguration.ephemeral
    config.timeoutIntervalForRequest = timeout
    config.timeoutIntervalForResource = max(timeout + 25, 60)
    config.waitsForConnectivity = false
    config.httpCookieStorage = nil
    config.httpShouldSetCookies = false
    config.urlCache = nil
    config.urlCredentialStorage = nil
    return URLSession(configuration: config)
  }

  /// Written on the URLSession callback queue, read after the semaphore: behind a lock, as a late callback may write
  /// after a timeout.
  private final class Answer: Sendable {
    private let result = Mutex(HttpResult(status: 0, body: Data(), error: "no answer", headers: []))
    func set(_ value: HttpResult) { result.withLock { $0 = value } }
    func get() -> HttpResult { result.withLock { $0 } }
  }
}

/// 32-byte state key stored only in this watch's keychain (never synchronizable).
enum StandaloneKey {
  struct Failure: Error, LocalizedError {
    let status: OSStatus
    var errorDescription: String? { "Keychain error (\(status))" }
  }

  private static var query: [String: Any] {
    [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: "app.justyo.watch.standalone.state-key",
      kSecAttrAccount as String: "state",
      kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
    ]
  }

  static func load() throws -> Data? {
    var find = query
    find[kSecReturnData as String] = true
    find[kSecMatchLimit as String] = kSecMatchLimitOne
    var item: CFTypeRef?
    let status = SecItemCopyMatching(find as CFDictionary, &item)
    switch status {
    case errSecSuccess:
      guard let data = item as? Data, data.count == 32 else { throw Failure(status: errSecDecode) }
      return data
    case errSecItemNotFound:
      return nil
    default:
      throw Failure(status: status)
    }
  }

  static func loadOrCreate() throws -> Data {
    if let existing = try load() { return existing }
    let key = Data((0..<32).map { _ in UInt8.random(in: .min ... .max) })
    let attributes: [String: Any] = [
      kSecValueData as String: key,
      kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
    ]
    var status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
    if status == errSecItemNotFound {
      var add = query
      for (k, v) in attributes { add[k] = v }
      status = SecItemAdd(add as CFDictionary, nil)
    }
    guard status == errSecSuccess else { throw Failure(status: status) }
    guard try load() == key else { throw Failure(status: errSecDecode) }
    return key
  }

  static func delete() {
    _ = SecItemDelete(query as CFDictionary)
  }
}

/// The iPhone app's synced keychain item (its SyncedAccount, Oy spec 2.6) as iCloud Keychain brings it to the watch:
/// watchOS 7 and later, the same Apple Account, iCloud Keychain on. Read through the iPhone app's keychain group
/// (YoWatchStandalone.entitlements), never written: the iPhone owns it.
enum SyncedDoor {
  static let service = "app.justyo.account"

  /// The account this watch was taken out of (as the iPhone's SyncedAccount.left): its door brings it back only
  /// through a code. Hex user id.
  static var left: String? { UserDefaults.standard.string(forKey: "standalone.left") }
  private static let userKey = "standalone.user"

  static func signedIn(user: String) {
    UserDefaults.standard.set(user, forKey: userKey)
    UserDefaults.standard.removeObject(forKey: "standalone.left")
  }

  static func takenOut() {
    guard let user = UserDefaults.standard.string(forKey: userKey) else { return }
    UserDefaults.standard.set(user, forKey: "standalone.left")
  }

  /// The door of the one account for this hub that may come back silently (not signed out, not `left`); nil for
  /// none, several, or one without a door (as the iPhone's restoreFromKeychain: several need a choice, the QR code
  /// makes it).
  static func find(host: String, left: String?) -> (username: String, door: Data)? {
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
      kSecAttrSynchronizable as String: kCFBooleanTrue as Any, kSecReturnAttributes as String: true,
      kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitAll,
    ]
    var result: CFTypeRef?
    guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let found = result as? [[String: Any]]
    else { return nil }
    let candidates = found
      .filter { ($0[kSecAttrAccount as String] as? String)?.hasPrefix("\(host)/") == true }
      .compactMap { ($0[kSecValueData as String] as? Data).flatMap { syncedItemDecode(json: $0) } }
      .filter { $0.signedOut != true && $0.userId.map { String(format: "%02x", $0) }.joined() != left }
    guard candidates.count == 1, let door = syncedItemDoor(item: candidates[0]) else { return nil }
    return (candidates[0].username, door)
  }

  #if DEBUG && targetEnvironment(simulator)
  /// The Simulator has no iCloud Keychain: the item as the iPhone's SyncedAccount.saveDoor writes it, from launch
  /// arguments (-yo_seed_door BASE64URL -yo_seed_user HEX -yo_seed_name NAME). A test hook, never on a watch (its
  /// delete would reach the iPhone's real item through the shared group and iCloud).
  static func seedForTests(host: String, defaults: UserDefaults = .standard) {
    guard let secret = defaults.string(forKey: "yo_seed_door").flatMap({ Data(base64URL: $0) }),
      let hex = defaults.string(forKey: "yo_seed_user"), let name = defaults.string(forKey: "yo_seed_name")
    else { return }
    let user = Data(stride(from: 0, to: hex.count - 1, by: 2).compactMap {
      UInt8(hex.dropFirst($0).prefix(2), radix: 16)
    })
    let base = SyncedItem(
      username: name, userId: user, accountKey: Data(), byPasskey: false, byCode: false, codeAuth: nil,
      passkeyAuth: nil, recoveryKey: nil, signedOut: false, version: syncedItemVersion(), legacySeed: nil)
    guard let item = syncedItemWithDoor(item: base, secret: secret) else { return }
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
      kSecAttrSynchronizable as String: kCFBooleanTrue as Any, kSecAttrAccount as String: "\(host)/\(hex)",
    ]
    SecItemDelete(query as CFDictionary)
    let status = SecItemAdd(query.merging([
      kSecValueData as String: syncedItemEncode(item: item),
      kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
    ]) { $1 } as CFDictionary, nil)
    standaloneLog.info("seeded a synced door item: \(status, privacy: .public)")
  }
  #endif
}

/// The watch app's own SQLite state database in Application Support (single process, no lock).
enum StandaloneState {
  private final class Diagnostics: StateDiagnostics, Sendable {
    func failure(kind: String) {
      standaloneLog.warning("state failure: \(kind, privacy: .public)")
    }
  }

  static let folder = URL.applicationSupportDirectory.appending(path: "yo-watch-standalone-v1", directoryHint: .isDirectory)
  private static var databaseURL: URL { folder.appending(path: "tables.sqlite") }

  static var exists: Bool { FileManager.default.fileExists(atPath: databaseURL.path) }

  static func open(key: Data) throws -> StateDb {
    try FileManager.default.createDirectory(
      at: folder,
      withIntermediateDirectories: true,
      attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
    )
    var excluded = folder
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    try? excluded.setResourceValues(values)
    return try StateDb.openFresh(path: databaseURL.path, stateKey: key, diagnostics: Diagnostics())
  }

  static func wipe(key: Data?) {
    if let key, exists, let db = try? open(key: key) {
      try? db.clear()
    }
    for name in ["tables.sqlite", "tables.sqlite-wal", "tables.sqlite-shm"] {
      try? FileManager.default.removeItem(at: folder.appending(path: name))
    }
  }
}

private extension Data {
  /// base64url without padding (spec 1.3).
  init?(base64URL text: String) {
    var plain = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
    plain += String(repeating: "=", count: (4 - plain.count % 4) % 4)
    self.init(base64Encoded: plain)
  }
}
