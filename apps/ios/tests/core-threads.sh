#!/usr/bin/env bash
# The core's threads (Shared/CoreThreads.swift): a deep stack fits (what overran GCD's 512 KiB), results come back,
# never more than `most` at once while the rest wait in line, and every step runs once the line moves.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
cat > "$out/main.swift" <<'SWIFT'
import Foundation
#if !canImport(ObjectiveC)
func autoreleasepool<T>(invoking body: () throws -> T) rethrows -> T { try body() }  // Linux has none to drain
#endif
func check(_ ok: Bool, _ what: String) { precondition(ok, "FAIL: \(what)") }

// About 2.5 MiB of stack of it used frame by frame: five times GCD's
// 512 KiB (ML-DSA-87's key took more than that). Small temporary buffers stay on the stack.
@inline(never) func deep(_ n: Int) -> Int {
  withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 1000) { buffer in
    buffer.initialize(repeating: UInt8(truncatingIfNeeded: n))
    return n == 0 ? Int(buffer[7]) : deep(n - 1) &+ Int(buffer[n % 1000])
  }
}
#if canImport(Darwin)
check(CoreThreads.wait { pthread_get_stacksize_np(pthread_self()) } >= 4 << 20, "a core thread's stack is under 4 MiB")
#endif
check(CoreThreads.wait { deep(2500) } >= 0, "deep stack")

final class Count: @unchecked Sendable {
  let lock = NSLock()
  var now = 0, most = 0, order: [Int] = []
  func enter() { lock.withLock { now += 1; most = max(most, now) } }
  func leave(_ i: Int) { lock.withLock { now -= 1; order.append(i) } }
}
let count = Count()
let release = DispatchSemaphore(value: 0)
let entered = DispatchSemaphore(value: 0)
let finished = DispatchGroup()
let total = CoreThreads.most + 20
for i in 0..<total {
  finished.enter()
  CoreThreads.start {
    count.enter()
    entered.signal()
    if i < CoreThreads.most { release.wait() }  // the first `most` hold every thread
    count.leave(i)
    finished.leave()
  }
}
for _ in 0..<CoreThreads.most { check(entered.wait(timeout: .now() + 10) == .success, "the threads did not start") }
// The rest must not start while every thread is held.
check(entered.wait(timeout: .now() + 0.5) == .timedOut, "a step ran beyond \(CoreThreads.most) at once")
check(count.lock.withLock { count.now } == CoreThreads.most, "not \(CoreThreads.most) running while held")
for _ in 0..<CoreThreads.most { release.signal() }
check(finished.wait(timeout: .now() + 10) == .success, "the line did not drain")
check(count.most == CoreThreads.most, "more than \(CoreThreads.most) at once: \(count.most)")
check(count.order.count == total, "not every step ran")

let answer = DispatchSemaphore(value: 0)
Task.detached {
  let value = await CoreThreads.run { 6 * 7 }
  check(value == 42, "run's result")
  answer.signal()
}
check(answer.wait(timeout: .now() + 5) == .success, "run never answered")
print("core-threads: ok")
SWIFT
swiftc -module-cache-path "$out/modules" -swift-version 6 "$here/../YoApp/Sources/YoApp/Shared/CoreThreads.swift" \
  "$out/main.swift" -o "$out/test"
"$out/test"
