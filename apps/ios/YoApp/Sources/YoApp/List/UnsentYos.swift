// The Yos that are not with the core, by their bar, each under a number of its own for as long as it exists: the core
// saves it with the Yo, so whatever ends in between, none goes twice (`Inbox.send`). As Android's `UnsentYos`.
import Foundation

/// A bar's either wait (they go by themselves) or ask ("Not Sent · Tap to Retry"). Only what is on the disk waits: what
/// could not be written is gone with the app, so its bar asks at once. And what this phone itself is in the way of (its
/// clock, its storage full) waits a day, for a group three, then its bar asks too.
///
/// One file, one write for all that belongs together. Not the defaults: they never tell what did not reach the disk.
@MainActor final class UnsentYos {
  private struct Bar: Codable, Equatable {
    /// Oldest first.
    var numbers: [String] = []
    var waits = true
    /// Since when this phone is in the way of them.
    var phone: Date?
    /// Whom they go to (`Friend.target`).
    var target = ""
  }
  private struct Saved: Codable {
    let account: String
    let bars: [String: Bar]
  }
  /// Whose they are. What another account left (Yo ended in its sign-out) never goes from this one.
  var account: String? { didSet { if account != oldValue { (now, written, tried, since, noRoom) = (nil, [:], [], [:], []) } } }
  /// Nil: not read yet.
  private var now: [String: Bar]?
  private var written: [String: Bar] = [:]
  /// Since when there is each number of this process.
  private var since: [String: Date] = [:]
  /// Being sent again for a tap: their bars do not ask for one. Not saved.
  private var tried: Set<UUID> = []
  /// The bars that ask only as there was no room to keep theirs: they go by themselves once there is (`roomAgain`).
  private var noRoom: Set<String> = []
  /// The last write did not fit on the phone.
  private(set) var full = false
  /// The bars that ask changed.
  var changed: (Set<UUID>) -> Void = { _ in }

  private static var file: URL { .applicationSupportDirectory.appending(path: "Kept/yos.json") }
  /// Also for the one other small file that is to outlast a full phone (`ReportsOff`).
  static var reserve: Reserve { Reserve(folder: file.deletingLastPathComponent().appendingPathComponent("reserve")) }
  /// Before the phone is full.
  static func keepRoom() {
    _ = MediaStorage.directory("Kept")
    let reserve = reserve
    DispatchQueue.global(qos: .utility).async { reserve.fill() }
  }

  /// Before the first unlock nothing is read, and nothing written over it.
  private var bars: [String: Bar]? {
    if let now { return now }
    guard let account else { return nil }
    if FileManager.default.fileExists(atPath: Self.file.path) {
      guard let data = try? Data(contentsOf: Self.file) else { return nil }
      let kept = try? JSONDecoder().decode(Saved.self, from: data)
      written = kept?.account == account ? kept?.bars ?? [:] : [:]
    }
    now = written
    takeOld()
    tell()
    return now
  }

  /// What a build before kept in the defaults: how many, and the number of the first.
  private func takeOld() {
    let defaults = UserDefaults.standard
    guard let counts = defaults.dictionary(forKey: "yos.kept") as? [String: Int] else { return }
    let first = defaults.dictionary(forKey: "yos.kept.numbers") as? [String: String] ?? [:]
    _ = change { bars in
      for (bar, count) in counts where count > 0 && bars[bar] == nil {
        let had = first[bar].map { [$0] } ?? []
        bars[bar] = Bar(numbers: had + (had.count..<max(count, had.count)).map { _ in UUID().uuidString })
      }
    }
  }
  /// Once the file has them, never before.
  private func dropOld() {
    UserDefaults.standard.removeObject(forKey: "yos.kept")
    UserDefaults.standard.removeObject(forKey: "yos.kept.numbers")
  }

