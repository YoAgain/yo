import Foundation

/// One background task for all accesses to the state database at a time: the first opens it, the last one closes it
/// `linger` seconds later. One of its own for each cost about half a millisecond, over 2000 times in Yo's first minutes.
/// Ends in every case: with the last access, or as iOS says the time is over, once the accesses under way (at most
/// `patience` seconds) have ended; those after that ask anew, and iOS decides. UIKit's part is `BackgroundTime`'s:
/// tests/background-time.sh.
final class CountedTime: @unchecked Sendable {
  private let ask: @Sendable (_ over: @escaping @Sendable () -> Void) -> Int?
  private let give: @Sendable (Int) -> Void
  private let linger: Double, patience: Double
  private let gate = NSCondition()

  /// A task and the accesses under it. Never used again once `closed`.
  private final class Turn: @unchecked Sendable {
    var id: Int?
    var under = 0, closed = false, rests = 0
  }
  private var turn: Turn?

  /// `ask`: the task's number, nil when iOS gives no time; its closure: the time is over, this instant.
  init(linger: Double = 1, patience: Double = 2, ask: @escaping @Sendable (@escaping @Sendable () -> Void) -> Int?,
    give: @escaping @Sendable (Int) -> Void) {
    (self.linger, self.patience, self.ask, self.give) = (linger, patience, ask, give)
  }

  /// What ends this access, once; nil: no time.
  func begin() -> (@Sendable () -> Void)? {
    if let shared = gate.withLock({ join(turn) }) { return shared }
    // Asked outside the lock: iOS may call `over` before it returns, on this thread.
    let mine = Turn()
    guard let id = ask({ self.over(mine) }) else { return nil }
    let (end, spare) = gate.withLock { () -> ((@Sendable () -> Void)?, Bool) in
      // Over already: nothing began under it.
      if mine.closed { return (nil, true) }
      // Another one's came meanwhile: that one, and this goes back.
      if let shared = join(turn) { mine.closed = true; return (shared, true) }
      mine.id = id
      turn = mine
      return (join(mine), false)
    }
    if spare { give(id) }
    return end
  }

  private func join(_ turn: Turn?) -> (@Sendable () -> Void)? {
    guard let turn, !turn.closed else { return nil }
    turn.under += 1
    return { self.end(turn) }
  }

  private func end(_ turn: Turn) {
    let rest: Int? = gate.withLock {
      turn.under -= 1
      guard turn.under == 0 else { return nil }
      gate.broadcast()
      turn.rests += 1
      return turn.closed ? nil : turn.rests
    }
    guard let rest else { return }
    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + linger) {
      // Not used since: closed. Else the last one after this looks again.
      let id = self.gate.withLock { turn.under == 0 && turn.rests == rest ? self.close(turn) : nil }
      if let id { self.give(id) }
    }
  }

  /// iOS takes the time back: no access joins any more, those under way end first.
  private func over(_ turn: Turn) {
    let id: Int? = gate.withLock {
      let id = close(turn)
      let until = Date(timeIntervalSinceNow: patience)
      while turn.under > 0, gate.wait(until: until) {}
      return id
    }
    if let id { give(id) }
  }

  /// Its number, for the one who closes it.
  private func close(_ turn: Turn) -> Int? {
    guard !turn.closed else { return nil }
    turn.closed = true
    if self.turn === turn { self.turn = nil }
    return turn.id
  }
}
