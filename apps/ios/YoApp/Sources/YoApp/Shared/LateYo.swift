// Yos from outside the app (Siri, a widget, the Action button) that iOS cut off while they were sent: each is kept in
// the App Group from before its first try, so the app sends it later, once (the core's `OneSend`), or it is told.
import Foundation
import YoCore

/// One tap. Where it stands is its file's extension, so every step is one rename, seen by every process. Cut off there:
///
///     step    outbox    island  notice planned                    the app, opened within ten minutes
///     due     not in it "Yo?"   "No Yo to lina", send it again    sends it
///     going   unknown   "Yo?"   "Yo to lina?", may not have gone  never sends it, leaves the notice
///     queued  has it    sent    "Yo to lina?", open Yo            its outbox sends it, then takes the notice back
///     none    (over)    as it ended                               nothing
///
/// `going` stays unsure for good: an outbox empty after a sync says as little (gone with it, or never in it).
///
/// Not cut off, but failed once `queued` (`YoSend.sendNow`):
///
///     error             outbox                                   told as
///     Held              has it, until their new key is confirmed "Yo to lina?", confirm the key
///     Outdated          has it, until they update                "Yo to lina?", goes once they do
///     Refused, NotOnYo  dropped it: refused for good             not sent, why
///     Blocked           holds it as long as they are blocked     not sent, blocked (by this person, meanwhile)
///     Replaced          never goes, this phone is out            not sent
///     any other (later, State, Protocol)  has it, or it went     sent, and as `queued` above
///
/// `Closed` never comes then, nor does the turn's end: the core answers that it is queued.
final class LateYo: OneSend, @unchecked Sendable {
  /// How long after the tap a Yo may still go: later it would say "now" about a moment long gone, so it is told
  /// instead ("No Yo to lina").
  static let sendFor: TimeInterval = 10 * 60

  enum Step: String, CaseIterable {
    /// To be sent.
    case due
    /// Being queued, the turn held: over in milliseconds, or, where it cannot go in steps (`sendOnce`), once the hub
    /// answered. Found so later, its process ended in them or the core failed; whether the outbox has it nobody knows,
    /// so it is never sent again.
    case going
    /// In the core's saved outbox: the app's next sync sends it, as any Yo without a network.
    case queued
  }

  struct Tap: Codable, Equatable {
    var id = UUID().uuidString
    let to: String
    let owner: String
    /// As the list showed it.
    let name: String
    let back: Bool
    let at: Date
  }

  let tap: Tap
  private let folder: URL
  private let now: @Sendable () -> Date

  private init(_ tap: Tap, in folder: URL, now: @escaping @Sendable () -> Date) {
    (self.tap, self.folder, self.now) = (tap, folder, now)
  }

  private func file(_ step: Step) -> URL { folder.appendingPathComponent("\(tap.id).\(step.rawValue)") }
  private var toldFile: URL { folder.appendingPathComponent("\(tap.id).told") }
  private func has(_ file: URL) -> Bool { FileManager.default.fileExists(atPath: file.path) }

  private func move(_ from: Step, _ to: Step) -> Bool {
    guard rename(file(from).path, file(to).path) == 0 else { return false }
    told = false  // what was told is about the step before
    return true
  }

  /// Nil when it cannot be kept (no room on the disk): the Yo is then sent as ever, without a second chance.
  static func keep(_ tap: Tap, in folder: URL, now: @escaping @Sendable () -> Date = { Date() }) -> LateYo? {
    let late = LateYo(tap, in: folder, now: now)
    do {
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      #if os(iOS)
      let options: Data.WritingOptions = [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
      #else
      let options: Data.WritingOptions = .atomic
      #endif
      try JSONEncoder().encode(tap).write(to: late.file(.due), options: options)
      return late
    } catch {
      return nil
    }
  }

  /// Those kept, oldest first.
  static func all(in folder: URL, now: @escaping @Sendable () -> Date = { Date() }) -> [LateYo] {
    let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
    return files.filter { Step(rawValue: $0.pathExtension) != nil }
      .compactMap { try? JSONDecoder().decode(Tap.self, from: Data(contentsOf: $0)) }
      .map { LateYo($0, in: folder, now: now) }
      .sorted { $0.tap.at < $1.tap.at }
  }

  /// Nil: done with.
  var step: Step? { Step.allCases.first { has(file($0)) } }

  /// Until when it may go.
  var until: Date { tap.at.addingTimeInterval(Self.sendFor) }
  /// Also with the clock set back since the tap: then nobody knows how old it is.
  var over: Bool { now() >= until || now() < tap.at.addingTimeInterval(-Self.sendFor) }

  /// The notification for this step is on its way (or was shown): not a second one.
  var told: Bool {
    get { has(toldFile) }
    set {
      if newValue { try? Data().write(to: toldFile) } else { try? FileManager.default.removeItem(at: toldFile) }
    }
  }

  func take() -> Bool { !over && move(.due, .going) }
  func putBack() { _ = move(.going, .due) }
  func queued() { _ = move(.going, .queued) }

  /// Nothing of any stays, also what older versions left.
  static func clear(_ folder: URL) { try? FileManager.default.removeItem(at: folder) }

  /// Sent, or told as not sent: nothing of it stays.
  func done() {
    for step in Step.allCases { try? FileManager.default.removeItem(at: file(step)) }
    told = false
  }
}