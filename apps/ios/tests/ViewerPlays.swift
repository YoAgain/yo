// The stand-ins and checks of viewer-plays.sh.
import Foundation

enum Kind { case photo, video }
struct Arrival { let id: String; var pending: Kind?; var video: URL?; var file: URL? }
struct Time { let seconds: Double }
enum MediaType { case audio }
/// What the next player does: `after` it was told to play so many seconds it moves (nil: never).
final class AVPlayer {
  nonisolated(unsafe) static var after: Double? = 0.05
  nonisolated(unsafe) static var length = 0.3
  private let after = AVPlayer.after
  var isMuted = false
  private var ran = 0.0, since: Date?
  init(url: URL) {}
  /// iOS lets nothing play (a call).
  nonisolated(unsafe) static var refused = false
  func play() { if since == nil, !Self.refused { since = Date() } }
  func pause() { ran = currentTime().seconds; since = nil }
  func currentTime() -> Time {
    guard let after, let since else { return Time(seconds: ran) }
    return Time(seconds: ran + max(0, Date().timeIntervalSince(since) - after))
  }
}
struct AVURLAsset {
  enum Length { case duration }
  init(url: URL) {}
  func load(_: Length) async throws -> Time { Time(seconds: AVPlayer.length) }
  func loadTracks(withMediaType _: MediaType) async throws -> [Int] { [1] }
}
enum ViewerSound {
  /// How long the system takes to give the audio (nil: it never answers).
  nonisolated(unsafe) static var takes: Double? = 0
  static func take(_ done: @escaping @Sendable () -> Void = {}) {
    guard let takes else { return }
    Task { try? await Task.sleep(for: .seconds(takes)); done() }
  }
  static func giveBack() {}
}
enum Perf { static func timed<T>(_: String, _ work: () throws -> T) rethrows -> T { try work() } }
enum Haptic { enum Style { case light }; static func tap(_: Style) {} }
enum MediaFile { static let longestVideo = 10.0 }

@MainActor final class Viewer {
  let queue: [Arrival]
  let photoSeconds = 0.2
  var seen: [String] = [], closed = false
  /// Seconds after the opening at which each was counted.
  var at: [Double] = []
  let began = Date()
  var index = 0, round = 0, seconds: Double?, ran = 0.0, since: Date?
  var held = false, away = false, interrupted = false, muted = false, soundTrack = false, played = false, slow = false
  var player: AVPlayer?
  var full: Int?
  nonisolated static func fitted(_: URL) -> Int? { 1 }

  init(_ ids: String...) {
    queue = ids.map { Arrival(id: $0, video: $0.hasPrefix("v") ? URL(fileURLWithPath: "/\($0)") : nil) }
  }
  func shows(_ one: Arrival) { if !seen.contains(one.id) { seen.append(one.id); at.append(Date().timeIntervalSince(began)) } }
  func finished() { closed = true }

  /// SwiftUI's two tasks: ended and begun again as what they go by changes.
  func show(until: Double) async {
    var loading: Task<Void, Never>?, running: Task<Void, Never>?
    var loaded = -1, going = ""
    let end = Date() + until
    while !closed && Date() < end {
      if loaded != round { loaded = round; loading?.cancel(); loading = Task { await load() } }
      let now = "\(round) \(held) \(away) \(seconds != nil)"
      if going != now { going = now; running?.cancel(); running = Task { await run() } }
      try? await Task.sleep(for: .milliseconds(2))
    }
    loading?.cancel(); running?.cancel()
  }
}

func check(_ ok: Bool, _ what: String) { print(ok ? "ok   " : "FAILED", what); if !ok { failed = true } }
nonisolated(unsafe) var failed = false

@main struct Checks {
  @MainActor static func main() async {
    AVPlayer.after = 0.05
    var one = Viewer("v1", "p1", "v2")
    await one.show(until: 4)
    check(one.closed && one.seen == ["v1", "p1", "v2"], "several in a row, each seen, then closed: \(one.seen)")

    AVPlayer.after = 0.6
    one = Viewer("v1")
    await one.show(until: 4)
    check(one.seen == ["v1"] && one.at[0] >= 0.6, "seen once it moves, not before: \(one.at)")
    check(one.closed && one.ran == 0 && Date().timeIntervalSince(one.began) >= 0.85, "its whole length after that")

    AVPlayer.after = nil
    one = Viewer("v1", "p1")
    await one.show(until: 9)
    check(one.closed && one.seen == ["p1"], "one that never moves is passed by and stays unseen: \(one.seen)")

    one = Viewer("v1")
    let shown = Task { await one.show(until: 0.5) }
    await shown.value
    check(!one.closed && one.seen.isEmpty, "let go before it moves: it stays")

    one = Viewer("v1", "p1")
    let tapped = Task { await one.show(until: 0.6) }
    try? await Task.sleep(for: .milliseconds(200))
    one.leave(to: 1)
    await tapped.value
    check(one.seen == ["v1", "p1"], "tapped on before it moves: gone, as ever: \(one.seen)")

    AVPlayer.after = 0.05
    ViewerSound.takes = nil
    one = Viewer("v1")
    await one.show(until: 4)
    check(one.closed && one.seen == ["v1"], "audio that never answers does not hold it back: \(one.seen)")
    ViewerSound.takes = 0

    one = Viewer("v1")
    let paused = Task { await one.show(until: 3) }
    try? await Task.sleep(for: .milliseconds(200))
    one.held = true
    try? await Task.sleep(for: .milliseconds(500))
    check(!one.closed && one.seen == ["v1"], "held after it moved: seen, and it waits")
    one.held = false
    await paused.value
    check(one.closed && one.seen == ["v1"], "let go: it runs on to its end")

    // Stopped by iOS, 0.1 s after it moved.
    func stopped(refused: Double, interrupted: Bool) async -> (Viewer, Double, Bool) {
      let one = Viewer("v1")
      let shown = Task { await one.show(until: 8) }
      while !one.played { try? await Task.sleep(for: .milliseconds(5)) }
      try? await Task.sleep(for: .milliseconds(100))
      let since = Date()
      AVPlayer.refused = refused > 0
      one.interrupted = interrupted
      one.player?.pause()
      if refused > 0 {
        try? await Task.sleep(for: .seconds(min(refused, 6)))
        AVPlayer.refused = false
      }
      let gone = one.closed
      await shown.value
      return (one, Date().timeIntervalSince(since), gone)
    }
    AVPlayer.length = 1.5
    var (cut, took, gone) = await stopped(refused: 0, interrupted: false)
    check(cut.closed && cut.seen == ["v1"] && took > 1.5 && took < 2.6, "headphones gone: it goes on by itself: \(took)")
    (cut, took, gone) = await stopped(refused: 5, interrupted: true)
    check(cut.closed && cut.seen == ["v1"] && took > 6.2, "a call: its time waits, then it goes on: \(took)")
    (cut, took, gone) = await stopped(refused: 6, interrupted: false)
    check(gone && cut.seen == ["v1"], "broken in the middle: not waited for")
    AVPlayer.length = 0.3

    one = Viewer("v1")
    one.away = true
    let back = Task { await one.show(until: 3) }
    try? await Task.sleep(for: .milliseconds(300))
    check(!one.closed && one.seen.isEmpty, "in the background: nothing runs")
    one.away = false
    await back.value
    check(one.closed && one.seen == ["v1"], "back: it plays")

    exit(failed ? 1 : 0)
  }
}
