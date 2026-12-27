// tests/hub-answer.sh: what a hub's answer says about "Offline" (HubAnswer.swift), without an iOS device.
import Foundation

var failures = 0
@MainActor func check(_ ok: Bool, _ what: String) {
  if !ok { failures += 1; print("FAIL: \(what)") }
}

// No answer, the hub or its proxy failing: "Offline" after a moment.
check(HubAnswer.of(status: 0, retryAfter: false) == .failed(hub: false), "no answer is the network's")
for status: UInt16 in [500, 502, 503, 504, 520, 522, 524] {
  check(HubAnswer.of(status: status, retryAfter: false) == .failed(hub: true), "\(status) is the hub's failure")
}
// The mesh's "later": never "Offline".
check(HubAnswer.of(status: 503, retryAfter: true) == .later, "503 with Retry-After is later")
// Answers, also refusals: reached. 507 (an inbox, a blob quota or the storage full) showed "Offline" until 1.1.
for status: UInt16 in [200, 204, 304, 400, 401, 403, 404, 409, 410, 413, 426, 429, 507] {
  check(HubAnswer.of(status: status, retryAfter: false) == .reached, "\(status) is an answer")
}

// The probe's answer ends "Offline": a failure without an answer at once; the hub's own 5xx once a probe asked after it
// is answered (an upload retried on a 5xx kept "Offline" for good while nothing else succeeded); never a newer 5xx.
check(!HubAnswer.probeClears(remote: false, hubFailed: false, failedStarted: nil as Int?, probeStarted: 5), "nothing to clear")
check(HubAnswer.probeClears(remote: true, hubFailed: false, failedStarted: 9, probeStarted: 5), "the network's failure goes")
check(HubAnswer.probeClears(remote: true, hubFailed: true, failedStarted: 4, probeStarted: 5), "an older 5xx goes")
check(!HubAnswer.probeClears(remote: true, hubFailed: true, failedStarted: 6, probeStarted: 5), "a newer 5xx stands")

// A request the app cut off itself is told so (the core's `cut: `), for the nearest node not to rest for it; one cut off
// for the time it took, and every other failure, as it was.
let cancelled = "NSURLErrorDomain -999"
check(HubAnswer.told("cancelled", failure: cancelled, timedOut: false) == "cut: cancelled", "cut off by the app")
check(HubAnswer.told("cancelled", failure: cancelled, timedOut: true) == "cancelled", "cut off for its time")
check(HubAnswer.told("timed out", failure: "NSURLErrorDomain -1001", timedOut: false) == "timed out", "a timeout")
check(HubAnswer.told("clock: dates", failure: "NSURLErrorDomain -1202", timedOut: false) == "clock: dates", "the clock")
check(HubAnswer.told("answer too large", failure: "too large", timedOut: false) == "answer too large", "too large")
// A storage turn iOS took back is no fault of the node either; one the node was silent in before that is.
check(HubAnswer.turnEnded("shared storage time ended", lost: false) == "cut: shared storage time ended", "the turn taken back")
check(HubAnswer.turnEnded("shared storage time ended", lost: true) == "shared storage time ended", "silent before the turn ended")

if failures > 0 { print("\(failures) failed"); exit(1) }
print("hub-answer: ok")
