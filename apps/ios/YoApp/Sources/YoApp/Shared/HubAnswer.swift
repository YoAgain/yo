import Foundation

/// What a hub request's answer says about reaching the hub (`Availability`, the app's "Offline"). Foundation only,
/// shared with the extensions; tests/hub-answer.sh checks it on Linux.
enum HubAnswer: Equatable {
  /// The hub answered: it is reachable, whatever the answer says to the caller.
  case reached
  /// No answer (`hub` false: the network, a connection dead after the suspension), or the hub or the proxy in front
  /// of it failing (`hub` true: 500, 502–504, Cloudflare's 52x): "Offline" after a moment.
  case failed(hub: Bool)
  /// The mesh's "later" (503 with `Retry-After`: a device just registered or linked at another node, an election): the
  /// caller tries again; never "Offline", and no sign either way.
  case later

  static func of(status: UInt16, retryAfter: Bool) -> HubAnswer {
    if status == 0 { return .failed(hub: false) }
    if status == 503 && retryAfter { return .later }
    // 507: something is full (the recipient's inbox, a blob quota, the account's storage); the hub answered and the
    // caller says what. It was "Offline" until 1.1, and a hub's error the probe never cleared.
    if status == 507 { return .reached }
    return status >= 500 ? .failed(hub: true) : .reached
  }

  /// How a failure is told to the core: one the app made itself (`HubTransport.reconnect`, `dropPolls`: `failure` is
  /// "cancelled", and not for the time it took) begins with the core's `cut: ` (Oy's `relay::CUT`). It says nothing of
  /// the nearest node, which else rested (10 s at first, up to five minutes) at every return to the front, and the
  /// request is not asked again by itself.
  static func told(_ error: String, failure: String?, timedOut: Bool) -> String {
    failure == "\(NSURLErrorDomain) \(NSURLErrorCancelled)" && !timedOut ? "cut: " + error : error
  }

  /// A request whose storage turn iOS took back (`ended`: `SharedAccess.endedMessage`), before it left or under way: the
  /// app's own cut too, unless the node had been found silent before (`lost`). A turn's time run out is a timeout, not
  /// this.
  static func turnEnded(_ ended: String, lost: Bool) -> String { lost ? ended : "cut: " + ended }

  /// Whether the hub's probe, answered, ends "Offline" for the network: a failure without an answer, or the hub's own
  /// failure (5xx) older than the probe (the hub serves again: a probe asked after it got its answer). A 5xx newer
  /// than the probe stands until one of its requests succeeds.
  static func probeClears<T: Comparable>(remote: Bool, hubFailed: Bool, failedStarted: T?, probeStarted: T) -> Bool {
    guard remote else { return false }
    guard hubFailed else { return true }
    guard let failedStarted else { return true }
    return probeStarted > failedStarted
  }
}
