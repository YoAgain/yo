import Foundation

var failures = 0
@MainActor func check(_ ok: Bool, _ what: String, line: Int = #line) {
  if !ok { failures += 1; print("FAIL \(line): \(what)") }
}
func named(_ app: String) -> (String?, String) {
  let platform = DevicePlatform(app: app)
  return (platform.name, platform.symbol)
}

check(named("ios/202612062100") == ("iPhone", "iphone"), "iPhone")
check(named("android/202612062100") == ("Android", "iphone"), "Android phone")
check(named("watchos/202612062100") == ("Apple Watch", "applewatch"), "Apple Watch")
check(named("watch/1") == ("Apple Watch", "applewatch"), "Apple Watch, short platform")
check(named("WatchOS/1") == ("Apple Watch", "applewatch"), "platform in any case")
check(named("wearos/202612062100") == ("Wear OS", "watch.analog"), "Wear OS watch")
check(named("yogpt/0") == ("Computer", "laptopcomputer"), "the CLI")
check(named("") == (nil, "laptopcomputer"), "no app: the page says Device N")

// Two computers in one list are told apart, one alone or named is not touched.
check(sameNamed([(1, "Computer"), (2, "Computer"), (3, "Work"), (4, "iPhone"), (5, "work ")]) == [1, 2, 3, 5], "named the same")
check(sameNamed([(2, "Computer"), (3, "Work"), (4, "iPhone")]).isEmpty, "each its own name")

if failures > 0 { print("\(failures) failed"); exit(1) }
print("device-names: ok")
