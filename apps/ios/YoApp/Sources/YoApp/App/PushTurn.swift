import Observation

/// The push token's way to the hub, without UIKit: tested on Linux (tests/push-turn.sh). One registration at a time,
/// each with the token there is when its turn comes: two at once (the button, a new token from APNs, the app's return)
/// could end in either order, and the hub kept the token of before while Status said Ready.
@MainActor @Observable final class PushTurn {
  /// Settings › Status › Renew Push Registration runs.
  private(set) var renewing = false
  @ObservationIgnored private var busy = false
  @ObservationIgnored private var waiting: [CheckedContinuation<Void, Never>] = []

  /// `put` for the token `token` gives now, and again for one that came meanwhile. The token the hub took last; nil if
  /// there was none to send.
  func deliver(_ token: () -> String?, _ put: (String) async throws -> Void) async throws -> String? {
    if busy { await withCheckedContinuation { waiting.append($0) } } else { busy = true }
    // The turn goes straight to the next one waiting: `busy` stays, nobody comes in between.
    defer { if waiting.isEmpty { busy = false } else { waiting.removeFirst().resume() } }
    var taken: String?
    while let next = token(), next != taken {
      try await put(next)
      taken = next
    }
    return taken
  }

  /// One renewal at a time. Whether this one registered: false while another runs.
  func renew(_ work: () async throws -> Bool) async throws -> Bool {
    guard !renewing else { return false }
    renewing = true
    defer { renewing = false }
    return try await work()
  }
}
