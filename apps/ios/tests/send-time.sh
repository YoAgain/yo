#!/usr/bin/env bash
# The background time of what is being sent (SendTime.swift) on Linux or a Mac, UIKit stubbed: asked for as a send
# begins, still in front, given back at its end, before it runs out and when iOS says so, each once.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cat > "$tmp/main.swift" <<'SWIFT'
import Foundation

@MainActor final class iOS {
  var begun = 0, open: Set<Int> = [], left = 30.0, gives = true
  var expire: (@MainActor () -> Void)?
  var system: SendTime.System {
    .init(
      begin: { [self] over in
        guard gives else { return nil }
        begun += 1
        open.insert(begun)
        expire = over
        return begun
      },
      end: { [self] id in check(open.remove(id) != nil, "ended twice") },
      left: { [self] in left })
  }
}
func check(_ ok: Bool, _ what: String, line: Int = #line) {
  guard ok else { print("FAILED line \(line): \(what)"); exit(1) }
}
@MainActor func start(_ time: SendTime) -> (gate: AsyncStream<Void>.Continuation, send: Task<Bool, Never>) {
  let (stream, gate) = AsyncStream<Void>.makeStream()
  return (gate, Task { await time.during { for await _ in stream {}; return true } })
}
@MainActor func turn() async { try? await Task.sleep(for: .milliseconds(30)) }

let phone = iOS(), time = SendTime(spare: 5, look: 0.01)
time.system = phone.system
// Nothing on its way: no time asked for, in front or left.
time.left()
time.back()
check(phone.begun == 0, "none for nothing")
// Two on their way: one task, asked for in front, as the first begins; over with the last.
var one = start(time)
await turn()
check(phone.begun == 1 && phone.open.count == 1, "asked for in front")
let two = start(time)
await turn()
time.left()
phone.gives = false  // as iOS does once Yo is left
await turn()
check(phone.begun == 1 && phone.open.count == 1, "one for both, there as Yo is left")
one.gate.finish()
_ = await one.send.value
check(phone.open.count == 1, "the other still goes")
two.gate.finish()
_ = await two.send.value
check(phone.open.isEmpty, "over with the last")
time.back()
phone.gives = true
// Left and back while one goes: the same. In front its time does not run.
one = start(time)
await turn()
time.left()
time.back()
phone.left = 4
await turn()
check(phone.begun == 2 && phone.open.count == 1, "kept in front")
// Nearly over: given back before iOS has to say so, and what goes is not cut off. Back in front: another for the next time.
time.left()
await turn()
check(phone.open.isEmpty && !one.send.isCancelled, "before it runs out")
time.back()
check(phone.begun == 3 && phone.open.count == 1, "another at the return")
// iOS says it is over: in that call.
phone.left = 30
time.left()
phone.expire?()
check(phone.open.isEmpty, "ended within the call")
time.back()
// Refused in front: asked for once more as Yo is left. Refused there too: it goes on without, and its end ends nothing.
phone.expire?()
phone.gives = false
time.left()
time.back()
phone.gives = true
time.left()
check(phone.begun == 5 && phone.open.count == 1, "asked for once more")
phone.expire?()
phone.gives = false
one.gate.finish()
let went = await one.send.value
check(went && phone.begun == 5 && phone.open.isEmpty, "refused")
print("send-time: ok")
SWIFT
swiftc -module-cache-path "$tmp/modules" -swift-version 6 "$here/../YoApp/Sources/YoApp/App/SendTime.swift" "$tmp/main.swift" -o "$tmp/check"
"$tmp/check"
