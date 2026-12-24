import Foundation

/// How often the core sent one wrapped request (POST /v1/ohttp) and what became of each: a 400 inside an answer is the
/// hub refusing the same wrapping twice, or something else, and the report did not say which. Per thread, as the core
/// asks and is answered on one. Statuses and failure classes only, never a path, a name or an address.
enum OuterSends {
  private static let key = "yo.outerSends", ended = "yo.outerSends.ended"

  static func note(
    _ inner: String, node: Bool, status: UInt16, failure: String?, seconds: Double,
    at now: TimeInterval = ProcessInfo.processInfo.systemUptime
  ) {
    var kept = Thread.current.threadDictionary[key] as? [String] ?? []
    // The core sends again at once: later it is a request of its own, whose first one got no answer.
    let last = Thread.current.threadDictionary[ended] as? TimeInterval ?? 0
    if kept.first != inner || now - seconds - last > 1 { kept = [inner] }
    Thread.current.threadDictionary[ended] = now
    guard kept.count <= 6 else { return }
    kept.append((node ? "node" : "hub") + " " + (status > 0 ? "\(status)" : failure ?? "no answer") + " after " + span(seconds))
    Thread.current.threadDictionary[key] = kept
  }

  /// The sends of the request just answered, forgotten with it.
  static func take(_ inner: String) -> String {
    let kept = Thread.current.threadDictionary[key] as? [String] ?? []
    Thread.current.threadDictionary.removeObject(forKey: key)
    guard kept.first == inner, kept.count > 1 else { return "" }
    return "sends \(kept.count - 1): " + kept.dropFirst().joined(separator: ", ")
  }

  private static func span(_ seconds: Double) -> String {
    switch seconds {
    case ..<1: "under 1 s"
    case ..<10: "under 10 s"
    default: "10 s or more"
    }
  }
}
