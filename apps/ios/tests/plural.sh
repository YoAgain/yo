#!/usr/bin/env bash
# The form a number takes in Settings' languages (Plural.swift), on Linux or a Mac, and that each file has the forms.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cat > "$tmp/main.swift" <<'SWIFT'
import Foundation

func check(_ code: String, _ form: String, _ numbers: [Int]) {
  for n in numbers where pluralForm(n, code) != form {
    print("FAILED \(code) \(n): \(pluralForm(n, code)), not \(form)"); exit(1)
  }
}
for code in ["en", "de", "el", "es", "it"] { check(code, "one", [1]); check(code, "other", [0, 2, 5, 11, 21, 101]) }
for code in ["fr", "pt-BR"] { check(code, "one", [0, 1]); check(code, "other", [2, 5, 11, 21, 101]) }
for code in ["ja", "ko"] { check(code, "other", [0, 1, 2, 21]) }
check("ru", "one", [1, 21, 31, 101, 121])
check("ru", "few", [2, 3, 4, 22, 24, 102])
check("ru", "many", [0, 5, 9, 10, 11, 12, 14, 15, 20, 25, 111, 112, 114])
for path in CommandLine.arguments.dropFirst() {
  let code = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
  let text = try! String(contentsOfFile: path, encoding: .utf8)
  for n in 0...130 {
    let form = pluralForm(n, code)
    let key = "\"%lld days old" + (form == "other" ? "" : "|" + form) + "\" = "
    guard text.contains(key) else { print("FAILED \(code): no \(key)"); exit(1) }
  }
}
print("plural: ok")
SWIFT
swiftc -swift-version 6 -o "$tmp/plural" "$tmp/main.swift" "$here/../YoApp/Sources/YoApp/Settings/Plural.swift"
"$tmp/plural" "$here"/../YoApp/Resources/Settings/*.strings
