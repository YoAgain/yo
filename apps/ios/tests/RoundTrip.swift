// tests/round-trip.sh: the taps on a title (RoundTripProbe.swift), on a clock of the test's own.
import Foundation

@MainActor func check(_ ok: Bool, _ what: String) { if !ok { print("FAIL: \(what)"); exit(1) } }

/// Time moves only by `pass`; everything runs on the main actor, so a few yields let all that can run do so.
@MainActor final class Clock {
  private var now = Duration.zero
  private var sleepers: [(at: Duration, wake: CheckedContinuation<Void, Never>)] = []
  func sleep(_ time: Duration) async {
    await withCheckedContinuation { sleepers.append((now + time, $0)) }
  }
  func settle() async { for _ in 0..<50 { await Task.yield() } }
  func pass(_ time: Duration) async {
    await settle()
    let end = now + time
    while let next = sleepers.indices.min(by: { sleepers[$0].at < sleepers[$1].at }), sleepers[next].at <= end {
      now = sleepers[next].at
      sleepers.remove(at: next).wake.resume()
      await settle()
    }
    now = end
  }
}

/// The app's probe on that clock, and a core whose answers take as long as the test says.
@MainActor final class Phone {
  let clock = Clock()
  var told: [UInt64?] = []
  var began = 0
  var atOnce = 0
  var most = 0
  var takes = Duration.milliseconds(200)
  var answer: UInt64? = 200
  private(set) var probe: RoundTripProbe!
  init() {
    probe = RoundTripProbe(sleep: { [clock] in await clock.sleep($0) }, told: { [unowned self] in told.append($0) })
  }
  func tap(_ client: AnyObject?, quiet: Bool = false) {
    probe.start(for: client, quiet: quiet) { [self] in
      began += 1
      atOnce += 1
      most = max(most, atOnce)
      let result = answer
      await clock.sleep(takes)
      atOnce -= 1
      return result
    }
  }
}
final class Client {}
let me = Client()

// One tap: shown at once, the number, gone after two seconds.
var phone = Phone()
phone.tap(me)
check(phone.probe.note == .waiting(last: nil), "a tap shows at once")
await phone.clock.pass(.milliseconds(250))
check(phone.probe.note == .result(200) && phone.probe.milliseconds == 200, "then the number")
await phone.clock.pass(.seconds(2))
check(phone.probe.note == nil && phone.told == [200], "for two seconds, said once")

// Fifty quick taps: each shows something, one measurement at a time, a pause between two, never a "No answer".
phone = Phone()
for tap in 0..<50 {
  phone.tap(me)
  check(phone.probe.note != nil && phone.probe.note != .result(nil), "tap \(tap) shows")
  await phone.clock.pass(.milliseconds(100))
}
check(phone.most == 1, "one at a time: \(phone.most)")
check((4...5).contains(phone.began), "a pause between two: \(phone.began) in 5 s")
await phone.clock.pass(.seconds(5))
check(phone.probe.note == nil && !phone.probe.running && !phone.told.contains(nil), "and then rest")

// Right after a result: the same one again, for its whole time.
phone = Phone()
phone.tap(me)
await phone.clock.pass(.milliseconds(1100))
phone.tap(me)
check(phone.probe.note == .result(200) && phone.began == 1, "right after: shown again")
await phone.clock.pass(.milliseconds(1900))
check(phone.probe.note == .result(200), "for two seconds more")
phone.tap(me)
check(phone.probe.note == .waiting(last: 200), "later a new one, the old number until then")
await phone.clock.pass(.seconds(5))
check(phone.began == 2 && phone.probe.note == nil, "measured anew")

// While Status measures by itself: the tap takes that one's result. Untapped it shows nothing.
phone = Phone()
phone.tap(me, quiet: true)
check(phone.probe.running && phone.probe.note == nil, "quiet")
await phone.clock.pass(.milliseconds(100))
phone.tap(me)
check(phone.probe.note == .waiting(last: nil), "a tap during a quiet one shows")
await phone.clock.pass(.milliseconds(150))
check(phone.probe.note == .result(200) && phone.began == 1 && phone.told == [200], "with its result")
await phone.clock.pass(.seconds(3))
phone.tap(me, quiet: true)
await phone.clock.pass(.seconds(1))
check(phone.probe.note == nil && phone.began == 2 && phone.told.count == 1, "the next quiet one is quiet")

