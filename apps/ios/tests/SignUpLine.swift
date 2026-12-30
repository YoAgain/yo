// The app's own SignUpLine on a hub that says nothing, a tenth of the app's times (sign-up-line.sh).
import Foundation
import Synchronization
import YoCore

func check(_ ok: Bool, _ what: String, line: Int = #line) {
  if !ok { print("line \(line): \(what)"); exit(1) }
}

enum Way { case free, silent, slow, broken }

final class TestHub: TimedTransport {
  let state = Mutex<(kept: Way, new: Way, renewed: Int, asked: Int, told: [String])>((.silent, .free, 0, 0, []))
  func opened(method: String, path: String, status: UInt16) {}
  func request(method: String, path: String, headers: [Header], body: Data) -> HttpResult {
    request(method: method, path: path, headers: headers, body: body, limit: nil)
  }
  func request(method: String, path: String, headers: [Header], body: Data, limit: TimeInterval?) -> HttpResult {
    let way = state.withLock { state in
      state.asked += 1
      return state.renewed == 0 ? state.kept : state.new
    }
    let lost = HttpResult(status: 0, body: Data(), error: "no answer", headers: [])
    switch way {
    case .free: break
    case .silent:
      Thread.sleep(forTimeInterval: limit ?? 7)
      return lost
    case .slow:
      Thread.sleep(forTimeInterval: min(0.5, limit ?? 0.5))
      if let limit, limit < 0.5 { return lost }
    case .broken: return lost
    }
    return HttpResult(status: 204, body: Data(), error: nil, headers: [])
  }
}

func line(_ hub: TestHub, _ step: String = "name check") -> SignUpLine {
  SignUpLine(hub, step: step, first: 0.8, all: 1.5, slowest: 80_000, renew: { hub.state.withLock { $0.renewed += 1 } },
    gaveUp: { how in hub.state.withLock { $0.told.append(how) } })
}
func ask(_ line: SignUpLine, _ method: String = "GET", _ path: String = "/v1/username/karu", _ size: Int = 0) -> HttpResult {
  line.request(method: method, path: path, headers: [], body: Data(count: size))
}
func timed<T>(_ work: () -> T) -> (T, Double) {
  let began = Date()
  let result = work()
  return (result, Date().timeIntervalSince(began))
}

// A dead connection is left, and the name checked once more on a new one.
do {
  let hub = TestHub(), line = line(hub)
  line.start()
  let (lost, took) = timed { ask(line) }
  check(lost.status == 0 && lost.error?.hasPrefix("cut: ") == false && took < 1.1, "lost after \(took) s")
  check(line.again(), "once more by itself")
  check(ask(line).status == 204, "on the new one")
  check(hub.state.withLock { $0.renewed == 1 && $0.told.isEmpty }, "made anew once, nothing to report")
}
// Nothing answers: over after the time in all, told once, without the name; the next tap begins anew.
do {
  let hub = TestHub(), line = line(hub)
  hub.state.withLock { $0.new = .silent }
  line.start()
  let (last, took) = timed { _ = ask(line); _ = line.again(); return ask(line) }
  check(last.error?.hasPrefix("cut: ") == true && line.over, "told to stop")
  check(took > 1.3 && took < 2.2, "after \(took) s")
  let asked = hub.state.withLock { $0.asked }
  check(ask(line).status == 0 && !line.again() && hub.state.withLock { $0.asked } == asked, "nothing goes out any more")
  let told = hub.state.withLock { $0.told }
  check(told.count == 1 && told[0].hasPrefix("name check: no answer in 1 s (kept connection 0.8 s, new connection"), "\(told)")
  check(!told[0].contains("karu"), "never the name")
  hub.state.withLock { $0.new = .free }
  line.start()
  check(ask(line).status == 204 && !line.over, "tapped again")
}
// Another name does not wait for the one before: the silence so far counts.
do {
  let hub = TestHub(), line = line(hub)
  line.start()
  Thread.detachNewThread { _ = ask(line) }
  Thread.sleep(forTimeInterval: 0.6)
  line.start()
  let (_, took) = timed { ask(line) }
  check(took < 0.4 && line.again() && ask(line).status == 204, "held up \(took) s")
}
// The device check found it silent since the welcome came.
do {
  let hub = TestHub(), line = line(hub)
  Thread.detachNewThread { _ = ask(line, "GET", "/v1/attest/challenge") }
  Thread.sleep(forTimeInterval: 0.9)
  line.start()
  let (answer, took) = timed { ask(line) }
  check(answer.status == 204 && took < 0.3, "at once on a new one, \(took) s")
}
// A slow hub is waited for; each answered step of a registration begins the time again; the client made is free.
do {
  let hub = TestHub(), line = line(hub, "register")
  hub.state.withLock { $0.kept = .slow }
  line.start()
  for _ in 0..<4 { check(ask(line, "POST", "/v1/register", 10).status == 204, "slow, but answered") }
  check(hub.state.withLock { $0.renewed } == 0, "on the connection there is")
  line.done()
  Thread.sleep(forTimeInterval: 1.6)
  check(ask(line, "GET", "/v1/inbox?wait=25").status == 204, "the inbox's long wait")
}
// A large body has its time on a slow line.
do {
  let hub = TestHub(), line = line(hub, "register")
  line.start()
  hub.state.withLock { $0.new = .silent }
  let (_, took) = timed { ask(line, "POST", "/v1/register", 80_000) }
  check(took < 1.2, "the first try has no more: \(took) s")
  let (_, then) = timed { ask(line, "POST", "/v1/register", 80_000) }
  check(took + then >= 2.3 && took + then < 3.2, "\(took + then) s")
}
print("sign-up-line: ok")
