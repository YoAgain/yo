import Foundation

/// What was tapped and is not in the group's outbox yet, for the app's next start to tell should iOS stop the process
/// first. Each has one mark (`PickNotes`), however often it is noted, and none once it got there after all.
final class ShareRest: @unchecked Sendable {
  private let lock = NSLock()
  private let notes: PickNotes?
  /// For how many friends each is still to be kept.
  private var open: [UUID: (friends: Int, video: Bool)] = [:]
  private var marked: Set<UUID> = []

  init(_ notes: PickNotes?) { self.notes = notes }

  /// Tapped for one more friend.
  func expect(_ id: UUID, video: Bool) {
    lock.withLock { open[id] = ((open[id]?.friends ?? 0) + 1, video) }
  }

  /// In the group's outbox for one of them.
  func kept(_ id: UUID) {
    lock.withLock {
      guard let one = open[id] else { return }
      if one.friends > 1 { open[id] = (one.friends - 1, one.video) } else { clear(id) }
    }
  }

  /// Sent, or the sheet itself said what became of it.
  func forget(_ id: UUID) { lock.withLock { clear(id) } }

  /// It does not go any more.
  func lost(_ id: UUID, video: Bool) {
    lock.withLock {
      open[id] = nil
      mark(id, video)
    }
  }

  /// The process may be stopped as soon as this returns.
  func timeOver() { lock.withLock { for (id, one) in open { mark(id, one.video) } } }

  private func mark(_ id: UUID, _ video: Bool) {
    if marked.insert(id).inserted { notes?.add(id, video: video) }
  }

  private func clear(_ id: UUID) {
    open[id] = nil
    if marked.remove(id) != nil { notes?.done(id) }
  }
}
