import Foundation
import Observation

/// The Yo to Yo round trip with PING, one for the titles and Status: at most one measurement at a time, never kept.
/// Every tap shows at once and ends in an answer: a tap during a measurement (Status's own too) takes that one's
/// result, one right after a result shows it again. Tested by tests/round-trip.sh.
@Observable @MainActor final class RoundTripProbe {
  /// Beside the title.
  enum Note: Equatable {
    /// Measuring; the number that stood there until then stays, dimmed.
    case waiting(last: UInt64?)
    /// nil: no answer.
    case result(UInt64?)
  }

  /// Between a result and the next measurement: about four signed requests each, of the 1200 a minute the hub takes
  /// from a device for everything (its Yos too). Tapped without a pause, they would use them up.
  nonisolated static let gap = Duration.seconds(1)
  /// The core gives up after 10 s, but may wait for its turn first: said by then, whatever it still does.
  nonisolated static let deadline = Duration.seconds(12)
  nonisolated static let shownFor = Duration.seconds(2)

  private(set) var running = false
  private(set) var measured = false
  private(set) var milliseconds: UInt64?
  private(set) var note: Note?

  /// Whose result this is: another account's client starts anew.
  @ObservationIgnored private weak var client: AnyObject?
  @ObservationIgnored private var run = UUID()
  @ObservationIgnored private var tapped = false
  @ObservationIgnored private var overdue = false
  @ObservationIgnored private var fresh = false
  @ObservationIgnored private var hiding: Task<Void, Never>?
  @ObservationIgnored private let gap: Duration
  @ObservationIgnored private let deadline: Duration
  @ObservationIgnored private let shownFor: Duration
  @ObservationIgnored private let sleep: @MainActor (Duration) async throws -> Void
  /// A tap's measurement ended (the haptic, VoiceOver).
  @ObservationIgnored private let told: (UInt64?) -> Void

  init(
    gap: Duration = RoundTripProbe.gap, deadline: Duration = RoundTripProbe.deadline,
    shownFor: Duration = RoundTripProbe.shownFor,
    sleep: @escaping @MainActor (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
    told: @escaping (UInt64?) -> Void = { _ in }
  ) {
    (self.gap, self.deadline, self.shownFor, self.sleep, self.told) = (gap, deadline, shownFor, sleep, told)
  }

  /// `quiet`: Status's continuous measuring, nothing beside the title.
  func start(for client: AnyObject?, quiet: Bool = false, measure: @escaping @MainActor () async -> UInt64?) {
    guard let client else {
      guard !quiet else { return }
      forget()
      measured = true
      show(nil)
      return
    }
    if client !== self.client {
      forget()
      self.client = client
    }
    if quiet {
      if !running { begin(measure) }
    } else if overdue || (fresh && !running) {
      show(milliseconds)
    } else {
      tapped = true
      wait()
      if !running { begin(measure) }
    }
  }

  /// Also as the account leaves this phone (`AccountStore.session`): nothing of it shows or is told any more, whatever
  /// still runs.
  func forget() {
    run = UUID()  // what still runs is another account's: its answer counts for nothing
    (running, measured, milliseconds) = (false, false, nil)
    (tapped, overdue, fresh, client) = (false, false, false, nil)
    hiding?.cancel()
    note = nil
  }

  private func begin(_ measure: @escaping @MainActor () async -> UInt64?) {
    let token = UUID()
    run = token
    running = true
    Task {
      let result = await measure()
      guard run == token else { return }
      let late = overdue
      (running, overdue, fresh) = (false, false, true)
      if !late || result != nil { end(result) }
      try? await sleep(gap)
      if run == token { fresh = false }
    }
    Task {
      try? await sleep(deadline)
      guard run == token, running else { return }
      overdue = true
      end(nil)
    }
  }

  private func end(_ result: UInt64?) {
    milliseconds = result
    measured = true
    guard tapped else { return }
    tapped = false
    show(result)
    told(result)
  }

  private func wait() {
    hiding?.cancel()
    switch note {
    case .waiting: break
    case .result(let last): note = .waiting(last: last)
    case nil: note = .waiting(last: nil)
    }
  }

  private func show(_ result: UInt64?) {
    if note != .result(result) { note = .result(result) }
    hiding?.cancel()
    hiding = Task {
      guard (try? await sleep(shownFor)) != nil, !Task.isCancelled else { return }
      note = nil
    }
  }
}
