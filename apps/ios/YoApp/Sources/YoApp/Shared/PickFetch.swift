// One photo or video on its way out of Photos, for the library's pick and the share sheet. What is only in iCloud the
// iPhone downloads first, which takes as long as it takes: so it says how far it is, and that nothing moves any more.
// No UIKit here, so apps/ios/tests/pick-fetch.sh runs it on Linux.
import Foundation

enum PickProgress: Equatable, Sendable {
  /// Coming; how much of it is here, where Photos says so.
  case loading(Double?)
  /// Nothing moved for `PickFetch.quiet`. It still comes should it move again.
  case quiet(Double?)

  var fraction: Double? {
    switch self {
    case .loading(let part), .quiet(let part): part
    }
  }
}

enum PickFetch {
  /// Without any step for so long, it is said.
  static let quiet = 20.0

  struct NotDelivered: Error {}

  /// Asks for the file; answers once, with a copy of the caller's own (nil: there is none).
  typealias Start = @Sendable (_ done: @escaping @Sendable (URL?) -> Void) -> Progress

  /// The file, however long it takes, or `NotDelivered`; cancelled, at once `CancellationError`, though the source never
  /// answers. A file that comes after that is removed. `limit`: seconds after which it is given up.
  static func file(
    quiet: Double = quiet, every: Double = 0.2, limit: Double? = nil,
    report: @escaping @Sendable (PickProgress) -> Void = { _ in }, _ start: Start
  ) async throws -> URL {
    let answer = Answer()
    let progress = start { answer.give($0) }
    let watch = Task.detached {
      let began = ContinuousClock.now
      var moved = began
      var part = Self.part(of: progress)
      var said: PickProgress?
      while !Task.isCancelled {
        let now = ContinuousClock.now
        let next = Self.part(of: progress)
        if next != part { (part, moved) = (next, now) }
        let shown = part.map { ($0 * 100).rounded(.down) / 100 }
        let word: PickProgress = moved.duration(to: now) >= .seconds(quiet) ? .quiet(shown) : .loading(shown)
        if word != said { report(word) }
        said = word
        if let limit, began.duration(to: now) >= .seconds(limit) {
          progress.cancel()
          return answer.give(nil)
        }
        try? await Task.sleep(for: .seconds(every))
      }
    }
    defer { watch.cancel() }
    let file = await withTaskCancellationHandler { await answer.value() } onCancel: {
      progress.cancel()
      answer.give(nil)
    }
    if let file { return file }
    try Task.checkCancellation()
    throw NotDelivered()
  }

  /// What was asked for and is not here as it all ends: each asked for once more, all at the same time, so one that hangs
  /// (iCloud) holds up neither the others nor what is ready. After `limit` seconds nil stands for each that did not come.
  /// Also in a task cancelled already.
  static func last(_ starts: [Start], limit: Double = 3) async -> [URL?] {
    let asked = starts.map { start in Task { try? await file(limit: limit, start) } }
    var files: [URL?] = []
    for one in asked { files.append(await one.value) }
    return files
  }

  /// Nil while there is nothing to tell: many sources go from nothing to all.
  private static func part(of progress: Progress) -> Double? {
    let part = progress.fractionCompleted
    return progress.isIndeterminate || part <= 0 ? nil : min(1, part)
  }

  /// The first answer counts; the file of a later one is removed.
  private final class Answer: @unchecked Sendable {
    private let lock = NSLock()
    private var given = false
    private var file: URL?
    private var waiting: CheckedContinuation<URL?, Never>?

    func give(_ url: URL?) {
      let (late, asked) = lock.withLock { () -> (Bool, CheckedContinuation<URL?, Never>?) in
        if given { return (true, nil) }
        (given, file) = (true, url)
        defer { waiting = nil }
        return (false, waiting)
      }
      if late, let url { try? FileManager.default.removeItem(at: url) }
      asked?.resume(returning: url)
    }

    func value() async -> URL? {
      await withCheckedContinuation { (done: CheckedContinuation<URL?, Never>) in
        let answered = lock.withLock { () -> Bool in
          if !given { waiting = done }
          return given
        }
        if answered { done.resume(returning: file) }
      }
    }
  }
}

/// What the camera's hint says of a pick that is not all here.
enum PickWords {
  enum One: Equatable, Sendable {
    /// `long`: for more than a moment, so it is worth a word.
    case coming(PickProgress, long: Bool)
    case here, failed
  }

  /// Left of the words.
  enum Mark: Equatable, Sendable {
    /// A ring, this far closed; nil: it turns.
    case ring(Double?)
    case warning
  }

  struct Said: Equatable, Sendable {
    let text: String
    let mark: Mark
    /// A tap on it loads again what did not come.
    var again = false
  }

  static func of(_ picks: [(one: One, video: Bool)]) -> Said? {
    let failed = picks.filter { $0.one == .failed }
    if !failed.isEmpty { return Said(text: "\(notLoaded(videos: failed.map(\.video))) · Try Again", mark: .warning, again: true) }
    let coming = picks.compactMap { pick -> (PickProgress, Bool)? in
      if case .coming(let progress, let long) = pick.one { (progress, long) } else { nil }
    }
    // Of all that is still coming; one of them without a number: none.
    let parts = coming.compactMap(\.0.fraction)
    let part = parts.isEmpty || parts.count < coming.count ? nil : parts.reduce(0, +) / Double(parts.count)
    if coming.contains(where: { if case .quiet = $0.0 { true } else { false } }) {
      return Said(text: stillLoading, mark: .ring(part), again: true)
    }
    guard coming.contains(where: \.1) else { return nil }
    let percent = part.map { " \(Int(($0 * 100).rounded(.down)))%" } ?? ""
    return Said(text: "Loading \(coming.count > 1 ? "\(coming.count) " : "")from Photos…\(percent)", mark: .ring(part))
  }

  static let stillLoading = "Still Loading from Photos · Try Again"

  static func notLoaded(videos: [Bool]) -> String { "Couldn’t Load \(count(videos))" }

  /// "1 photo couldn’t be sent", as `PhotoEncoding.unsentText`.
  static func unsent(videos: [Bool]) -> String { "\(count(videos).lowercased()) couldn’t be sent" }

  private static func count(_ videos: [Bool]) -> String {
    let what = videos.allSatisfy { $0 } ? "Video" : videos.contains(true) ? "Item" : "Photo"
    return "\(videos.count) \(what)\(videos.count == 1 ? "" : "s")"
  }
}

/// What was tapped to go and is not here yet: a mark each on the disk, so that the next start of Yo can say what did
/// not go should this one end before.
struct PickNotes: Sendable {
  let dir: URL

  /// What the share sheet was asked to send and did not get before it was gone, in the group's container for the app.
  static func lost(in container: URL) -> Self { Self(dir: container.appendingPathComponent("lost-picks")) }

  func add(_ id: UUID, video: Bool) {
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    try? Data().write(to: file(id, video))
  }

  func done(_ id: UUID) {
    for video in [false, true] { try? FileManager.default.removeItem(at: file(id, video)) }
  }

  /// What is left there, each told once: whether it is a video.
  func take() -> [Bool] {
    let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
    return files.compactMap { file in
      guard ["photo", "video"].contains(file.pathExtension) else { return nil }
      return (try? FileManager.default.removeItem(at: file)) == nil ? nil : file.pathExtension == "video"
    }
  }

  private func file(_ id: UUID, _ video: Bool) -> URL {
    dir.appendingPathComponent(id.uuidString).appendingPathExtension(video ? "video" : "photo")
  }
}
