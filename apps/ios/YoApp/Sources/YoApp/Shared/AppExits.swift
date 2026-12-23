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

  /// The last process that ended in its turn (`SharedAccess.endedNote`), as a detail of a fault told soon after.
  static func detail(_ note: String?, day: Int) -> String {
    guard let parts = note?.split(separator: " ", maxSplits: 1), parts.count == 2, let then = Int(parts[0]),
      (0...2).contains(day - then) else { return "" }
    return "last ended in its turn: \(parts[1])"
  }
}
