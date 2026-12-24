// tests/open-retry.sh: the waits between tries to open the account's state (OpenRetry.swift), without an iOS device.
import Foundation

@MainActor func waited(_ retry: OpenRetry) async -> Double {
  let from = ContinuousClock.now
  await retry.wait()
  return from.duration(to: .now) / .seconds(1)
}
@MainActor func check(_ ok: Bool, _ what: String) { if !ok { print("FAIL: \(what)"); exit(1) } }

let retry = OpenRetry()
retry.start()
check(retry.next == 1, "1 s first")
let first = await waited(retry)
check(first > 0.9 && retry.next == 2, "then 2 s")

// Back in front during a wait: it ends, and the next one is short again.
Task { try? await Task.sleep(for: .milliseconds(200)); retry.wake() }
let cut = await waited(retry)
check(cut < 1, "a wake ends the wait: \(cut) s")
check(retry.next == 1, "from 1 s again")

// Back in front during a try that then fails: tried again at once, once.
_ = await waited(retry)
_ = await waited(retry)
check(retry.next == 4, "grown to 4 s")
retry.wake()
let missed = await waited(retry)
check(missed < 0.5, "a wake during the try leaves the wait out: \(missed) s")
check(retry.next == 1, "never at once twice")
retry.wake()
retry.start()
check(retry.next == 1, "a new round starts anew")

// Asked to come sooner than it has grown to (the storage full): the growing goes on beneath.
retry.start()
let soon = ContinuousClock.now
await retry.wait(most: 0.1)
check(soon.duration(to: .now) < .milliseconds(700) && retry.next == 2, "at most what is asked")
print("open-retry: ok")
