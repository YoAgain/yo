// InboxPages: every page in order; the end of the time, or a failure past the first page, is not all of it.
import Foundation

struct Failed: Error {}
struct Later: Error {}
func check(_ ok: Bool, _ what: String) { if !ok { print("FAIL \(what)"); exit(1) } }

/// Pages of `sizes`, failing at call `failing`; the clock moves 5 s a call.
func read(_ sizes: [Int], failing: Int? = nil, later: Int? = nil, seconds: Double = 100, keeping: Int = 1000) throws -> (events: [Int], whole: Bool) {
  var call = 0, next = 0
  let start = Date(timeIntervalSince1970: 0)
  return try InboxPages.read(
    until: start + seconds, keeping: keeping, now: { start + 5 * Double(call) },
    sync: {
      defer { call += 1 }
      if call == failing { throw Failed() }
      if call == later { throw Later() }
      defer { next += sizes[call] }
      return Array(next..<next + sizes[call])
    }, more: { call < sizes.count }, later: { $0 is Later })
}

do {
  let one = try read([3])
  check(one.events == [0, 1, 2] && one.whole, "one page")
  let all = try read([100, 100, 30])
  check(all.events == Array(0..<230) && all.whole, "every page, in order")
  let late = try read([100, 100, 100, 100], seconds: 10)
  check(late.events.count == 200 && !late.whole, "out of time: the rest left, said so")
  let few = try read([100, 100, 30], keeping: 50)
  check(few.events == Array(180..<230) && few.whole, "the newest kept")
  let broke = try read([100, 100, 100], failing: 1)
  check(broke.events.count == 100 && !broke.whole, "a failure past the first page")
  // The rest waits at the hub for who its new senders are: no failure. What was read is shown as itself, a friend's Yo
  // among it; with nothing read, that Yos came.
  let beside = try read([100, 100, 100], later: 1)
  check(beside.events.count == 100 && beside.whole, "a friend's beside new senders'")
  let none = try read([100, 100], later: 0)
  check(none.events.isEmpty && !none.whole, "nothing yet, and no failure")
  do {
    _ = try read([100], failing: 0)
    check(false, "the first page's failure throws")
  } catch is Failed {}
  print("ok")
}