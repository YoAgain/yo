import Foundation

/// One silent notification, 15 minutes after Yo was left, when something of one's own still waits here: "Yo Not Sent Yet".
/// Only for what the app alone sends (`MediaOutbox`, `UnsentYos`), and goes by itself once Yo is open. A false one is worse
/// than none, and nothing of Yo runs as iOS shows it: so there is never one planned while a Yo may be on its way. It is
/// taken back, and seen to be gone, before each try, and planned again only after one that failed for certain; whatever
/// ends Yo in between leaves none. A photo's upload is no such try: without its Yo nobody has it. What the core's outbox
/// has is left out: the share sheet, widgets and Siri send that too.
@MainActor
final class NotSentYet {
  static let shared = NotSentYet()

  /// UserNotifications' part (`YoApp`), another one in tests/not-sent-yet.sh.
  struct System {
    var plan: (_ seconds: TimeInterval) async -> Void
    var planned: () async -> Bool
    /// Also one that is shown.
    var remove: () -> Void
    /// Background time for one look (milliseconds), and its end.
    var hold: () -> () -> Void = { {} }
  }
  var system: System?
  /// What waits, by its id, whatever of it is certain (`isSure`). Nil: not read yet, nobody knows.
  var waiting: [() -> Set<String>?] = []

  private struct Record: Codable {
    var due: Date?
    /// Asked for, and not seen to be gone since.
    var planned = false
    /// iOS has it, and nobody began to take it back: gone after its time, it was shown.
    var there = false
    /// Those it is about.
    var ids: Set<String> = []
    /// Those one was shown for: never again.
    var told: Set<String> = []
    /// How the last try ended, for the next start too: it failed for certain (true), or it began and nobody knows (false).
    var tries: [String: Bool] = [:]
  }
  private let file: URL
  private let after: TimeInterval, patience: Double
  private let now: () -> Date
  private var record = Record()
  private var read = false
  /// Nothing is known of one planned before.
  private var unknown = false
  private var away = true
  /// In front since this process began: what waits was looked at.
  private var opened = false
  private var sending = 0
  /// The one planned is for a time before the last.
  private var stale = false
  /// The answer to one was lost: nobody knows, for good.
  private var lost: Set<String> = []
  private var work: Task<Void, Never>?
  private var due = 0

  init(
    file: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
      .appendingPathComponent("Kept/not-sent-yet.json"),
    after: TimeInterval = 15 * 60, patience: Double = 2, now: @escaping () -> Date = { .now }
  ) {
    (self.file, self.after, self.patience, self.now) = (file, after, patience, now)
  }

  /// Not on its way, by its last try. `untried`: what it says without one.
  func isSure(_ id: String, untried: Bool = false) -> Bool {
    load()
    return read && (record.tries[id] ?? untried) && !lost.contains(id)
  }

  // A try of a Yo

  /// Returns once no notification can come any more. At once in front.
  func before(_ id: String) async {
    sending += 1
    // On the disk before it goes: Yo may end in it. In front only what was there as failed.
    load()
    if away || record.tries[id] != nil { change { $0.tries[id] = false } } else { record.tries[id] = false }
    if maybePlanned || work != nil { await look().value }
  }
  /// `certain`: it failed, and nothing of it left the phone unanswered.
  func tried(_ id: String, failed certain: Bool?) {
    sending -= 1
    switch certain {
    case true?: change { $0.tries[id] = true }
    case false?: lost.insert(id)
    case nil: if record.tries[id] != nil { change { $0.tries[id] = nil } }
    }
    if away { look() }
  }

  // The app

  /// Yo began, perhaps in the background after iOS had ended it: what is planned or shown is looked at anew.
  func began() { if maybePlanned { look() } }
  func left() {
    guard !away || !opened else { return }
    away = true
    if opened {
      stale = maybePlanned
      change { $0.due = now() + after }
    }
    look()
  }
  func back() {
    (away, opened) = (false, true)
    if maybePlanned { look() }
  }
  /// What waits changed.
  func changed() { if away { look() } }
  /// Signed out, or another account.
  func forget() {
    lost = []
    change { $0 = Record() }
    system?.remove()
    // One asked for just now comes after that.
    if let work { Task { await work.value; if !record.planned { system?.remove() } } }
  }

