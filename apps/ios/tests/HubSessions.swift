import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(Glibc)
import Glibc
let stream = Int32(SOCK_STREAM.rawValue)
#else
let stream = SOCK_STREAM
#endif

// A hub that takes connections and never answers: a connection dead without saying so, as after a suspension.
let listener = socket(AF_INET, stream, 0)
precondition(listener >= 0)
var address = sockaddr_in()
address.sin_family = sa_family_t(AF_INET)
address.sin_addr.s_addr = inet_addr("127.0.0.1")
address.sin_port = 0
var size = socklen_t(MemoryLayout<sockaddr_in>.size)
withUnsafePointer(to: &address) {
  $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { precondition(bind(listener, $0, size) == 0) }
}
withUnsafeMutablePointer(to: &address) {
  $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { _ = getsockname(listener, $0, &size) }
}
precondition(listen(listener, 64) == 0)
let port = Int(UInt16(bigEndian: address.sin_port))
final class Held: @unchecked Sendable { var fds: [Int32] = [] }
let held = Held()
Thread.detachNewThread {
  while true {
    let fd = accept(listener, nil, nil)
    if fd >= 0 { held.fds.append(fd) }
  }
}
let silent = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/inbox?wait=0")!, timeoutInterval: 60)

func plain() -> URLSessionConfiguration {
  let config = URLSessionConfiguration.ephemeral
  config.timeoutIntervalForResource = 300
  return config
}
let sessions = HubSessions { plain() }

// 1. A request on a connection that never answers ends when the sessions are replaced, not at its timeout (the
// transport's own wait ends with the task's answer, here an error).
let task = sessions.task(silent, anonymous: false)
task.resume()
Thread.sleep(forTimeInterval: 0.5)
precondition(task.state == .running, "the request waits on the silent hub")
sessions.replace()
let replacedAt = Date.now
while task.state == .running, Date.now.timeIntervalSince(replacedAt) < 10 { Thread.sleep(forTimeInterval: 0.05) }
precondition(task.state != .running, "a request on the old session ends with the replace")
precondition(Date.now.timeIntervalSince(replacedAt) < 5, "at once, not at its 60 s timeout")

// 2. The anonymous line's awaited request (the hub's probe, `.well-known`) likewise.
final class Answer: @unchecked Sendable { var error: Error?; let done = DispatchSemaphore(value: 0) }
let answer = Answer()
Task.detached {
  do { _ = try await sessions.anonymousData(for: silent) } catch { answer.error = error }
  answer.done.signal()
}
Thread.sleep(forTimeInterval: 0.5)
sessions.replace()
precondition(answer.done.wait(timeout: .now() + 10) == .success, "the awaited request ends with the replace")
precondition((answer.error as? URLError)?.code == .cancelled, "cancelled: \(String(describing: answer.error))")

// 2b. Cancelling the caller (the probe's loop ends with the scene phase) cancels its request.
let left = Answer()
let caller = Task.detached {
  do { _ = try await sessions.anonymousData(for: silent) } catch { left.error = error }
  left.done.signal()
}
Thread.sleep(forTimeInterval: 0.5)
caller.cancel()
precondition(left.done.wait(timeout: .now() + 10) == .success, "a cancelled caller's request ends")
precondition((left.error as? URLError)?.code == .cancelled, "cancelled: \(String(describing: left.error))")

// 3. Requests made from many threads while the sessions are replaced again and again (the way back to the front: the
// inbox, the push token and the probe start as `reconnect` runs): none is ever made on an invalidated session, where
// Foundation traps ("Session invalidated"; CFNetwork throws). Reading the session first and making the task after it,
// as RC6 did, traps here as soon as a thread is held a moment between the two.
let rounds = 4000
let made = DispatchGroup()
for thread in 0..<8 {
  made.enter()
  Thread.detachNewThread {
    for i in 0..<rounds {
      let task = sessions.task(silent, anonymous: (i + thread) % 2 == 0)
      task.cancel()
    }
    made.leave()
  }
}
// The hub's probe (`warmAnonymous`, every 20 s in front and at each return) the same way: awaited requests on the
// anonymous line started from Swift tasks while `reconnect` runs; each ends (cancelled with its session), none traps.
// Five rounds; the old way (the session read, then its task made) trapped here in some runs, not all: timing.
final class Probes: @unchecked Sendable { let lock = NSLock(); var ended = 0 }
for _ in 0..<5 {
  let probes = Probes()
  let round = DispatchGroup()
  for _ in 0..<200 {
    round.enter()
    Task.detached {
      _ = try? await sessions.anonymousData(for: silent)
      probes.lock.withLock { probes.ended += 1 }
      round.leave()
    }
  }
  round.enter()
  Thread.detachNewThread {
    for _ in 0..<400 { sessions.replace() }
    round.leave()
  }
  // The probes started on the last sessions (the silent hub never answers) end with a replace after them.
  let until = Date.now + 30
  while round.wait(timeout: .now() + 0.2) == .timedOut, Date.now < until { sessions.replace() }
  precondition(probes.lock.withLock { probes.ended } == 200, "every probe ended")
}
precondition(made.wait(timeout: .now() + 120) == .success, "no task waits on the sessions' lock for good")
// 4. The same for ten seconds without a pause, from more threads than there are cores (hub-sessions.sh gives it two on
// Linux): a thread loses its core between two steps all the time. 1.0.3's way ended here in every run.
do {
  final class Tasks: @unchecked Sendable { let lock = NSLock(); var made = 0 }
  let tasks = Tasks()
  let refused = URLRequest(url: URL(string: "http://127.0.0.1:9/")!, timeoutInterval: 5)
  let until = Date.now + 10
  let all = DispatchGroup()
  for thread in 0..<64 {
    all.enter()
    Thread.detachNewThread {
      var made = 0
      while Date.now < until {
        sessions.task(refused, anonymous: (made + thread) % 2 == 0).cancel()
        made += 1
      }
      tasks.lock.withLock { tasks.made += made }
      all.leave()
    }
  }
  all.enter()
  Thread.detachNewThread {
    while Date.now < until { sessions.replace() }
    all.leave()
  }
  precondition(all.wait(timeout: .now() + 120) == .success, "every thread ends")
  precondition(tasks.lock.withLock { tasks.made } > 64, "tasks made")
}
print("hub-sessions: ok")
exit(0)
