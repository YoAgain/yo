// The way to the hub for the name field, and for a new account until it is there: nobody waits longer than 15 s without an
// answer (Android's SignUpLine).
import Foundation
import Synchronization
import YoCore

/// A connection from before may be dead without a word, and each name typed waited on it for its whole time (70 s) until Yo
/// was opened anew: without an answer for `first` seconds the sessions are made anew (`renew`), and what is asked next
/// goes there. The core wraps and asks it again (a registration under the key it saved, so it stays one account); after
/// `all` seconds it is told to stop. An answer begins the time again.
final class SignUpLine: HttpTransport {
  private struct Going {
    var since = ContinuousClock.now
    /// The oldest request nothing has come after.
    var silent: ContinuousClock.Instant?
    var renewed: ContinuousClock.Instant?
    var retried = false, over = false, ended = false
    var tries: [String] = []
  }
  private let going = Mutex(Going())
  private let hub: any TimedTransport
  private let step: String
  private let first: Double, all: Double, slowest: Double
  private let renew: @Sendable () -> Void
  /// Nothing came in the whole time: how it went, without the name.
  private let gaveUp: @Sendable (String) -> Void

  /// New sessions are not made anew so soon.
  private static let fresh = 55.0
  private static let still = 3.0

  /// `slowest`: the slowest line meant to work, in bytes a second (64 kbit/s).
  init(
    _ hub: any TimedTransport, step: String, first: Double = 8, all: Double = 15, slowest: Double = 8_000,
    renew: @escaping @Sendable () -> Void,
    gaveUp: @escaping @Sendable (String) -> Void = { _ in }
  ) {
    (self.hub, self.step, self.first, self.all, self.renew, self.gaveUp) = (hub, step, first, all, renew, gaveUp)
    self.slowest = slowest
  }

  private static func seconds(_ from: ContinuousClock.Instant) -> Double {
    let took = from.duration(to: .now).components
    return Double(took.seconds) + Double(took.attoseconds) / 1e18
  }
  private static func isFresh(_ going: Going) -> Bool { going.renewed.map { seconds($0) < fresh } ?? false }

  /// The person asks: a name typed, Sign Up tapped.
  func start() {
    going.withLock { ($0.since, $0.retried, $0.over, $0.tries) = (.now, false, false, []) }
  }
  /// Signed up: the client made on this line is not held to these times.
  func done() { going.withLock { $0.ended = true } }
  /// Nothing came in the whole time.
  var over: Bool { going.withLock { $0.over } }
  /// Whether a check without an answer is to be made once more by itself.
  func again() -> Bool {
    going.withLock { going in
      guard !going.retried, Self.seconds(going.since) < all else { return false }
      going.retried = true
      anew(&going)
      return true
    }
  }

  private func anew(_ going: inout Going) {
    guard !Self.isFresh(going) else { return }
    (going.renewed, going.silent) = (.now, nil)
    renew()
  }

  func opened(method: String, path: String, status: UInt16) { hub.opened(method: method, path: path, status: status) }

  private enum Way { case free, beside, within(Double), stopped }

  func request(method: String, path: String, headers: [Header], body: Data) -> HttpResult {
    let asked = headers.first { $0.name == "yo-ohttp-inner" }?.value ?? "\(method) \(path)"
    // The device check has its own time and holds up nobody; but its silence tells of the connection.
    let device = asked.split(separator: "?").first?.hasSuffix("/v1/attest/challenge") == true
    let began = ContinuousClock.now
    // A slow line takes its time for a large body (a registration's 56 kB); not the first try, the line may be dead.
    let more = Double(body.count) / slowest
    let way: Way = going.withLock { going in
      if going.ended { return .free }
      let left = all - Self.seconds(going.since) + more
      if !device, left <= 0 { return .stopped }
      if !device, let silent = going.silent, Self.seconds(silent) >= first { anew(&going) }
      let waited = going.silent.map(Self.seconds) ?? 0
      if going.silent == nil { going.silent = began }
      if device { return .beside }
      return .within(Self.isFresh(going) ? left : min(left, max(first - waited, first / 8)))
    }
    switch way {
    case .free: return hub.request(method: method, path: path, headers: headers, body: body)
    case .stopped: return stop()
    case .beside:
      let answer = hub.request(method: method, path: path, headers: headers, body: body)
      if answer.status != 0 { heard() }
      return answer
    case .within(let limit):
      let answer = hub.request(method: method, path: path, headers: headers, body: body, limit: limit)
      if answer.status != 0 {
        heard()
        return answer
      }
      let stopped = going.withLock { going in
        let took = Self.seconds(began)
        going.tries.append((Self.isFresh(going) ? "new" : "kept") + " connection " + String(format: "%.1f s", took))
        // Yo stood still meanwhile (in the background): that time does not count.
        if took > limit + Self.still { going.since = .now }
        if Self.seconds(going.since) >= all + more { return true }
        anew(&going)
        return false
      }
      return stopped ? stop() : answer
    }
  }

  private func heard() { going.withLock { ($0.silent, $0.since) = (nil, .now) } }

  /// `cut: `: the core does not ask again.
  private func stop() -> HttpResult {
    let told: String? = going.withLock { going in
      guard !going.over else { return nil }
      going.over = true
      return "\(step): no answer in \(Int(Self.seconds(going.since))) s (\(going.tries.joined(separator: ", ")))"
    }
    if let told { gaveUp(told) }
    return HttpResult(status: 0, body: Data(), error: "cut: no answer in time", headers: [])
  }
}
