#!/usr/bin/env bash
# The most members of a group (GroupSize.swift), on Linux or a Mac: chosen past a limit that came lower, the line that
# says so, and an answer for friends no longer chosen that is not shown.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cat > "$tmp/main.swift" <<'SWIFT'
func check(_ ok: Bool, _ what: String) { if !ok { fatalError(what) } }

check(GroupSize.over(chosen: 19, size: 20) == 0, "full")
check(GroupSize.over(chosen: 12, size: 10) == 3, "chosen before the hub said 10")
check(GroupSize.line(size: 20, over: 0) == "You can add up to 19 friends, plus yourself.", "as before")
check(GroupSize.line(size: 2, over: 0) == "You can add up to 1 friend, plus yourself.", "one friend")
check(
  GroupSize.line(size: 10, over: 3) == "You can add up to 9 friends, plus yourself. Remove 3 to create the group.",
  "why Create is off")

struct Failed: Error {}
let many = (0..<21).map { "\($0)" }
check(await GroupSize.waits(many) { _ in true } == true, "asked past 20")
check(await GroupSize.waits(many) { _ in throw Failed() } == false, "not known: nothing said")
check(await GroupSize.waits(Array(many.dropLast())) { _ in fatalError("asked") } == false, "20 go at once")
// Another choice while the core still answers for this one: its answer is not shown.
let (started, starting) = AsyncStream.makeStream(of: Void.self)
let (answers, answering) = AsyncStream.makeStream(of: Bool.self)
let first = Task {
  await GroupSize.waits(many) { _ in
    starting.yield()
    // As `Hub.run`: it goes on to its answer, cancelled or not.
    return await Task.detached { for await answer in answers { return answer }; return false }.value
  }
}
for await _ in started { break }
first.cancel()
answering.yield(true)
check(await first.value == nil, "cancelled: no answer")
print("GroupSize: too many chosen, its line, an answer too late passed")
SWIFT
swiftc -module-cache-path "$tmp/modules" -swift-version 6 \
  "$here/../YoApp/Sources/YoApp/List/GroupSize.swift" "$tmp/main.swift" -o "$tmp/check"
"$tmp/check"
