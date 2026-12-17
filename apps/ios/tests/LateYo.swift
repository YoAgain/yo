import Foundation

func check(_ ok: Bool, _ what: String, line: Int = #line) {
  guard ok else { print("FAILED line \(line): \(what)"); exit(1) }
}

final class Clock: @unchecked Sendable { var now = Date(timeIntervalSince1970: 1_000_000) }
let clock = Clock()
let folder = FileManager.default.temporaryDirectory.appendingPathComponent("late-yo-\(UUID().uuidString)")
defer { try? FileManager.default.removeItem(at: folder) }
func tap(_ to: String) -> LateYo.Tap { .init(to: to, owner: "me", name: "lina", back: false, at: clock.now) }
func keep(_ to: String) -> LateYo { LateYo.keep(tap(to), in: folder, now: { clock.now })! }
/// Another process's view of the same Yo.
func seen(_ late: LateYo) -> LateYo? { LateYo.all(in: folder, now: { clock.now }).first { $0.tap == late.tap } }

// Cut off before it was queued: the app finds it and sends it, the first try coming back to life does not.
let first = keep("a")
let app = seen(first)!
check(app.step == .due && !app.over, "kept before the first try")
check(app.take(), "the app takes it")
check(!first.take(), "the first try does not")
app.queued()
check(first.step == .queued && !first.take() && !app.take(), "queued: never again")
app.done()
check(seen(first) == nil && first.step == nil && !first.take(), "done: nothing stays")

// Nothing queued after `take`: there for the next.
let back = keep("b")
check(back.take() && !seen(back)!.take(), "one at a time")
back.putBack()
check(seen(back)!.take(), "put back, taken again")
// Its process ended while it was queued: never sent again, also not after the time.
check(seen(back)!.step == .going && !back.take(), "unknown: not a second time")
back.done()

// Ten minutes, then no more; nor when the clock was set far back.
let old = keep("c")
clock.now += LateYo.sendFor - 1
check(!old.over, "just in time")
clock.now += 1
check(old.over && !old.take() && old.step == .due, "too late: to be told")
clock.now -= 2 * LateYo.sendFor + 1
check(old.over && !old.take(), "the clock set back")
clock.now += 2 * LateYo.sendFor
old.told = true
check(seen(old)!.told, "told, every process knows")
old.done()
check(!old.told, "nothing of it stays")

// Many at once, over many files: each goes to one.
for round in 0..<200 {
  let late = keep("r\(round)")
  let gate = NSLock()
  nonisolated(unsafe) var wins = 0
  DispatchQueue.concurrentPerform(iterations: 4) { _ in
    if seen(late)?.take() == true { gate.withLock { wins += 1 } }
  }
  check(wins == 1, "round \(round): \(wins) took it")
  late.done()
}

// Oldest first; a broken file is no Yo.
let one = keep("1")
clock.now += 1
let two = keep("2")
try Data("x".utf8).write(to: folder.appendingPathComponent("x.due"))
check(LateYo.all(in: folder).map(\.tap.to) == ["1", "2"], "oldest first")
one.done(); two.done()
print("late yo: ok")