#!/usr/bin/env bash
# Leaving a group (LeaveGroup.swift), on Linux: the last member's goes at once, without a picture; with someone else in
# it they are told first; what waits for a group that is over leaves the media outbox.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cat > "$tmp/YoCore.swift" <<'SWIFT'
public enum YoError: Error {
  case Network(message: String), Refused(status: UInt16), NotOnYo, Blocked, GroupEmpty, Protocol(message: String)
}
public enum GroupLeaving: Sendable { case others, alone, gone }
public func retryLater(error: YoError) -> Bool { if case .Network = error { true } else { false } }
SWIFT
swiftc -module-cache-path "$tmp/modules" -swift-version 6 -emit-library -emit-module -module-name YoCore "$tmp/YoCore.swift" -o "$tmp/libYoCore.so"
cat > "$tmp/main.swift" <<'SWIFT'
import YoCore

struct Friend: Equatable { let target: String }

func check(_ ok: Bool, _ what: String) { if !ok { fatalError(what) } }

/// What leaving did, in order.
@MainActor func steps(_ how: GroupLeaving?) async -> [String] {
  var steps: [String] = []
  do {
    try await LeaveGroup.run {
      guard let how else { throw YoError.Network(message: "offline") }
      return how
    } tell: {
      steps.append("picture")
    } leave: {
      steps.append("leave")
    }
  } catch {
    steps.append("said")
  }
  return steps
}
check(await steps(.alone) == ["leave"], "nobody else: no picture, no wait")
check(await steps(.others) == ["picture", "leave"], "someone else: told first")
check(await steps(.gone) == [], "left already: nothing")
check(await steps(nil) == ["said"], "not known who is in it: not left as if empty")

let group = "group:ab"
@MainActor func over(_ error: YoError, _ target: String, left: Bool) async -> (over: Bool, asked: Bool) {
  var asked = false
  let over = await LeaveGroup.mediaOver(error, to: target) { asked = true; return left }
  return (over, asked)
}
check(await over(.GroupEmpty, group, left: false) == (true, false), "nobody left in it: dropped")
check(await over(.Protocol(message: "protocol: not in this group"), group, left: true).over, "out of it: dropped")
check(!(await over(.Protocol(message: "protocol: other"), group, left: false).over), "still in it: kept for a tap")
check(await over(.Network(message: "offline"), group, left: true) == (false, false), "later: tried again")
check(await over(.NotOnYo, "0123", left: true) == (false, false), "a friend's: kept for a tap")

let alone = LeaveGroup.Words(bar: "#FAMILY", alone: true)
check(alone.menu == "Delete Group" && alone.action == "Delete" && alone.title == "Delete #FAMILY?", "deleted")
check(!alone.message.contains("add you again"), "nobody could")

// "Group Is Empty" asks about a group only while it is there and not being left.
let family = Friend(target: group), other = Friend(target: "group:cd")
var empty = EmptyGroup()
empty.found(family)
empty.left(["group:cd"])
check(empty.asked == family, "a Yo found nobody in it")
empty.left([group])
check(empty.asked == nil, "left, here or on another device")
empty.found(family)
empty.leave(group)
check(empty.asked == nil, "being left: answered")
empty.found(family)
check(empty.asked == nil, "its left picture asks nothing")
empty.found(other)
check(empty.asked == other, "another one")
empty.ended(group)
empty.found(family)
check(empty.asked == family, "it stayed")
let others = LeaveGroup.Words(bar: "#FAMILY", alone: false)
check(others.menu == "Leave #FAMILY" && others.action == "Leave" && others.title == "Leave #FAMILY?", "left, as before")
check(others.message == "You won’t get its Yos any more. A member can add you again.", "as before")
print("LeaveGroup: the last member at once, others told first, a group's outbox dropped once it is over passed")
SWIFT
swiftc -module-cache-path "$tmp/modules" -swift-version 6 -I "$tmp" -L "$tmp" -lYoCore \
  "$here/../YoApp/Sources/YoApp/List/LeaveGroup.swift" "$tmp/main.swift" -o "$tmp/check"
LD_LIBRARY_PATH="$tmp${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" "$tmp/check"
