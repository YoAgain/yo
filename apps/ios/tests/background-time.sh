#!/usr/bin/env bash
# Background time: a run that never gets any says so once, and nothing takes the app before iOS has made it, on Linux.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cat > "$tmp/main.swift" <<'SWIFT'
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
print("background time: ok")
SWIFT
swiftc -module-cache-path "$tmp/modules" -swift-version 6 "$here/../YoApp/Sources/YoApp/App/BackgroundWatch.swift" "$tmp/main.swift" -o "$tmp/check"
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
