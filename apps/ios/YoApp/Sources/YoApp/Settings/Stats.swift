// Statistics: how many Yos went and came, counted on this iPhone only (the hub keeps no counts, spec 1), and the
// friend with the most. Gone with the account on Sign Out or Delete Account.
import Foundation
import YoCore

@MainActor
enum Stats {
  private static let defaults = UserDefaults.standard
  private static let writes = DispatchQueue(label: "yo.stats", qos: .utility)

  static var byFriend: [String: Int] { defaults.dictionary(forKey: "stats.friends") as? [String: Int] ?? [:] }

  /// A Yo the hub took from the list (or the media outbox): counted, its time when the send returned.
  static func sentYo(to friend: String, at: Date = .now) {
    writes.async {
      count("stats.sent", friend)
      stamp("stats.lastSent", friend, at: at)
    }
  }
  /// A Yo that went from outside the list (a widget, the Action button, a Shortcut, Siri, the share sheet, the Watch,
  /// another device of this account): its time only, when it went, however late the list hears of it.
  static func sent(to friend: String, at: Date) {
    writes.async { stamp("stats.lastSent", friend, at: at) }
  }
  /// Each id once, also by the process after: a Yo the core could not note as shown (the phone's storage full) comes
  /// again after a restart (2UHdwJrcvx).
  static func receivedYos(from friend: String, _ ids: [String]) {
    writes.async {
      let defaults = UserDefaults.standard
      var counted = CountedYos(defaults.stringArray(forKey: "stats.counted") ?? [])
      let new = counted.new(ids)
      guard new > 0 else { return }
      count("stats.received", friend, new)
      defaults.set(counted.ids, forKey: "stats.counted")
    }
  }
  /// A Yo from `friend` taken here: its own time (the sender's `sent_at`), not the taking's, which may be hours later
  /// (pushed while Yo was closed, taken on opening).
  static func received(from friend: String, at: Date) {
    writes.async { stamp("stats.lastReceived", friend, at: at) }
  }

  /// For a bar's menu, by name as the counts.
  static func lastSent(to friend: String) -> Date? { last("stats.lastSent", friend) }
  static func lastReceived(from friend: String) -> Date? { last("stats.lastReceived", friend) }

  /// A group renamed (here or by a member): its counts and last Yos go with it, keyed by name as they are.
  static func renamed(from old: String, to new: String) {
    guard old != new else { return }
    writes.async {
      let defaults = UserDefaults.standard
      var friends = defaults.dictionary(forKey: "stats.friends") as? [String: Int] ?? [:]
      if let n = friends.removeValue(forKey: old) {
        friends[new, default: 0] += n
        defaults.set(friends, forKey: "stats.friends")
      }
      for key in ["stats.lastSent", "stats.lastReceived"] {
        var times = defaults.dictionary(forKey: key) as? [String: Double] ?? [:]
        guard let time = times.removeValue(forKey: old) else { continue }
        times[new] = max(time, times[new] ?? 0)
        defaults.set(times, forKey: key)
      }
    }
  }

  /// A new bar whose name another one had: it begins without that one's counts and last Yos.
  static func forget(_ name: String) {
    writes.async {
      let defaults = UserDefaults.standard
      for key in ["stats.friends", "stats.lastSent", "stats.lastReceived"] {
        guard var kept = defaults.dictionary(forKey: key), kept.removeValue(forKey: name) != nil else { continue }
        defaults.set(kept, forKey: key)
      }
    }
  }

  static func reset() {
    writes.async {
      for key in ["stats.sent", "stats.received", "stats.friends", "stats.lastSent", "stats.lastReceived", "stats.counted"] {
        UserDefaults.standard.removeObject(forKey: key)
      }
    }
  }

  /// Never past now (a sender's clock ahead), never back (an older Yo taken late): productLastYoNoted.
  nonisolated private static func stamp(_ key: String, _ friend: String, at: Date) {
    let defaults = UserDefaults.standard
    var times = defaults.dictionary(forKey: key) as? [String: Double] ?? [:]
    func ms(_ seconds: Double) -> Int64 { Int64(min(max(seconds * 1000, 0), 1e15)) }  // never traps on a bad time
    let noted = productLastYoNoted(
      notedMs: times[friend].map(ms), atMs: ms(at.timeIntervalSince1970), nowMs: ms(Date.now.timeIntervalSince1970))
    times[friend] = Double(noted) / 1000
    defaults.set(times, forKey: key)
  }

  private static func last(_ key: String, _ friend: String) -> Date? {
    (defaults.dictionary(forKey: key) as? [String: Double])?[friend].map { Date(timeIntervalSince1970: $0) }
  }

  nonisolated private static func count(_ key: String, _ friend: String, _ n: Int = 1) {
    let defaults = UserDefaults.standard
    var friends = defaults.dictionary(forKey: "stats.friends") as? [String: Int] ?? [:]
    friends[friend, default: 0] += n
    defaults.set(friends, forKey: "stats.friends")
    defaults.set(defaults.integer(forKey: key) + n, forKey: key)
  }
}

/// The newest Yos that are in the count.
struct CountedYos {
  private(set) var ids: [String]
  init(_ ids: [String]) { self.ids = ids }
  /// How many of these are not in it yet.
  mutating func new(_ more: [String]) -> Int {
    var known = Set(ids)
    let new = more.filter { known.insert($0).inserted }
    ids = (ids + new).suffix(500)
    return new.count
  }
}

/// File bytes in both writable containers, counted on a utility thread.
struct LocalStorageUsage: Sendable {
  var total: Int64 = 0

  static func load() async -> Self {
    await Task.detached(priority: .utility) { scan() }.value
  }

  private static func scan() -> Self {
      var roots = [URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)]
      if let group = ShareBridge.container { roots.append(group) }
      var result = Self()
      var seen = Set<String>()
      for root in roots {
        guard let files = FileManager.default.enumerator(
          at: root, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey], options: [.skipsPackageDescendants])
        else { continue }
        for case let file as URL in files {
          guard seen.insert(file.standardizedFileURL.path).inserted,
            let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
            values.isRegularFile == true
          else { continue }
          result.total += Int64(values.fileSize ?? 0)
        }
      }
      return result
  }

  static func formatted(_ bytes: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
  }
}
