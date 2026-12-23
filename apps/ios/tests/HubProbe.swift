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

// A hub on this machine. Each URLSession names itself in a header; what comes from one in `mute` is on a dead
// connection: the hub neither hears nor answers it, and never closes it.
final class Hub: @unchecked Sendable {
  private let lock = NSLock()
  private var mute: Set<Int> = [], held: [Int32] = [], heard: [String: Int] = [:], made = 0
  let port: Int

  init() {
    let listener = socket(AF_INET, stream, 0)
    var address = sockaddr_in()
    address.sin_family = sa_family_t(AF_INET)
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    var size = socklen_t(MemoryLayout<sockaddr_in>.size)
    withUnsafeMutablePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        precondition(bind(listener, $0, size) == 0)
        _ = getsockname(listener, $0, &size)
      }
    }
    precondition(listen(listener, 64) == 0)
    port = Int(UInt16(bigEndian: address.sin_port))
    Thread.detachNewThread { [unowned self] in
      while true {
        let fd = accept(listener, nil, nil)
        if fd >= 0 { Thread.detachNewThread { self.serve(fd) } }
      }
    }
  }

  /// The next session's configuration, numbered from 1. Linux's Foundation takes the timeout from here, not from the
  /// request: the first one's, for what is sent, is long, the lines the probe asks on have `probe` seconds.
  func configuration(probe: Double, from first: Int) -> URLSessionConfiguration {
    let number = lock.withLock { made += 1; return made }
    let config = URLSessionConfiguration.ephemeral
    config.httpAdditionalHeaders = ["X-Session": "\(number)"]
    config.timeoutIntervalForRequest = number == first ? 60 : probe
    return config
  }
  var last: Int { lock.withLock { made } }
  func silence(_ sessions: Set<Int>) { lock.withLock { mute = sessions } }
  func times(_ yo: String) -> Int { lock.withLock { heard[yo] ?? 0 } }

  private func serve(_ fd: Int32) {
    var data = Data(), buffer = [UInt8](repeating: 0, count: 65_536)
    func more() -> Bool {
      let count = recv(fd, &buffer, buffer.count, 0)
      if count > 0 { data.append(contentsOf: buffer[0..<count]) }
      return count > 0
    }
    while true {
      while data.range(of: Data("\r\n\r\n".utf8)) == nil { guard more() else { close(fd); return } }
      let end = data.range(of: Data("\r\n\r\n".utf8))!
      let lines = String(decoding: data[data.startIndex..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
      func header(_ name: String) -> String? {
        lines.first { $0.lowercased().hasPrefix(name + ":") }.map {
          $0.dropFirst(name.count + 1).trimmingCharacters(in: .whitespaces)
        }
      }
      let session = Int(header("x-session") ?? "") ?? 0
      if lock.withLock({ mute.contains(session) }) { return lock.withLock { held.append(fd) } }
      if header("expect") != nil { answer(fd, "HTTP/1.1 100 Continue\r\n\r\n") }
      data = Data(data[end.upperBound...])
      let length = Int(header("content-length") ?? "") ?? 0
      let slowly = lines[0].contains("/photo")
      while data.count < length {
        guard more() else { close(fd); return }
        if slowly { Thread.sleep(forTimeInterval: 0.03) }
      }
      data = Data(data.dropFirst(length))
      if lines[0].contains("/slow") { Thread.sleep(forTimeInterval: 2.5) }
      if let yo = header("x-yo") { lock.withLock { heard[yo, default: 0] += 1 } }
      answer(fd, "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n")
    }
  }
  private func answer(_ fd: Int32, _ text: String) { _ = Array(text.utf8).withUnsafeBytes { send(fd, $0.baseAddress!, $0.count, 0) } }
}
signal(SIGPIPE, SIG_IGN)
let hub = Hub()
func make(probe: Double) -> HubSessions {
  let first = hub.last + 1
  return HubSessions { hub.configuration(probe: probe, from: first) }
}

func request(_ path: String, _ timeout: Double, yo: String? = nil, body: Data? = nil) -> URLRequest {
  var request = URLRequest(url: URL(string: "http://127.0.0.1:\(hub.port)\(path)")!, timeoutInterval: timeout)
  request.httpMethod = body == nil ? "HEAD" : "POST"
  request.httpBody = body
  if let yo { request.setValue(yo, forHTTPHeaderField: "X-Yo") }
  return request
}

/// What the probe told: "ok" or "no" of each line, with the seconds since the start.
final class Told: @unchecked Sendable {
  private let lock = NSLock()
  private var all: [(String, Double)] = []
  let began = Date.now
  func add(_ answer: HubProbe.Answer) {
    let text = if case .success = answer { "ok" } else { "no" }
    lock.withLock { all.append((text, Date.now.timeIntervalSince(began))) }
  }
  var words: [String] { lock.withLock { all.map(\.0) } }
  var first: Double { lock.withLock { all.first?.1 ?? 999 } }
}
func ask(_ probe: HubProbe, _ request: URLRequest, fresh: Double) async -> (Bool, Told) {
  let told = Told()
  return (await probe.ask(request, fresh: fresh, told: { answer, _ in told.add(answer) }), told)
}

/// A request as the transport makes it: its status, or nil when it was cut off.
final class Sending: @unchecked Sendable {
  let task: URLSessionDataTask
  init(_ sessions: HubSessions, _ request: URLRequest) {
    task = sessions.task(request, anonymous: false)
    task.resume()
  }
  func ended(within seconds: Double) async -> Bool {
    let until = Date.now + seconds
    while task.state != .completed, Date.now < until { try? await Task.sleep(for: .milliseconds(50)) }
    return task.state == .completed
  }
  var status: Int? { task.error == nil ? (task.response as? HTTPURLResponse)?.statusCode : nil }
}

// 1. The connection of before is dead without saying so, the network is there: the fresh one is asked after its wait and
// answers ("Offline" goes), long before the old one's timeout; only with that one too are there new sessions. A Yo on
// the dead one is cut off then, and goes again on the new: the hub has it once.
do {
  let sessions = make(probe: 3), probe = HubProbe(sessions)
  hub.silence([hub.last - 1, hub.last])
  let yo = request("/yo", 60, yo: "first", body: Data("yo".utf8))
  let dead = Sending(sessions, yo)
  let (renewed, told) = await ask(probe, request("/", 3), fresh: 1)
  precondition(told.words == ["ok", "no"] && told.first < 2.5, "the fresh one answers first: \(told.words) \(told.first)")
  precondition(renewed && sessions.generation == 2, "new sessions once both are certain")
  precondition(dead.task.state == .running, "nothing is cut off by the new sessions themselves: \(dead.task.state.rawValue) \(String(describing: dead.task.error))")
  let cut = await dead.ended(within: 8)
  precondition(cut && dead.status == nil && (dead.task.error as? URLError)?.code == .cancelled, "the dead one is cut off")
  let again = Sending(sessions, yo)
  let went = await again.ended(within: 5)
  precondition(went && again.status == 200 && hub.times("first") == 1, "it goes on the new one, once")
}

// 2. No network, or a hub that does not answer: nothing new, nothing cut off. As it answers again, the next probe's fresh
// connection says so at once, and the line that is still silent is given up without another whole timeout.
do {
  let sessions = make(probe: 2), probe = HubProbe(sessions)
  let own = hub.last
  hub.silence(Set(own - 1...own + 9))
  let waits = Sending(sessions, request("/yo", 60, yo: "second", body: Data("yo".utf8)))
  let (renewed, told) = await ask(probe, request("/", 2), fresh: 0.5)
  precondition(!renewed && told.words == ["no"] && sessions.generation == 1, "gone is gone: \(told.words)")
  precondition(waits.task.state == .running, "what is on its way stays")
  hub.silence([own - 1, own])
  let (next, soon) = await ask(probe, request("/", 5), fresh: 0)
  precondition(next && soon.words == ["ok"] && soon.first < 1.5, "at once: \(soon.words) \(soon.first)")
  sessions.replace()
}

// 3. A slow network: the old line answers late, but answers. No failure told, no new sessions; and a silence from before
// is forgotten with it.
do {
  let sessions = make(probe: 6), probe = HubProbe(sessions)
  hub.silence([])
  let (renewed, told) = await ask(probe, request("/slow", 6), fresh: 1)
  precondition(!renewed && told.words == ["ok"] && sessions.generation == 1, "slow is not silent: \(told.words)")
}

// 4. What gets on is left to its end on the old session: a Yo the hub is slow with, a photo half way up that takes far
// longer than a dead one is given. The hub has each once. Linux's Foundation does not count the bytes on their way: there
// only the longer time for what is large is checked, on a Mac that each byte gives it a new one.
do {
  #if canImport(FoundationNetworking)
  let large = 15.0
  #else
  let large = 1.5
  #endif
  let sessions = make(probe: 60)
  hub.silence([])
  let yo = Sending(sessions, request("/slow", 60, yo: "third", body: Data("yo".utf8)))
  let photo = Sending(sessions, request("/photo", 60, yo: "photo", body: Data(count: 12_000_000)))
  try? await Task.sleep(for: .seconds(0.5))
  precondition(sessions.renew(from: 1, small: 4, large: large), "renewed")
  precondition(!sessions.renew(from: 1), "others are there already")
  let new = Sending(sessions, request("/yo", 5, yo: "new", body: Data("yo".utf8)))
  let went = await new.ended(within: 2)
  precondition(went && new.status == 200, "new ones go on the new session meanwhile")
  let began = Date.now
  let (both, sent) = (await yo.ended(within: 20), await photo.ended(within: 40))
  precondition(both && yo.status == 200 && hub.times("third") == 1, "the slow Yo goes once")
  precondition(sent && photo.status == 200 && hub.times("photo") == 1, "the photo goes once: \(String(describing: photo.task.error))")
  precondition(Date.now.timeIntervalSince(began) > 4, "the photo took longer than a dead one is given")
}

// 5. Out of front (the probe's caller cancelled): no new sessions, whatever came.
do {
  let sessions = make(probe: 3), probe = HubProbe(sessions)
  hub.silence([hub.last - 1, hub.last])
  let caller = Task { await ask(probe, request("/", 3), fresh: 0) }
  try? await Task.sleep(for: .seconds(1))
  caller.cancel()
  let (renewed, _) = await caller.value
  precondition(!renewed && sessions.generation == 1, "cancelled")
}
print("hub-probe: ok")
exit(0)
