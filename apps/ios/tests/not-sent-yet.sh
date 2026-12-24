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
  var pending: Date?, shown = false, plans = 0, answers = true, slow = 0.0
  /// Background time asked for, and given back.
  var holds = 0, ends = 0
  let file = FileManager.default.temporaryDirectory.appendingPathComponent("not-sent-yet-\(UUID().uuidString).json")
  func pass(minutes: Double) {
    time += minutes * 60
    if let due = pending, due <= time { (pending, shown) = (nil, true) }
  }
  var system: NotSentYet.System {
    .init(plan: { [self] in
      if slow > 0 { try? await Task.sleep(for: .seconds(slow)) }
      (pending, plans) = (time + $0, plans + 1)
    }, planned: { [self] in
      while !answers { try? await Task.sleep(for: .milliseconds(5)); if Task.isCancelled { return true } }
      return pending != nil
    }, remove: { [self] in
      // Later, as iOS does.
      Task { try? await Task.sleep(for: .milliseconds(10)); if answers { (pending, shown) = (nil, false) } }
    }, hold: { [self] in
      holds += 1
      return { [self] in ends += 1 }
    })
  }
  /// Yo, begun.
  func app(_ waits: @escaping () -> Set<String>?) -> NotSentYet {
    let yo = NotSentYet(file: file, patience: 0.3, now: { [self] in time })
    (yo.system, yo.waiting) = (system, [waits])
    return yo
  }
}
@MainActor func rest(_ seconds: Double = 0.08) async { try? await Task.sleep(for: .seconds(seconds)) }
@MainActor final class Line { var ids: Set<String> = [] }

var phone = Phone(), line = Line()
var yo = phone.app { line.ids }
@MainActor func anew(_ ids: Set<String>) async {
  (phone, line) = (Phone(), Line())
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
await rest(0.02)
await yo.before("a")
check(phone.pending == nil && phone.plans == 1, "none, though it was asked for")
// Yo ends in the middle of a try: none, also at its next start in the background, where nobody looked at what waits.
yo = phone.app { ["a", "z"] }
yo.left()
await rest(0.1)
check(phone.pending == phone.time + 900, "only for what was known")
await yo.before("a")
check(phone.pending == nil, "gone before a try there too")
yo = phone.app { ["z"] }
yo.left()
await rest(0.1)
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
await rest(0.02)
yo.forget()
await rest(0.15)
check(phone.pending == nil && !FileManager.default.fileExists(atPath: phone.file.path), "signed out")
// iOS does not answer: a Yo does not wait for good, and it is taken back later.
await anew(["a"])
yo.left()
await rest()
phone.answers = false
let began = ContinuousClock.now
await yo.before("a")
check(.now - began < .seconds(2), "goes on")
phone.answers = true
yo.tried("a", failed: nil)
line.ids = []
yo.changed()
await rest(0.2)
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
  check(phone.pending == nil && !phone.shown, "nothing waits: gone, shown \\(shown)")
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
await anew(["a"])
yo.left()
await rest()
let front = phone.time
phone.time += 14.9 * 60
let kept = try! Data(contentsOf: phone.file)
phone.answers = false
Task { [yo] in await yo.before("a") }
await rest(0.35)
let ended = try! Data(contentsOf: phone.file)
(phone.answers, phone.pending) = (true, nil)
yo = phone.app { [] }
check(ended != kept, "noted before it is taken back")
try! ended.write(to: phone.file)
phone.time = front + 20 * 60
yo = phone.app { [line] in line.ids }
yo.back()
await rest()
await yo.before("a")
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
