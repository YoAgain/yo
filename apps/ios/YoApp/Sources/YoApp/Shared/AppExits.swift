import Foundation

/// Why iOS ended Yo, as MetricKit counts it a day (`MXAppExitMetric`): a crash report of a process killed (10/0/9) names
/// no reason, and this one does. Numbers alone, and faults alone: any report counts against the phone in the admin
/// page's Error-free, one marked expected too. So nothing is told of an ordinary end (closed by the person, memory given
/// to other apps in the background), nor of a crash, which has its own report ("abnormal", bad access).
enum AppExits {
  struct Exit: Equatable { let place: String, code: String, count: Int }

  private static let faults: Set = ["watchdog", "memory limit", "cpu limit", "locked file", "background task"]

  /// `counts`: by reason, as counted in the front or behind.
  static func told(_ counts: [String: Int], front: Bool) -> [Exit] {
    counts.filter { $0.value > 0 && faults.contains($0.key) }.sorted { $0.key < $1.key }.map {
      Exit(place: front ? "in front" : "in the background", code: $0.key, count: $0.value)
    }
  }

  /// What a fault's report says of a turn the app ended in (`SharedAccess.endedNote`), only where they surely belong
  /// together: one fault in the payload's time and one such end of the app (an extension's is not counted here), and no
  /// other end it could have been (`all`), also beside a locked file: other locks than the turn's end the app so, and
  /// leave no note. A wrong trace is worse than none.
  static func detail(_ notes: [String], of app: String, told: [Exit], all: Int, from: Date, to: Date) -> String {
    guard told.count == 1, let fault = told.first, fault.count == 1, all == 1 else { return "" }
    let ends = notes.compactMap(parsed).filter { $0.at >= from && $0.at <= to && $0.who.hasPrefix(app + " at ") }
    return ends.count == 1 ? "ended in its turn: \(ends[0].who)" : ""
  }

  /// Which process a crash report is of, and MetricKit's time for it: a killed extension has no frame of Yo's.
  static func crashed(_ bundle: String, from: Date, to: Date) -> String {
    let stamp = Date.ISO8601FormatStyle()
    return "\(bundle), \(from.formatted(stamp)) to \(to.formatted(stamp))"
  }

  /// The notes still to come up: those of a time not told yet.
  static func left(_ notes: [String], after told: Date) -> [String] {
    notes.filter { note in parsed(note).map { $0.at > told } ?? false }
  }

  private static func parsed(_ note: String) -> (at: Date, who: String)? {
    let parts = note.split(separator: " ", maxSplits: 1)
    guard parts.count == 2, let at = TimeInterval(parts[0]) else { return nil }
    return (Date(timeIntervalSince1970: at), String(parts[1]))
  }
}
