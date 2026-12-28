// A stuck "Offline" as a problem report (StuckOffline): what the app did on its way to the hub just before, kept in
// memory, saved while the pill stays, sent once an episode is long or the app was ended in it. Facts of the code only:
// routes without ids, statuses, error classes, durations; never content, names or ids. No UIKit here (tests/).
import Foundation
import Synchronization

/// The last `capacity` events, and the hub requests under way (a stuck one never ends, so never shows as an event).
final class OfflineTrail: Sendable {
  struct Entry: Codable, Equatable, Sendable {
    let at: Date
    let text: String
  }

  private struct State {
    var entries: [Entry] = []
    var running: [Int: (since: Date, text: String)] = [:]
    var next = 0
  }

  let capacity: Int
  private let state = Mutex(State())
  private let clock: @Sendable () -> Date

  init(capacity: Int = 30, clock: @escaping @Sendable () -> Date = { Date() }) {
    self.capacity = capacity
    self.clock = clock
  }

  func note(_ text: String) {
    let entry = Entry(at: clock(), text: Self.clean(text))
    state.withLock { state in
      state.entries.append(entry)
      if state.entries.count > capacity { state.entries.removeFirst(state.entries.count - capacity) }
    }
  }

  /// A request starts: its token for `ended`.
  func started(_ text: String) -> Int {
    let since = clock()
    let text = Self.clean(text)
    return state.withLock { state in
      state.next += 1
      state.running[state.next] = (since, text)
      return state.next
    }
  }

  /// A request ended: one event with how long it took and how it ended.
  func ended(_ token: Int, _ outcome: String) {
    guard let request = state.withLock({ $0.running.removeValue(forKey: token) }) else { return }
    let seconds = clock().timeIntervalSince(request.since)
    note("\(request.text) → \(outcome) \(String(format: "%.1f", seconds)) s")
  }

  var entries: [Entry] { state.withLock { $0.entries } }

  /// The requests under way, longest first, as events of their start ("…": still waiting); the oldest 10 at most.
  var running: [Entry] {
    state.withLock {
      $0.running.values.sorted { $0.since < $1.since }.prefix(10).map { Entry(at: $0.since, text: $0.text + " …") }
    }
  }

  /// One line, short; never a separator of the report's text.
  static func clean(_ text: String) -> String {
    String(text.map { $0.isNewline ? " " : $0 }.prefix(120))
  }

  /// A hub route as the trail keeps it: the method and the first two parts of the path, the inbox's wait; never what
  /// follows (a blob's, user's or group's id) nor another query.
  static func route(_ method: String, _ path: String) -> String {
    let parts = path.split(separator: "?", maxSplits: 1)
    let base = parts.first.map { $0.split(separator: "/").prefix(2).joined(separator: "/") } ?? ""
    var route = "\(method) \(base)"
    if base == "v1/inbox", parts.count == 2,
      let wait = parts[1].split(separator: "&").first(where: { $0.hasPrefix("wait=") }) {
      route += " wait=" + wait.dropFirst(5).prefix { $0.isASCII && $0.isNumber }.prefix(4)
    }
    return route
  }
}

/// One "Offline" episode: when it began, how long it was on the screen, and whether it was reported while running.
/// Saved (`StuckOffline`) once on the screen past `saveAfter`, so a relaunch finds it.
struct OfflineEpisode: Codable, Equatable {
  var since: Date
  /// Seconds on the screen (the app in front), not counting time away.
  var shown: Double = 0
  var reported = false
  var opened = ""
  var network = ""
  var flags = ""
  var trail: [OfflineTrail.Entry] = []
  /// The requests under way when last saved: a stuck one never ends, so never shows in `trail`.
  var running: [OfflineTrail.Entry] = []

  static let saveAfter = 15.0
  static let reportAfter = 30.0
  static let tickMost = 6.0

  enum Action: Equatable { case save, report }

  /// `elapsed` more seconds passed with "Offline" on the screen: save past 15 s (each tick while it stays), report once
  /// past 30 s. One tick counts `tickMost` at most: a tick that spans a suspension counts no more than its own time.
  mutating func tick(_ elapsed: Double) -> [Action] {
    shown += min(max(0, elapsed), Self.tickMost)
    var actions: [Action] = []
    if shown >= Self.saveAfter { actions.append(.save) }
    if shown >= Self.reportAfter, !reported {
      reported = true
      actions.append(.report)
    }
    return actions
  }

  /// The phone has no network (flight mode, no reception): "Offline" is right, counted but no problem of Yo's.
  var noNetwork: Bool { network == "none" }

  /// Found saved at launch: the app ended (force-quit or killed) during an episode long enough to matter.
  var worthReportingAfterRelaunch: Bool { shown >= Self.saveAfter }

  /// The report's text: the facts on one line, then the trail, newest last, each with its age at `now`.
  func details(kind: String, now: Date, running: [OfflineTrail.Entry] = []) -> String {
    let stamp = Date.ISO8601FormatStyle(includingFractionalSeconds: false)
    var lines = ["\(kind): Offline \(Int(shown)) s on screen since \(since.formatted(stamp)) · opened: \(opened.isEmpty ? "?" : opened)"
      + " · network: \(network.isEmpty ? "?" : network)" + (flags.isEmpty ? "" : " · \(flags)")]
    for entry in trail { lines.append(String(format: "%7.1f s ", entry.at.timeIntervalSince(now)) + entry.text) }
    if !running.isEmpty {
      lines.append("under way:")
      for entry in running { lines.append(String(format: "%7.1f s ", entry.at.timeIntervalSince(now)) + entry.text) }
    }
    return lines.joined(separator: "\n")
  }
}

/// At most `perDay` reports in any 24 hours.
enum OfflineReportLimit {
  static let perDay = 3

  /// Whether one may go now; `sent` keeps only the last 24 hours (with this one added when allowed).
  static func allow(_ sent: inout [Date], now: Date) -> Bool {
    sent = sent.filter { now.timeIntervalSince($0) < 86_400 && $0 <= now }
    guard sent.count < perDay else { return false }
    sent.append(now)
    return true
  }
}
