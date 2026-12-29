#!/usr/bin/env bash
# The library's photo encoding (PhotoEncoding.swift, #16) on Linux: at most two at once, all of them done, one that
# fails retried once, the words for those that could not be made, and what goes has even sides (MediaFile.swift).
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
media="$here/../YoApp/Sources/YoApp/Shared/MediaFile.swift"
grep -q 'evenSides(white.width, white.height)' "$media" || { echo "MediaFile.photo: sides not made even"; exit 1; }
{ echo "enum Sides {"; sed -n '/static func evenSides/,/^  }/p' "$media"; echo "}"; } > "$tmp/Sides.swift"
cat > "$tmp/main.swift" <<'SWIFT'
import Foundation
final class Count: @unchecked Sendable {
  private let lock = NSLock()
  private(set) var now = 0, most = 0, done = 0, calls = 0
  func enter() { lock.withLock { now += 1; most = max(most, now) } }
  func leave() { lock.withLock { now -= 1; done += 1 } }
  func call() -> Int { lock.withLock { calls += 1; return calls } }
}
func check(_ ok: Bool, _ what: String) { if !ok { fatalError(what) } }
do {
  // Ten photos at once: never more than two encode side by side, and every one is made.
  let count = Count()
  let limit = WorkLimit(2)
  let made = await withTaskGroup(of: Int.self) { group in
    for i in 0..<10 {
      group.addTask {
        await limit.run {
          count.enter()
          try? await Task.sleep(nanoseconds: 20_000_000)
          count.leave()
          return i
        }
      }
    }
    var all: [Int] = []
    for await i in group { all.append(i) }
    return all
  }
  check(made.sorted() == Array(0..<10), "every photo made")
  check(count.most == 2 && count.done == 10, "at most two at once: \(count.most)")
  // One that fails is tried once more; one that fails twice is nil.
  let flaky = Count()
  check(await PhotoEncoding.encode { flaky.call() == 1 ? nil : "photo" } == "photo", "a retry makes it")
  check(flaky.calls == 2, "tried twice")
  let broken = Count()
  check(await PhotoEncoding.encode { () -> String? in _ = broken.call(); return nil } == nil, "nil after two")
  check(broken.calls == 2, "not more than twice")
  // The words, and failures of one send counted together.
  check(PhotoEncoding.unsentText(1) == "1 photo couldn’t be sent", "one")
  check(PhotoEncoding.unsentText(3) == "3 photos couldn’t be sent", "three")
  var unsent = UnsentPhotos()
  check(unsent.add(at: 100) == 1 && unsent.add(at: 101) == 2 && unsent.add(at: 109) == 3, "one send")
  check(unsent.add(at: 130) == 1, "a later send starts again")
  // Both sides even, a row less at most: Android opens no HEIC with an odd one (a 3:2 photo is 2048x1367).
  check(Sides.evenSides(2048, 1367) == (2048, 1366) && Sides.evenSides(1367, 2048) == (1366, 2048), "odd")
  check(Sides.evenSides(2048, 1536) == (2048, 1536) && Sides.evenSides(1, 3) == (1, 2), "even, or one pixel")
  print("Photo encoding: two at once, all made, retried once, failures told, even sides passed")
}
SWIFT
swiftc -module-cache-path "$tmp/modules" -swift-version 6 "$here/../YoApp/Sources/YoApp/Shared/PhotoEncoding.swift" \
  "$tmp/Sides.swift" "$tmp/main.swift" -o "$tmp/check"
"$tmp/check"