// No client: said at once. Quiet: nothing.
phone = Phone()
phone.tap(nil, quiet: true)
check(phone.probe.note == nil && !phone.probe.measured, "quiet without a client")
phone.tap(nil)
check(phone.probe.note == .result(nil) && phone.began == 0, "no client: no answer")
phone.tap(me)
check(phone.probe.note == .waiting(last: nil), "signed in: measured")
await phone.clock.pass(.milliseconds(250))
check(phone.probe.note == .result(200), "with a number")

// No network: the core fails at once.
phone = Phone()
(phone.takes, phone.answer) = (.zero, nil)
for _ in 0..<50 {
  phone.tap(me)
  check(phone.probe.note != nil, "no network: every tap shows")
  await phone.clock.pass(.milliseconds(20))
  check(phone.probe.note == .result(nil), "no network: no answer")
}
check(phone.began == 1, "no network: no queue")
phone.answer = 90
await phone.clock.pass(.seconds(1))
phone.tap(me)
await phone.clock.pass(.milliseconds(20))
check(phone.probe.note == .result(90), "the network is back: a number")

// The core hangs longer than its own 10 s: said after 12, every tap answered meanwhile, never a second one beside it.
phone = Phone()
phone.takes = .seconds(30)
phone.tap(me)
await phone.clock.pass(.milliseconds(11_900))
check(phone.probe.note == .waiting(last: nil), "still waiting")
await phone.clock.pass(.milliseconds(200))
check(phone.probe.note == .result(nil) && phone.told == [nil], "over time: no answer")
await phone.clock.pass(.seconds(3))
phone.tap(me)
check(phone.probe.note == .result(nil) && phone.began == 1, "a tap then: said again")
phone.takes = .milliseconds(200)
await phone.clock.pass(.seconds(20))
check(!phone.probe.running && phone.told.count == 1, "it ends quietly")
phone.tap(me)
await phone.clock.pass(.milliseconds(250))
check(phone.probe.note == .result(200) && phone.began == 2, "and the next tap measures")

// Another account meanwhile: its own measurement at once, the first one's answer counts for nothing.
phone = Phone()
let other = Client()
(phone.takes, phone.answer) = (.seconds(3), 3000)
phone.tap(me)
await phone.clock.pass(.seconds(1))
(phone.takes, phone.answer) = (.seconds(4), 4000)
phone.tap(other)
check(phone.probe.note == .waiting(last: nil) && phone.probe.milliseconds == nil, "the other account waits for its own")
await phone.clock.pass(.milliseconds(2500))
check(phone.probe.note == .waiting(last: nil) && phone.probe.running, "not the first one's answer")
await phone.clock.pass(.seconds(2))
check(phone.probe.note == .result(4000) && phone.told == [4000], "its own")
phone.tap(nil)
check(phone.probe.note == .result(nil), "signed out: nothing of it")

// Signed out while it waits: nothing of it shows or is told, nor stands in Status, nor at the next account's.
phone = Phone()
phone.tap(me)
await phone.clock.pass(.milliseconds(100))
phone.probe.forget()
check(phone.probe.note == nil && !phone.probe.running && !phone.probe.measured, "signed out: nothing waits")
await phone.clock.pass(.seconds(20))
check(phone.probe.note == nil && phone.probe.milliseconds == nil && phone.told.isEmpty, "the late answer counts for nothing")
phone.tap(other)
await phone.clock.pass(.milliseconds(250))
check(phone.probe.note == .result(200) && phone.told == [200] && phone.began == 2, "the next account measures")

// Signed out with a result on the screen: gone at once, and the next account's Status measures at once.
phone.probe.forget()
check(phone.probe.note == nil && !phone.probe.measured, "signed out: no result left")
phone.tap(nil, quiet: true)
check(!phone.probe.measured && phone.probe.milliseconds == nil, "Status without a client: nothing of the one before")
phone.tap(me, quiet: true)
await phone.clock.settle()
check(phone.probe.running && phone.began == 3, "the next one's Status waits for nothing")
print("round-trip: ok")