  /// Whether the disk has it.
  @discardableResult private func change(_ change: (inout [String: Bar]) -> Void) -> Bool {
    guard var bars, let account else { return false }
    change(&bars)
    now = bars
    defer { tell() }
    guard bars != written else { return true }
    do {
      if bars.isEmpty {
        if FileManager.default.fileExists(atPath: Self.file.path) { try FileManager.default.removeItem(at: Self.file) }
      } else {
        let data = try JSONEncoder().encode(Saved(account: account, bars: bars))
        _ = MediaStorage.directory("Kept")
        try Self.reserve.write {
          try data.write(to: Self.file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
      }
      (written, full) = (bars, false)
      since = since.filter { has in bars.values.contains { $0.numbers.contains(has.key) } }
      dropOld()
      return true
    } catch {
      full = StorageFullGate.isFull(error)
      return false
    }
  }

  private func tell() {
    changed(Set((now ?? [:]).filter { !$0.value.waits }.keys.compactMap(UUID.init)).subtracting(tried))
  }

  var isRead: Bool { bars != nil }
  private func numbers(_ bar: UUID) -> [String] { bars?[bar.uuidString]?.numbers ?? [] }
  func count(_ bar: UUID) -> Int { numbers(bar).count }
  func has(_ bar: UUID, _ number: String) -> Bool { numbers(bar).contains(number) }
  /// Every one of them, with its bar.
  var all: [(bar: UUID, number: String)] {
    (bars ?? [:]).flatMap { key, bar in UUID(uuidString: key).map { key in bar.numbers.map { (key, $0) } } ?? [] }
  }
  var targets: [UUID] { (bars ?? [:]).keys.compactMap(UUID.init) }
  /// Those that go by themselves.
  var waiting: [UUID] { (bars ?? [:]).filter(\.value.waits).keys.compactMap(UUID.init) }
  /// Whether something waits for this phone itself.
  var phoneInTheWay: Bool { now?.values.contains { $0.phone != nil } == true }

  /// The Yo `number` is not with the core; one held already stays the one. `phone`: this phone is what is in the way.
  /// True: it waits, and goes by itself; not where another failed before.
  func add(_ bar: UUID, to target: String, _ number: String, waits: Bool, phone: Bool = false, at time: Date = .now) -> Bool {
    keep(bar, phone: phone, at: time) { kept in
      kept.waits = waits && (kept.waits || kept.numbers.isEmpty)
      if !kept.numbers.contains(number) {
        kept.numbers.append(number)
        since[number] = time
      }
      kept.target = target
    }
  }

  /// Under way for a while: from here on it goes though Yo ends. Not on the disk, its bar asks until it went.
  func hold(_ bar: UUID, to target: String, _ number: String) {
    guard !has(bar, number) else { return }
    since[number] = Date.now
    _ = keep(bar, phone: bars?[bar.uuidString]?.phone != nil, at: .now) { kept in
      kept.numbers.append(number)
      kept.target = target
    }
  }

  /// That one did not go. `waits`: it goes by itself; not where another failed meanwhile (`tapped`: all were tried, and
  /// the time `phone` may take begins anew). As `add`.
  func stays(_ bar: UUID, waits: Bool, tapped: Bool, phone: Bool = false, at time: Date = .now) -> Bool {
    guard count(bar) > 0 else { return waits }
    return keep(bar, phone: phone, at: time) { kept in
      if tapped { (kept.phone, kept.waits) = (nil, true) }
      if !waits { kept.waits = false }
    }
  }

  private func keep(_ bar: UUID, phone: Bool, at time: Date, _ how: (inout Bar) -> Void) -> Bool {
    let key = bar.uuidString
    let lackedRoom = noRoom.remove(key) != nil
    change { bars in
      var kept = bars[key] ?? Bar()
      if lackedRoom { kept.waits = true }
      how(&kept)
      if phone, kept.waits {
        let since = kept.phone.flatMap { $0 <= time ? $0 : nil } ?? time  // set back meanwhile: from now on
        kept.phone = since
        // As long as the core lets a Yo wait for a friend's new key, and one for a group's member (spec 3.3, 3.4).
        if time.timeIntervalSince(since) >= (kept.target.hasPrefix("group:") ? 3 : 1) * 86_400 { kept.waits = false }
      }
      if !phone || !kept.waits { kept.phone = nil }
      bars[key] = kept
    }
    guard let kept = now?[key], kept.waits else { return false }
    if Set(kept.numbers).isSubset(of: written[key]?.numbers ?? []) { return true }
    now?[key]?.waits = false
    now?[key]?.phone = nil
    if full { noRoom.insert(key) }
    tell()
    return false
  }

  /// There is room again: what only lacked it waits like any other, and goes by itself.
  func roomAgain() {
    for bar in noRoom.compactMap(UUID.init) where count(bar) > 0 { _ = keep(bar, phone: false, at: .now) { _ in } }
  }

  /// The number of the one that goes now. Nil: none is left, or they wait for a tap and this is none.
  func begin(_ bar: UUID, tapped: Bool) -> String? {
    guard let kept = bars?[bar.uuidString], tapped || kept.waits else { return nil }
    return kept.numbers.first
  }

  /// That one is over: the core has it, or it never goes.
  func done(_ bar: UUID, _ number: String) {
    guard has(bar, number) else { return }
    change { bars in
      bars[bar.uuidString]?.numbers.removeAll { $0 == number }
      bars[bar.uuidString]?.phone = nil
      if bars[bar.uuidString]?.numbers.isEmpty == true { bars[bar.uuidString] = nil }
    }
  }

  /// The disk has none any more that is over. To be asked before a new number is taken: the core forgets old ones then, and
  /// one read back after that would go a second time. False: it can not be written now, and one of them is that old.
  func settled(at time: Date = .now) -> Bool {
    let there = Set(all.map(\.number))
    let over = Set(written.values.flatMap(\.numbers)).subtracting(there)
    if over.isEmpty || change({ _ in }) { return true }
    // The core knows a number for an hour at least.
    return over.allSatisfy { since[$0].map { (0..<50 * 60).contains(time.timeIntervalSince($0)) } ?? false }
  }

  func trying(_ bar: UUID, _ on: Bool) {
    if on { tried.insert(bar) } else { tried.remove(bar) }
    tell()
  }

  /// None go there any more.
  func drop(_ gone: (UUID, String) -> Bool) {
    change { bars in bars = bars.filter { key, bar in UUID(uuidString: key).map { !gone($0, bar.target) } ?? false } }
  }

  /// Signed out: off the disk at once, also what did not read.
  func clear() {
    account = nil
    try? FileManager.default.removeItem(at: Self.file)
    dropOld()
    tell()
  }
}
