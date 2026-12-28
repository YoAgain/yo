import Foundation

func check(_ ok: Bool, _ what: String, line: Int = #line) {
  guard ok else { print("FAILED line \(line): \(what)"); exit(1) }
}

// Two quick taps: one at a time, in order.
var line = PhotoLine<String>()
line.ask("a", at: 0)
line.ask("b", at: 0.1)
line.begin(1)
check(!line.ready, "one at a time")
check(line.came(2) == nil && line.over(2, again: true, at: 0.2) == nil, "a capture not under way tells nobody")
check(line.came(1) == "a" && line.over(1, again: true, at: 99) == nil, "a has its photo")
check(line.ready, "b is next")
line.begin(2)
check(line.came(2) == "b" && line.over(2, again: true, at: 99) == nil, "b has its photo")
check(!line.ready, "nobody waits")

// The camera fails one (-11800): it is taken again, before the next, and only then told.
line.ask("a", at: 10)
line.ask("b", at: 10.1)
line.begin(3)
check(line.over(3, again: true, at: 10.3) == nil, "a photo that failed is taken again, not lost")
check(line.ready, "at once")
line.begin(4)
check(line.came(4) == "a" && line.over(4, again: true, at: 99) == nil, "a has its photo after all, before b")
line.begin(5)
check(line.came(5) == "b" && line.over(5, again: true, at: 99) == nil, "b after it")

// Once only: a camera that fails on is told, and the next is taken.
line.ask("a", at: 20)
line.ask("b", at: 20)
line.begin(6)
check(line.over(6, again: true, at: 20.2) == nil, "again")
line.begin(7)
check(line.over(7, again: true, at: 20.4) == "a", "failed twice: a is told")
check(line.ready, "b is taken all the same")
line.begin(8)
check(line.came(8) == "b" && line.over(8, again: true, at: 99) == nil, "b has its photo")

// Long after the tap the phone points elsewhere: told, not taken again.
line.ask("a", at: 30)
line.begin(9)
check(line.over(9, again: true, at: 31.5) == "a", "too late for another")

// The camera stopped meanwhile: whoever waits is told, also the one to be taken again.
line.ask("a", at: 40)
line.ask("b", at: 40)
line.begin(10)
check(line.none().isEmpty, "the one under way ends by its own callback")
check(line.over(10, again: true, at: 40.1) == nil, "again")
check(line.none() == ["a", "b"], "none is left without an answer")

// The session was stopped (-11803): no fault, and nothing to take again.
line.ask("a", at: 50)
line.begin(11)
check(line.over(11, again: false, at: 50.1) == "a", "told at once")
print("photo line ok")
