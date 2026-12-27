// An extension's inbox, page after page: the core takes in up to a hundred Yos a `sync`, in small saved batches, so
// the memory does not grow with what waits, and the turn on the state is free between the pages (#54).
import Foundation

enum InboxPages {
  /// Every page until none waits (`whole`), or until `end` or a failure past the first page (not `whole`: newer Yos
  /// than the last one read wait at the hub still, for the next push or the app). The first page's failure throws.
  /// `later`: a page that ends so has only new senders' whom the hub does not name yet, with nothing else beside them. No
  /// failure: what was read before it is all there is to show (`whole`), and without any the rest is for later.
  /// The newest `keeping` are returned, so nothing piles up here either (the state has each, for the app).
  static func read<Event>(
    until end: Date, keeping: Int = 100, now: () -> Date = { .now }, sync: () throws -> [Event], more: () -> Bool,
    later: (any Error) -> Bool = { _ in false }
  ) throws -> (events: [Event], whole: Bool) {
    var events: [Event] = []
    var first = true
    repeat {
      do {
        events = Array((events + (try sync())).suffix(first ? .max : keeping))
      } catch {
        if later(error) { return (events, !events.isEmpty) }
        if first { throw error }
        return (events, false)
      }
      first = false
      guard more() else { break }
      if now() >= end { return (events, false) }
    } while true
    return (events, true)
  }
}
