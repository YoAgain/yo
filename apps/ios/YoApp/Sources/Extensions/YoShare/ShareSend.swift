// A share's items, one after the other (without the core's client or UIKit: apps/ios/tests/share-send.sh runs it on
// Linux). Each ends in exactly one place: at the hub, in the core's outbox, or with the app; none is dropped, none is
// in two of them.
import YoCore

struct ShareOutcome: Equatable, Sendable {
  var sent = 0
  /// In the core's outbox or handed to the app.
  var queued = 0
  var failed = 0
  /// What they wait for, where the person can do something about it.
  var waits: String?
}

enum ShareSend {
  /// `open`: the core's state can be used now; else all are the app's. `upload`: nil for an item only the app can make
  /// ready. `yo`: false when it waits by itself (a request past the hub's bucket). `later`: handed to the app, false if
  /// that failed.
  static func run<Item, Upload>(
    _ items: [Item], open: Bool, stopped: () -> Bool, upload: (Item) throws -> Upload?, yo: (Item, Upload) throws -> Bool,
    later hand: (Item) -> Bool, failed: (Error) -> Void
  ) -> ShareOutcome {
    var outcome = ShareOutcome()
    var later: [Item] = []
    var left = items[...]
    while open, let item = left.first, !stopped() {
      left = left.dropFirst()
      do {
        guard let ready = try upload(item) else { later.append(item); continue }
        do {
          if try yo(item, ready) { outcome.sent += 1 } else { outcome.queued += 1 }
        } catch where ProductWait.of(error)?.queued == true {
          outcome.waits = ProductWait.of(error)?.words
          outcome.queued += 1  // in the core's outbox: never handed on
        }
      } catch where ProductWait.of(error) != nil || (error as? YoError).map({ retryLater(error: $0) }) == true {
        // Not taken by the core: the app sends it, and the rest behind it, once it can.
        outcome.waits = ProductWait.of(error)?.words ?? outcome.waits
        later.append(item)
        break
      } catch {
        failed(error)
        outcome.failed += 1
      }
    }
    for item in later + left {
      guard !stopped() else { break }
      if hand(item) { outcome.queued += 1 } else { outcome.failed += 1 }
    }
    return outcome
  }
}
