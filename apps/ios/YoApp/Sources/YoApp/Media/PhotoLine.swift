// The photos asked for and the one being taken (Camera). Foundation only: tests/photo-line.sh.
import Foundation

/// One photo at a time, the next when its capture is over: AVFoundation refuses more than a few in flight (-11830), and
/// a quick second tap's photo was lost without a word. `Waiter` is who gets the photo. Only the camera's queue touches it.
struct PhotoLine<Waiter> {
  private struct Asked {
    let waiter: Waiter
  }

  private var waiting: [Asked] = []
  private var taking: (id: Int64, asked: Asked?)?

  mutating func ask(_ waiter: Waiter, at now: Double) {
    waiting.append(Asked(waiter: waiter))
  }

  /// A capture may begin: none is under way and somebody waits.
  var ready: Bool { taking == nil && !waiting.isEmpty }

  /// The capture `id` begins, for the first who waits.
  mutating func begin(_ id: Int64) {
    guard ready else { return }
    taking = (id, waiting.removeFirst())
  }

  /// No camera runs: everyone waiting, to be told.
  mutating func none() -> [Waiter] {
    guard taking == nil else { return [] }
    defer { waiting = [] }
    return waiting.map(\.waiter)
  }

  /// The photo of capture `id` is here: who gets it. The capture stays under way until `over`.
  mutating func came(_ id: Int64) -> Waiter? {
    guard taking?.id == id else { return nil }
    defer { taking?.asked = nil }
    return taking?.asked?.waiter
  }

  /// The last callback of capture `id`: who is told now that there is no photo.
  mutating func over(_ id: Int64, again: Bool, at now: Double) -> Waiter? {
    guard let done = taking, done.id == id else { return nil }
    taking = nil
    return done.asked?.waiter
  }
}
