#!/usr/bin/env bash
# The most members of a group (GroupSize.swift) and the sheets' rows (GroupRows.swift), on Linux or a Mac: chosen past a limit that came lower, the line that
# says so, and an answer for friends no longer chosen that is not shown.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cat > "$tmp/main.swift" <<'SWIFT'
func check(_ ok: Bool, _ what: String) { if !ok { fatalError(what) } }

check(GroupSize.over(chosen: 19, size: 20) == 0, "full")
check(GroupSize.over(chosen: 12, size: 10) == 3, "chosen before the hub said 10")
check(GroupSize.line(over: 0) == nil, "nothing to say")
check(GroupSize.line(over: 3) == "Remove 3 to create the group.", "why Create is off")
check(GroupSize.title("Members", count: 14, size: 20) == "Members · 14", "far from the limit: not said")
check(GroupSize.title("Members", count: 15, size: 20) == "Members · 15 of 20", "near")
check(GroupSize.title("Members", count: 13, size: 10) == "Members · 13 of 10", "chosen before the hub said 10")

// The rows: members and friends to add by name, never both; names nobody knows; the search.
func person(_ user: String, _ name: String) -> GroupPerson { GroupPerson(user: user, name: name) }
let all = [person("z", "ZOE"), person("a", "adam"), person("m", "MIA"), person("b", "BAD")]
var source = GroupRows.Source(
  known: all, friends: Array(all.prefix(3)), members: ["me", "z", "x", "b"], me: "me", search: "", unknown: "Yo User")
check(GroupRows.make(source).members.map(\.name) == ["BAD", "Yo User", "ZOE"], "members")
check(GroupRows.make(source).others.map(\.name) == ["adam", "MIA"], "friends to add")
source.search = " mi"
check(GroupRows.make(source) == GroupRows(members: [], others: [person("m", "MIA")]), "found")
check(GroupRows.found(all + all, "").map(\.user) == ["z", "a", "m", "b"], "a new group: in the list's order, each once")
let thousand = (0..<1000).map { person("u\($0)", "FRIEND\($0)") }
let large = GroupRows.make(
  GroupRows.Source(
    known: thousand, friends: thousand, members: (0..<50).map { "u\($0 * 7)" }, me: nil, search: "", unknown: ""))
check(large.members.count == 50 && large.others.count == 950, "1,000 friends, 50 members")
check(GroupRows.short(["A", "B", "C"]) == "A, B, C" && GroupRows.short(["A", "B", "C", "D", "E"]) == "A, B, C +2", "names")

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
  "$here/../YoApp/Sources/YoApp/List/GroupSize.swift" "$here/../YoApp/Sources/YoApp/List/GroupRows.swift" "$tmp/main.swift" -o "$tmp/check"
"$tmp/check"
