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
// Before a device is let in: only a full account asks for one to go, never this one, the longest unused first.
let devices = (1...16).map { (number: UInt8($0), seen: Date(timeIntervalSince1970: Double(100 - $0))) }
func toChoose(_ devices: [(number: UInt8, seen: Date)]) -> [UInt8]? {
  DeviceLimit.toChoose(devices, mine: 3, number: { $0.number }, lastSeen: { $0.seen })?.map(\.number)
}
check(toChoose(Array(devices.prefix(15))) == nil, "room for one more: nothing to choose")
check(toChoose(devices) == (UInt8(1)...16).reversed().filter { $0 != 3 }, "full: the others, the longest unused first")
let pauses = joinPauses()
check(pauses[0] <= .seconds(3), "a device that joins at once is told of at once")
check(pauses.reduce(.zero, +) >= .seconds(600), "asked for as long as the code is good")

if failures > 0 { print("\(failures) failed"); exit(1) }
print("device-limit: ok")
