import Foundation

/// Background time for what the person sent before leaving Yo: a Yo, a photo or video on its way or under its undo ring
/// goes on for as long as iOS gives (about 30 s), instead of standing still from the first seconds on. Asked for as the
/// send begins, still in front: once Yo is left iOS may refuse it. It only keeps the process up. It holds nothing of the
/// shared storage: each turn there and each access to the database has background time of its own and is taken back at its
/// end (`SharedAccess.hold`, `StateAccessTime`), so iOS never suspends Yo with a lock (0xdead10cc). Given back `spare`
/// seconds before it runs out, without cutting anything off: a Yo has its number and a photo is on the disk, so what iOS
/// stops half way goes on, or goes again, at the return, and is there once.
@MainActor
final class SendTime {
  static let shared = SendTime()

  /// UIKit's part (`YoApp`), another one in tests/send-time.sh.
  struct System {
    /// The task's number; nil: iOS gives no time now. The closure: the time is over, this instant.
    var begin: (@escaping @MainActor () -> Void) -> Int?
    var end: (Int) -> Void
    /// Seconds left in the background.
    var left: () -> Double
  }
  var system: System?
  private let spare: Double, look: Double
  private var sends = 0
  private var away = false
  private var task: Int?
  private var watch: Task<Void, Never>?

  init(spare: Double = 5, look: Double = 1) { (self.spare, self.look) = (spare, look) }

  func during<T>(_ work: @MainActor () async throws -> T) async rethrows -> T {
    let over = keep()
    defer { over() }
    return try await work()
  }
  /// From this instant until what it returns is called, once.
  func keep() -> @MainActor () -> Void {
    sends += 1
    hold()
    return { [self] in
      sends -= 1
      if sends == 0 { release() }
    }
  }

  /// From here on the time runs.
  func left() {
    guard !away else { return }
    away = true
    if sends > 0 { hold() }
  }
  func back() {
    away = false
    watch?.cancel()
    watch = nil
    // Given back before it ran out: for the next time.
    if sends > 0 { hold() }
  }

  private func hold() {
    if task == nil { begin() }
    guard away, task != nil, watch == nil else { return }
    watch = Task { [weak self, look, spare] in
      while !Task.isCancelled {
        guard let self, let system = self.system else { return }
        if system.left() <= spare { return self.release() }
        try? await Task.sleep(for: .seconds(look))
      }
    }
  }

  private func begin() {
    guard let system else { return }
    var over = false
    let begun = system.begin { [weak self] in
      over = true
      self?.release()
    }
    guard let begun else { return }
    // Over before it was even here.
    guard !over else { return system.end(begun) }
    task = begun
  }

  private func release() {
    watch?.cancel()
    watch = nil
    guard let ended = task else { return }
    task = nil
    system?.end(ended)
  }
}
