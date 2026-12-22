import Foundation

var failures = 0
@MainActor func check(_ ok: Bool, _ what: String, line: Int = #line) {
  if !ok { failures += 1; print("FAIL \(line): \(what)") }
}
func trKey(_ key: String) -> String { key }

for full in [DeviceLimit.text(16), DeviceLimit.choose(16)] {
  check(full.contains("devices") && !full.contains("10 minutes"), "16 devices: one has to go")
}
for freed in [DeviceLimit.text(13), DeviceLimit.choose(13), DeviceLimit.text(15), DeviceLimit.choose(15)] {
  check(freed.contains("free after 10 minutes"), "fewer: a place just freed takes a while")
}

if failures > 0 { print("\(failures) failed"); exit(1) }
print("device-limit: ok")
