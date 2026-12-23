// Run by hub-refusals.sh.
import Foundation

let start = Date(timeIntervalSince1970: 1_800_000_000)
func after(_ times: [TimeInterval]) -> (HubRefusals, Date) {
  var r = HubRefusals(user: Data([1]))
  for t in times { r.refused(at: start + t) }
  return (r, start + (times.last ?? 0))
}
func lasts(_ times: [TimeInterval]) -> Bool { let (r, now) = after(times); return r.lasts(at: now) }

precondition(!lasts([]), "none")
precondition(!lasts([0]), "a single one")
precondition(!lasts((0..<300).map { Double($0) * 5 }), "many within 25 minutes")
precondition(!lasts([0, 86_400]), "two, a day apart")
precondition(lasts((0...360).map { Double($0) * 5 }), "every 5 s for 30 minutes")
precondition(lasts((0..<10).map { Double($0) * 3600 }), "one at each short look at Yo")
precondition(!lasts((0..<9).map { Double($0) * 3600 } + [-60]), "a clock put back starts anew")
let kept = after((0..<10).map { Double($0) * 3600 }).0
precondition(try! JSONDecoder().decode(HubRefusals.self, from: JSONEncoder().encode(kept)) == kept, "kept over a restart")
print("hub-refusals: ok")
