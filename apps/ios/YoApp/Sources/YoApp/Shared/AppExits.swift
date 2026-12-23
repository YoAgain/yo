import Foundation

/// Why iOS ended Yo, as MetricKit counts it a day (`MXAppExitMetric`): a crash report of a process killed (10/0/9) names
/// no reason, and this one does. Numbers alone. Not told: an ordinary end, memory given to other apps in the background
/// (every app's end sooner or later), and what comes as a crash report of its own (bad access, illegal instruction).
enum AppExits {
  struct Exit: Equatable { let place: String, code: String, count: Int, expected: Bool }

  /// `counts`: by reason, as counted in the front or behind. An "abnormal" end has its crash report beside it.
  static func told(_ counts: [String: Int], front: Bool) -> [Exit] {
    counts.filter { $0.value > 0 }.sorted { $0.key < $1.key }.map {
      Exit(place: front ? "in front" : "in the background", code: $0.key, count: $0.value, expected: $0.key == "abnormal")
    }
  }
}