  /// One may be there, planned or shown.
  private var maybePlanned: Bool {
    load()
    return record.planned || unknown
  }

  private func load() {
    guard !read else { return }
    guard FileManager.default.fileExists(atPath: file.path) else { return (read, unknown) = (true, true) }
    // Not readable before the first unlock: then nothing is planned, and nothing sent either.
    guard let data = try? Data(contentsOf: file) else { return }
    if let there = try? JSONDecoder().decode(Record.self, from: data) { record = there } else { unknown = true }
    read = true
  }

  /// False: it is not on the disk.
  @discardableResult private func change(_ change: (inout Record) -> Void) -> Bool {
    load()
    change(&record)
    guard read else { return false }
    do {
      guard record.due != nil || !record.tries.isEmpty || record.planned else {
        if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
        return true
      }
      try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
      #if os(iOS)
      try JSONEncoder().encode(record).write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
      #else
      try JSONEncoder().encode(record).write(to: file, options: .atomic)
      #endif
      return true
    } catch {
      // What is there may say that one failed which goes now: rather nothing.
      try? FileManager.default.removeItem(at: file)
      return false
    }
  }

  /// One look at a time, each at what is so by then.
  @discardableResult private func look() -> Task<Void, Never> {
    let before = work
    due += 1
    let mine = due
    // Asked for here, not in the task: iOS may stop Yo before that begins.
    let over = system?.hold()
    let next = Task { @MainActor in
      await before?.value
      await self.settle()
      over?()
      if mine == self.due { self.work = nil }
    }
    work = next
    return next
  }

  /// Nil: as it is.
  private var wanted: Set<String>? {
    guard away, sending == 0, record.due != nil else { return [] }
    var all: Set<String> = []
    for part in waiting {
      guard let part = part() else { return nil }
      all.formUnion(part)
    }
    all.subtract(record.told.union(lost))
    // Woken in the background, nobody looked at what waits: only what was known as Yo was left.
    return opened ? all : all.intersection(record.ids)
  }

  private func settle() async {
    load()
    guard read, let system else { return }
    if stale { await takeBack(system) }
    stale = false
    if unknown {
      system.remove()
      unknown = false
    }
    guard let ids = wanted else { return }
    if ids.isEmpty {
      guard record.planned else { return }
      await takeBack(system)
    } else if record.planned {
      if record.ids != ids { change { $0.ids = ids } }
    } else {
      // On the disk first: one nobody knows of would never be taken back.
      guard change({ ($0.planned, $0.there, $0.ids) = (true, false, ids) }), let due = record.due else {
        record.planned = false
        return
      }
      if await within({ await system.plan(max(1, due.timeIntervalSince(self.now()))); return true }) == true {
        change { $0.there = true }
      }
    }
  }

  private func takeBack(_ system: System) async {
    let there = await within { await system.planned() }
    // Neither planned any more nor too early: it was shown. Else Yo may end from here on, and it never was.
    let shown = record.there && there != true && record.due.map { now() >= $0 } == true
    if record.there { change { if shown { $0.told.formUnion($0.ids) }; $0.there = false } }
    system.remove()
    let gone = await within {
      while await system.planned() { try? await Task.sleep(for: .milliseconds(20)); system.remove() }
      return true
    }
    // Else it is looked at again with the next one.
    if gone == true { change { $0.planned = false } }
  }

  /// iOS answers in milliseconds; should it not, a Yo does not wait for good. Nil: no answer.
  private func within(_ work: @escaping @MainActor () async -> Bool) async -> Bool? {
    await withCheckedContinuation { done in
      var over = false
      let asked = Task { @MainActor in
        let answer = await work()
        if !over { over = true; done.resume(returning: answer) }
      }
      Task { @MainActor in
        try? await Task.sleep(for: .seconds(patience))
        if !over { over = true; asked.cancel(); done.resume(returning: nil) }
      }
    }
  }
}
