// Photos picked from the library are encoded a few at a time, not all at once: ten HEIC encodes side by side lost some
// of them (#16). One that still fails is tried once more, then told: never dropped without a word. No UIKit here, so
// apps/ios/tests/photo-encoding.sh runs it on Linux.

/// At most `most` pieces of work at once; the others wait their turn, in order.
actor WorkLimit {
  private let most: Int
  private var running = 0
  private var waiting: [CheckedContinuation<Void, Never>] = []

  init(_ most: Int) { self.most = max(1, most) }

  func run<T: Sendable>(_ work: @Sendable () async -> T) async -> T {
    if running < most {
      running += 1
    } else {
      await withCheckedContinuation { waiting.append($0) }  // the finishing one hands its place over
    }
    defer {
      if waiting.isEmpty { running -= 1 } else { waiting.removeFirst().resume() }
    }
    return await work()
  }
}

enum PhotoEncoding {
  /// Two encodes at once: the hardware encoder keeps up, and a picked photo is still ready long before it is sent.
  static let limit = WorkLimit(2)

  /// `make` in turn with the other photos; nil (it failed, and recorded why) is tried once more.
  static func encode<T: Sendable>(_ make: @escaping @Sendable () -> T?) async -> T? {
    await limit.run { make() ?? make() }
  }

  /// The banner's words for photos that could not be made: "1 photo couldn’t be sent", "3 photos couldn’t be sent".
  static func unsentText(_ count: Int) -> String {
    count == 1 ? "1 photo couldn’t be sent" : "\(count) photos couldn’t be sent"
  }
}

/// Photos of one send that could not be made, counted together: a failure within `window` seconds of the last adds
/// to it, a later one starts again from one.
struct UnsentPhotos {
  static let window = 10.0
  private(set) var count = 0
  private var last: Double?

  /// One more at `now` (seconds); the count to tell.
  mutating func add(at now: Double) -> Int {
    if let last, now - last <= Self.window { count += 1 } else { count = 1 }
    last = now
    return count
  }
}
