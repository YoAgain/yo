#!/usr/bin/env bash
# Background time: one task counted for all accesses to the state, a run that never gets any says so once, and nothing takes the app before iOS has made it, on Linux.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cat > "$tmp/main.swift" <<'SWIFT'
import Foundation
func check(_ ok: Bool, _ what: String) { guard ok else { fatalError(what) } }
func run(_ asks: Int, every: Double, front: Bool = true, given: (Int) -> Bool = { _ in false }) -> [Int] {
  var watch = BackgroundWatch()
  return (0..<asks).filter { watch.answered(given: given($0), front: front, at: 100 + Double($0) * every) }
}
check(run(500, every: 1) == [19], "none given: said once")
check(run(500, every: 0.1) == [50], "not within the first seconds")
check(run(500, every: 1, front: false).isEmpty, "in the background iOS may refuse")
check(run(500, every: 1) { $0 == 3 }.isEmpty, "one was given: iOS's own refusals later")
check(run(500, every: 1) { _ in true }.isEmpty, "given")
do {  // iOS said the time is over: no new one in what is left of it
  var watch = BackgroundWatch()
  check(watch.mayAsk(front: false, at: 100), "before")
  watch.ended(at: 126)
  check(!watch.mayAsk(front: false, at: 126.1) && !watch.mayAsk(front: false, at: 130), "not in the last seconds")
  check(watch.mayAsk(front: false, at: 140) && watch.mayAsk(front: false, at: 141), "woken again later")
  watch.ended(at: 200)
  check(watch.mayAsk(front: true, at: 201) && watch.mayAsk(front: false, at: 202), "in front again, and left again")
}

/// iOS: numbers given out, those open, and each one's end of time.
final class System: @unchecked Sendable {
  let lock = NSLock()
  var open: [Int: @Sendable () -> Void] = [:], asked = 0, twice = 0, refuses = false, atOnce = false
  func ask(_ over: @escaping @Sendable () -> Void) -> Int? {
    let id: Int? = lock.withLock {
      asked += 1
      guard !refuses else { return nil }
      open[asked] = over
      return asked
    }
    if atOnce { over() }
    return id
  }
  func give(_ id: Int) { lock.withLock { if open.removeValue(forKey: id) == nil { twice += 1 } } }
  var count: Int { lock.withLock { open.count } }
}
func made(_ system: System) -> CountedTime {
  CountedTime(linger: 0.1, patience: 0.4, ask: { system.ask($0) }, give: { system.give($0) })
}
do {  // many at once and one after the other: few tasks, none left, none given back twice
  let system = System(), time = made(system)
  DispatchQueue.concurrentPerform(iterations: 2000) { _ in
    guard let end = time.begin() else { fatalError("given") }
    check(system.count > 0, "never without a task")
    end()
  }
  check(system.asked < 200, "shared: \(system.asked)")
  Thread.sleep(forTimeInterval: 0.3)
  check(system.count == 0 && system.twice == 0, "all ended")
  time.begin()!()
  check(system.count == 1, "a new one after it")
}
do {  // the time is over: an access under way ends first, the next one asks anew
  let system = System(), time = made(system), began = Date()
  let end = time.begin()!, over = system.open[1]!
  DispatchQueue.global().asyncAfter(deadline: .now() + 0.15) { end() }
  over()
  check(Date().timeIntervalSince(began) >= 0.14 && system.count == 0, "waits, then gives it back")
  system.refuses = true
  check(time.begin() == nil && system.asked == 2, "none left: refused")
  Thread.sleep(forTimeInterval: 0.2)
  check(system.twice == 0, "once")
}
do {  // one that does not end holds iOS up only so long
  let system = System(), time = made(system), began = Date()
  let end = time.begin()!
  system.open[1]!()
  check(system.count == 0 && Date().timeIntervalSince(began) < 1, "given back all the same")
  end()
  Thread.sleep(forTimeInterval: 0.2)
  check(system.twice == 0, "not again")
}
do {  // over before the number is even here
  let system = System(), time = made(system)
  system.atOnce = true
  check(time.begin() == nil && system.count == 0 && system.twice == 0, "over at once")
}
print("background time: ok")
SWIFT
swiftc -module-cache-path "$tmp/modules" -swift-version 6 \
  "$here/../YoApp/Sources/YoApp/App/BackgroundWatch.swift" "$here/../YoApp/Sources/YoApp/App/CountedTime.swift" "$tmp/main.swift" -o "$tmp/check"
"$tmp/check"

python3 -I "$here/no-early-app.py"
# Each of these is red; the last one, asked later, is not.
red() { mkdir -p "$tmp/$1"; cat > "$tmp/$1/A.swift"; ! python3 -I "$here/no-early-app.py" "$tmp/$1" > /dev/null 2>&1 || { echo "not red: $1"; exit 1; }; }
red kept <<< $'@main\nstruct Yo: App {\n  init() {\n    let application = UIApplication.shared\n    hold = { application.beginBackgroundTask() }\n  }\n}'
red asked <<< $'@main\nstruct Yo: App {\n  init() {\n    mark(UIApplication.shared.applicationState)\n  }\n}'
red property <<< $'@main\nstruct Yo: App {\n  private let state = UIApplication.shared.applicationState\n  init() {}\n}'
red elsewhere <<< $'final class Time {\n  let application = UIApplication.shared\n}'
mkdir "$tmp/later"
echo $'@main\nstruct Yo: App {\n  init() {\n    done = { UIApplication.shared.open(url) }\n  }\n  func go() { UIApplication.shared.open(url) }\n}' > "$tmp/later/A.swift"
python3 -I "$here/no-early-app.py" "$tmp/later" > /dev/null
