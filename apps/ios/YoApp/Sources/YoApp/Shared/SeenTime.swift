import Foundation

/// A banner's few seconds, counted only while Yo is on the screen: left before they are over, it stands there in full
/// again on the way back, so nobody misses that something did not go (issue #75). As Android's `showSeen`.
@MainActor final class SeenTime {
  private let length: Duration
  private var seen: Bool
  private var over: (@MainActor () -> Void)?
  private var task: Task<Void, Never>?

  init(_ length: Duration, seen: Bool) {
    self.length = length
    self.seen = seen
  }

  /// A time runs, or waits for Yo to come to the screen.
  var runs: Bool { over != nil }

  func start(_ over: @escaping @MainActor () -> Void) {
    stop()
    self.over = over
    if seen { run() }
  }

  func stop() {
    task?.cancel()
    task = nil
    over = nil
  }

  func onScreen(_ now: Bool) {
    guard now != seen else { return }
    seen = now
    task?.cancel()
    task = nil
    if now, runs { run() }
  }

  private func run() {
    task = Task { [length] in
      try? await Task.sleep(for: length)
      guard !Task.isCancelled else { return }
      let over = self.over
      stop()
      over?()
    }
  }
}
