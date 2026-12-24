import Foundation

let t0 = Date(timeIntervalSince1970: 1_000_000)
func at(_ seconds: Double) -> Date { t0.addingTimeInterval(seconds) }
let three: [String: Range<Double>] = ["ANNA": 100..<189, "BEN": 189..<278, "CLEO": 278..<367]

var taps = TapPlaces()
precondition(!taps.locked("ANNA", y: 120, now: at(0)), "nothing moved yet")

// CLEO comes up: CLEO, ANNA, BEN.
taps.reordered(moved: ["ANNA", "BEN", "CLEO"], places: three, now: at(0))
// The finger came down on ANNA as she stood there; the list changed before it lifted (1 in 4 taps every 1.5 s).
precondition(!taps.locked("ANNA", y: 120, now: at(0.006)), "the same person under the finger: it goes")
// The finger is where ANNA stood, CLEO is there now.
precondition(taps.locked("CLEO", y: 120, now: at(0.006)), "another person under the finger: nothing goes")
precondition(taps.locked("ANNA", y: 200, now: at(0.3)), "BEN stood there")
precondition(taps.locked("BEN", y: 300, now: at(0.49)), "CLEO stood there")
precondition(!taps.locked("CLEO", y: 120, now: at(0.5)), "over after half a second")

// A bar that did not change its number, but the list slid under the finger.
taps = TapPlaces()
taps.reordered(moved: ["BEN", "CLEO"], places: three, now: at(0))
precondition(taps.locked("ANNA", y: 200, now: at(0.1)), "BEN stood there")
precondition(!taps.locked("ANNA", y: 188.9, now: at(0.1)) && taps.locked("ANNA", y: 189, now: at(0.1)), "to the bar\u{27}s edge")

// No finger (VoiceOver): as before, each bar that moved waits.
precondition(taps.locked("BEN", y: nil, now: at(0.1)) && !taps.locked("ANNA", y: nil, now: at(0.1)), "no finger")

// Not certain: a bar scrolled away keeps an old place; where nobody stood; one that was not in the list.
taps = TapPlaces()
taps.reordered(moved: ["ANNA"], places: three.merging(["OLD": 110..<199]) { a, _ in a }, now: at(0))
precondition(taps.locked("OLD", y: 120, now: at(0.1)) && taps.locked("ANNA", y: 120, now: at(0.1)), "two stood there")
precondition(taps.locked("CLEO", y: 500, now: at(0.1)), "nobody stood there")
precondition(taps.locked("NEW", y: 300, now: at(0.1)), "not in the list before")

// Twice within half a second: who stood there before each of them.
taps = TapPlaces()
taps.reordered(moved: ["ANNA", "BEN"], places: three, now: at(0))
taps.reordered(moved: ["ANNA", "BEN"], places: ["BEN": 100..<189, "ANNA": 189..<278, "CLEO": 278..<367], now: at(0.3))
precondition(taps.locked("BEN", y: 120, now: at(0.4)), "ANNA stood there 0.4 s ago")
precondition(!taps.locked("CLEO", y: 300, now: at(0.4)), "CLEO all the time")
precondition(!taps.locked("BEN", y: 120, now: at(0.6)), "since the first is over")
print("tap-places: ok")
