#!/usr/bin/env bash
# "Yo Not Sent Yet" (NotSentYet.swift) on Linux or a Mac, iOS's list of notifications stubbed: one, 15 minutes after Yo was
# left, for what still waits; never one planned while a Yo is on its way, wherever Yo ends; never twice for the same.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cat > "$tmp/main.swift" <<'SWIFT'
import Foundation

func check(_ ok: Bool, _ what: String, line: Int = #line) {
  guard ok else { print("FAILED line \(line): \(what)"); exit(1) }
}
/// The phone: its list outlives Yo.
@MainActor final class Phone {
  var time = Date(timeIntervalSince1970: 1_000_000)
  var pending: Date?, shown = false, plans = 0, answers = true, slow = 0.0, patience = 10.0
  /// Plans asked for; plans and removals not done yet.
  var asked = 0, busy = 0
  /// Background time asked for, and given back.
  var holds = 0, ends = 0
  let file = FileManager.default.temporaryDirectory.appendingPathComponent("not-sent-yet-\(UUID().uuidString).json")
  func pass(minutes: Double) {
    time += minutes * 60
    if let due = pending, due <= time { (pending, shown) = (nil, true) }
  }
  var system: NotSentYet.System {
    .init(plan: { [self] in
      (asked, busy) = (asked + 1, busy + 1)
      if slow > 0 { try? await Task.sleep(for: .seconds(slow)) }
      (pending, plans, busy) = (time + $0, plans + 1, busy - 1)
    }, planned: { [self] in
      while !answers { try? await Task.sleep(for: .milliseconds(5)); if Task.isCancelled { return true } }
      return pending != nil
    }, remove: { [self] in
      // Later, as iOS does.
      busy += 1
      Task {
        try? await Task.sleep(for: .milliseconds(10))
        if answers { (pending, shown) = (nil, false) }
        busy -= 1
      }
    }, hold: { [self] in
      holds += 1
      return { [self] in ends += 1 }
    })
  }
  /// Yo, begun.
  func app(_ waits: @escaping () -> Set<String>?) -> NotSentYet {
    let yo = NotSentYet(file: file, patience: patience, now: { [self] in time })
    (yo.system, yo.waiting) = (system, [waits])
    return yo
  }
}
/// Counted in short sleeps, not by the clock: on a busy machine the whole process may stand still for longer than any wait.
@MainActor func until(_ what: String, sleeps: Int = 1000, line: Int = #line, _ done: () -> Bool) async {
  for _ in 0..<sleeps where !done() { try? await Task.sleep(for: .milliseconds(5)) }
  check(done(), what, line: line)
}
/// 80 ms, and until Yo has given back all background time and the phone has done all it was asked for: within half a second.
@MainActor func rest(line: Int = #line) async {
  for _ in 0..<16 { try? await Task.sleep(for: .milliseconds(5)) }
  var calm = 0
  await until("still at work", sleeps: 100, line: line) {
    calm = phone.holds == phone.ends && phone.busy == 0 ? calm + 1 : 0
    return calm > 2
  }
}
@MainActor final class Line { var ids: Set<String> = [] }

var phone = Phone(), line = Line()
var yo = phone.app { line.ids }
@MainActor func anew(_ ids: Set<String>, patience: Double = 10) async {
  (phone, line) = (Phone(), Line())
  phone.patience = patience
  line.ids = ids
  yo = phone.app { [line] in line.ids }
  yo.back()
  await rest()
}

// Nothing waits, or Yo is in front: none.
await anew([])
yo.left()
await rest()
yo.back()
line.ids = ["a"]
yo.changed()
await rest()
check(phone.plans == 0, "none")
// Several wait: one, 15 minutes from then; gone as Yo is opened, before or after it was shown.
line.ids = ["a", "b"]
yo.left()
check(phone.holds == phone.ends + 1, "background time before the call returns")
await rest()
check(phone.plans == 1 && phone.pending == phone.time + 900, "one, in 15 minutes")
check(phone.holds == phone.ends, "given back")
phone.pass(minutes: 5)
yo.back()
await rest()
check(phone.pending == nil, "opened")
yo.left()
await rest()
check(phone.pending == phone.time + 900, "left again: 15 minutes from then")
phone.pass(minutes: 16)
check(phone.shown, "shown")
yo.back()
await rest()
check(!phone.shown, "opened: gone")
// Never again for these, for a new one it is; also after a restart.
yo.left()
await rest()
check(phone.pending == nil && phone.plans == 2, "not twice for the same")
yo.back()
await rest()
yo = phone.app { [line] in line.ids }
yo.back()
yo.left()
await rest()
check(phone.plans == 2, "nor after a restart")
line.ids.insert("c")
yo.changed()
await rest()
check(phone.plans == 3 && phone.pending == phone.time + 900, "a new one")

