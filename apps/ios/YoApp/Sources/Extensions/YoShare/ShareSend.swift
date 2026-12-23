// A share's items, one after the other (without the core's client or UIKit: apps/ios/tests/share-send.sh runs it on
// Linux). Each has its note in the App Group before the first is sent (ShareNote), so whenever this ends, each is in
// exactly one place: at the hub, in the core's outbox, or with the app; none is dropped, none is in two of them.
import YoCore

struct ShareOutcome: Equatable, Sendable {
  var sent = 0
  /// In the core's outbox or the app's.
  var queued = 0
  var failed = 0
  /// What they wait for, where the person can do something about it.
  var waits: String?
}

enum ShareStep {
  case sent
  /// In the core's outbox, or taken by the app meanwhile.
  case waits
  /// Only the app can make it ready.
  case left
}

enum ShareSend {
  /// `open`: the core's state can be used now. If not, or once `stopped` (the sheet ended), what is left is the app's.
  static func run<Item>(
    _ items: [(item: Item, note: ShareNote)], open: Bool, stopped: () -> Bool,
    send: (Item, ShareNote) throws -> ShareStep, failed: (Error) -> Void
  ) -> ShareOutcome {
    var outcome = ShareOutcome()
    var later: [ShareNote] = []
    var left = items[...]
    while open, !stopped(), let (item, note) = left.popFirst() {
      do {
        switch try send(item, note) {
        case .sent: outcome.sent += 1
        case .waits: outcome.queued += 1
        case .left: later.append(note)
        }
      } catch where ProductWait.of(error) != nil || (error as? YoError).map({ retryLater(error: $0) }) == true {
        outcome.waits = ProductWait.of(error)?.words ?? outcome.waits
        if note.isQueued {
          outcome.queued += 1
        } else {
          // Not taken by the core: the app sends it, and the rest behind it, once it can.
          later.append(note)
          break
        }
      } catch {
        failed(error)
        if note.drop() { outcome.failed += 1 } else { outcome.queued += 1 }
      }
    }
    for note in later + left.map(\.note) {
      if note.kept { outcome.queued += 1 } else { outcome.failed += 1 }
    }
    return outcome
  }
}