// A try while away: gone before it begins; back at the first time after a clear failure; none after it went, or its
// answer was lost, for good.
for (failed, again) in [(true, true), (nil as Bool?, false), (false, false)] {
  await anew(["a"])
  yo.left()
  let due = phone.time + 900
  await rest()
  phone.pass(minutes: 2)
  await yo.before("a")
  check(phone.pending == nil, "none as it begins")
  yo.changed()
  await rest()
  check(phone.pending == nil, "nor while it runs")
  if failed == nil { line.ids = [] }
  yo.tried("a", failed: failed)
  await rest()
  check(again ? phone.pending == due : phone.pending == nil, "after \(String(describing: failed))")
  check(yo.isSure("a") == again, "sure")
}
// Begun just as it is being planned: still none.
await anew(["a"])
phone.slow = 0.05
yo.left()
await until("asked for") { phone.asked == 1 }
await yo.before("a")
check(phone.pending == nil && phone.plans == 1, "none, though it was asked for")
await rest()
// Yo ends in the middle of a try: none, also at its next start in the background, where nobody looked at what waits.
yo = phone.app { ["a", "z"] }
yo.left()
await rest()
check(phone.pending == phone.time + 900, "only for what was known")
await yo.before("a")
check(phone.pending == nil, "gone before a try there too")
await rest()
yo = phone.app { ["z"] }
yo.left()
await rest()
check(phone.pending == nil, "not for what was not known")

// It went, was cancelled, or its account left: none.
await anew(["a"])
yo.left()
await rest()
line.ids = []
yo.changed()
await rest()
check(phone.pending == nil, "nothing waits any more")
await anew(["a"])
phone.slow = 0.05
yo.left()
await until("asked for") { phone.asked == 1 }
yo.forget()
await rest()
check(phone.pending == nil && !FileManager.default.fileExists(atPath: phone.file.path), "signed out")
// iOS does not answer: a Yo does not wait for good, and it is taken back later.
await anew(["a"], patience: 1)
yo.left()
await rest()
phone.answers = false
let began = ContinuousClock.now
await yo.before("a")
check(.now - began < .seconds(5), "goes on")
phone.answers = true
yo.tried("a", failed: nil)
line.ids = []
yo.changed()
await rest()
check(phone.pending == nil, "taken back then")
// iOS ended Yo, and it begins again in the background.
@MainActor func again(_ waits: @escaping () -> Set<String>?) async {
  yo = phone.app(waits)
  yo.began()
  await rest()
}
// What waits is not read yet: it stays. Read: it waits still, or went or was cancelled in between.
for shown in [false, true] {
  await anew(["a"])
  yo.left()
  await rest()
  if shown { phone.pass(minutes: 16) }
  await again { nil }
  check(shown ? phone.shown : phone.pending != nil, "not read: as it was")
  await again { ["a"] }
  check(shown ? phone.shown : phone.pending != nil, "it waits still")
  await again { [] }
  check(phone.pending == nil && !phone.shown, "nothing waits: gone, shown \(shown)")
}
// Failed for certain, in front: known after the next start too. Ended in a try: nobody knows.
await anew(["a"])
await yo.before("a")
yo.tried("a", failed: true)
await again { [] }
check(yo.isSure("a"), "failed before the start")
await yo.before("a")
await again { [] }
check(!yo.isSure("a") && !yo.isSure("a", untried: true), "ended in a try")
// Ended while it was taken back, its time over: it was never shown, so another may come.
await anew(["a"], patience: 1)
yo.left()
await rest()
let front = phone.time
phone.time += 14.9 * 60
@MainActor func there() -> Bool { String(decoding: try! Data(contentsOf: phone.file), as: UTF8.self).contains(#""there":true"#) }
check(there(), "planned")
phone.answers = false
Task { [yo] in await yo.before("a") }
await until("noted before it is taken back") { !there() }
let ended = try! Data(contentsOf: phone.file)
check(phone.pending != nil, "not taken back yet")
(phone.answers, phone.pending) = (true, nil)
yo = phone.app { [] }
try! ended.write(to: phone.file)
phone.time = front + 20 * 60
yo = phone.app { [line] in line.ids }
yo.back()
await rest()
await yo.before("a")
await rest()
yo.tried("a", failed: true)
yo.left()
await rest()
check(phone.pending == phone.time + 900, "never shown: one may come")
// Nothing is known of what is planned: it goes.
await anew(["a"])
yo.left()
await rest()
try! FileManager.default.removeItem(at: phone.file)
await again { ["a"] }
check(phone.pending == nil, "one nobody knows of")
print("not-sent-yet: ok")
SWIFT
swiftc -module-cache-path "$tmp/modules" -swift-version 6 \
  "$here/../YoApp/Sources/YoApp/App/NotSentYet.swift" "$tmp/main.swift" -o "$tmp/check"
"$tmp/check"
