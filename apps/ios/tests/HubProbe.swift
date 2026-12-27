import Foundation
import Synchronization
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
  private var mute: Set<Int> = [], deaf: Set<String> = [], held: [Int32] = [], heard: [String: Int] = [:], made = 0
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
  /// The nodes (`X-Node`) that are silent whatever the connection; "" is the shared name.
  func silence(nodes: Set<String>) { lock.withLock { deaf = nodes } }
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
      if lock.withLock({ mute.contains(session) || deaf.contains(header("x-node") ?? "") }) { return lock.withLock { held.append(fd) } }
      if header("expect") != nil { answer(fd, "HTTP/1.1 100 Continue\r\n\r\n") }
      data = Data(data[end.upperBound...])
      let length = Int(header("content-length") ?? "") ?? 0
      let slowly = lines[0].contains("/photo")
      while data.count < length {
        guard more() else { close(fd); return }
        if slowly { Thread.sleep(forTimeInterval: 0.03) }
      }
      data = Data(data.dropFirst(length))
      if lines[0].contains("/half") { Thread.sleep(forTimeInterval: 0.5) }
      if lines[0].contains("/slow") { Thread.sleep(forTimeInterval: 2.5) }
      if let yo = header("x-yo") { lock.withLock { heard[yo, default: 0] += 1 } }
      answer(fd, lines[0].contains("/down") ? "HTTP/1.1 503 Down\r\nContent-Length: 0\r\n\r\n" : "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n")
    }
  }
  private func answer(_ fd: Int32, _ text: String) { _ = Array(text.utf8).withUnsafeBytes { send(fd, $0.baseAddress!, $0.count, 0) } }
}
signal(SIGPIPE, SIG_IGN)
let hub = Hub()
let up: @Sendable (URLResponse) -> Bool = { ($0 as? HTTPURLResponse).map { $0.statusCode < 500 } ?? false }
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
  let sessions = make(probe: 3), probe = HubProbe(sessions, there: up)
  hub.silence([])
  let (_, alive) = await ask(probe, request("/", 3), fresh: 1)
  let other = await Sending(sessions, request("/yo", 5, body: Data("yo".utf8))).ended(within: 3)
  precondition(alive.words == ["ok"] && other, "both lines answered before")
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

// 1b. Opened before the network was there: on these lines nothing ever came. The fresh one's answer is enough: new
// sessions at once, and a Yo asked before it goes again without another wait; a photo keeps its own.
do {
  let sessions = make(probe: 6), probe = HubProbe(sessions, there: up)
  hub.silence([hub.last - 1, hub.last])
  let yo = request("/yo", 60, yo: "opened", body: Data("yo".utf8))
  let began = Date.now
  let early = Sending(sessions, yo), photo = Sending(sessions, request("/photo", 60, body: Data(count: 12_000_000)))
  let (renewed, told) = await ask(probe, request("/", 6), fresh: 1)
  precondition(renewed && told.words == ["ok"] && sessions.generation == 2, "at once: \(told.words)")
  let cut = await early.ended(within: 0.5)
  precondition(cut && (early.task.error as? URLError)?.code == .cancelled, "the Yo is cut off with it")
  precondition(photo.task.state == .running, "the photo is given its time")
  photo.task.cancel()
  let again = Sending(sessions, yo)
  let went = await again.ended(within: 2)
  precondition(went && again.status == 200 && hub.times("opened") == 1, "it goes on the new one, once")
  precondition(Date.now.timeIntervalSince(began) < 3, "seconds after opening: \(Date.now.timeIntervalSince(began))")
}

// 2. No network, or a hub that does not answer: nothing new, nothing cut off. As it answers again, the next probe's fresh
// connection says so at once, and the line that is still silent is given up without another whole timeout.
do {
  let sessions = make(probe: 2), probe = HubProbe(sessions, there: up)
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
  let sessions = make(probe: 6), probe = HubProbe(sessions, there: up)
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
  let sessions = make(probe: 3), probe = HubProbe(sessions, there: up)
  hub.silence([])
  _ = await ask(probe, request("/", 3), fresh: 1)
  hub.silence([hub.last - 1, hub.last])
  let caller = Task { await ask(probe, request("/", 3), fresh: 0) }
  try? await Task.sleep(for: .seconds(1))
  caller.cancel()
  let (renewed, _) = await caller.value
  precondition(!renewed && sessions.generation == 1, "cancelled")
}

// 5b. The hub is down: the old line silent, the fresh one answered with an error (5xx). No sign of the hub: nothing is told
// of it, no new sessions.
do {
  let sessions = make(probe: 2), probe = HubProbe(sessions, there: up)
  hub.silence([hub.last - 1, hub.last])
  for fresh in [0.5, 0] {
    let (renewed, told) = await ask(probe, request("/down", 2), fresh: fresh)
    precondition(!renewed && told.words == ["no"] && sessions.generation == 1, "an outage renews nothing: \(told.words)")
  }
}

// 5c. While requests fail ("Offline"): the old line answers, at once or after half a second, be it with an error: no fresh
// connection. It is silent: one, after about a second.
do {
  let sessions = make(probe: 3), probe = HubProbe(sessions, there: up)
  let wait = HubProbe.fresh(failed: true), before = hub.last
  hub.silence([])
  for path in ["/down", "/half/down", "/half"] {
    let (renewed, told) = await ask(probe, request(path, 3), fresh: wait)
    precondition(!renewed && told.words.count == 1 && hub.last == before, "\(path): no fresh one: \(hub.last - before)")
  }
  hub.silence([before - 1, before])
  async let silent = ask(probe, request("/", 3), fresh: wait)
  try? await Task.sleep(for: .seconds(0.7))
  precondition(hub.last == before, "not at once")
  try? await Task.sleep(for: .seconds(0.8))
  precondition(hub.last == before + 1, "one after a second")
  let (renewed, told) = await silent
  precondition(renewed && told.words == ["ok", "no"] && told.first < 1.6, "it answers: \(told.words) \(told.first)")
  precondition(hub.last == before + 3, "one fresh one, then the two new lines")
}

// 6. The nearest node silent, the shared name not: what is due there ends as lost after a while and goes to the shared
// name, once; the long wait with it, an upload never, another node's neither. The long wait alone, or without the shared
// name's answer, nothing ends.
do {
  let sessions = make(probe: 3)
  let nodes = SilentNodes(after: 1) { (try? await sessions.freshData(for: request("/", 3))) != nil }
  func at(_ node: String, _ path: String, yo: String? = nil, due: Bool = false, wait: Bool = false)
    -> (Sending, SilentNodes.Asked)
  {
    var asked = request(path, 60, yo: yo, body: Data("yo".utf8))
    if !node.isEmpty { asked.setValue(node, forHTTPHeaderField: "X-Node") }
    let sending = Sending(sessions, asked)
    return (sending, nodes.begin(sending.task, node: node, due: due, wait: wait))
  }
  hub.silence([])
  hub.silence(nodes: ["near", "other"])
  let wait = at("near", "/wait", wait: true)
  let far = at("other", "/wait", wait: true)
  let upload = at("near", "/upload")
  try? await Task.sleep(for: .seconds(2.5))
  precondition(wait.0.task.state == .running, "a long wait is silent as it should be")

  hub.silence(nodes: ["near", "other", ""])
  let offline = at("near", "/yo", yo: "fourth", due: true)
  try? await Task.sleep(for: .seconds(2.5))
  precondition(offline.0.task.state == .running && wait.0.task.state == .running, "no network: nothing ends")
  offline.0.task.cancel()
  nodes.end(offline.1)
  precondition(!offline.1.lost, "cut off by the app is not lost")

  try? await Task.sleep(for: .seconds(3))
  hub.silence(nodes: ["near", "other"])
  let yo = at("near", "/yo", yo: "fourth", due: true)
  try? await Task.sleep(for: .seconds(0.8))
  let younger = at("near", "/wait", wait: true)
  let (gone, poll) = (await yo.0.ended(within: 3), await wait.0.ended(within: 1))
  let both = await younger.0.ended(within: 1)
  precondition(both && younger.1.lost, "a long wait begun after the Yo too")
  precondition(gone && yo.1.lost, "the Yo at the silent node is lost soon")
  precondition(poll && wait.1.lost, "and the long wait with it")
  precondition(upload.0.task.state == .running && !upload.1.lost, "an upload goes on")
  precondition(far.0.task.state == .running && !far.1.lost, "another node's goes on")
  let again = at("", "/yo", yo: "fourth", due: true)
  let went = await again.0.ended(within: 3)
  precondition(went && again.0.status == 200 && hub.times("fourth") == 1, "at the shared name, once")

  // An answer that takes its time but has begun, or comes while the shared name is asked, stays.
  let slow = SilentNodes(after: 1) { try? await Task.sleep(for: .seconds(2.5)); return true }
  let late = Sending(sessions, request("/slow", 60, yo: "fifth", body: Data("yo".utf8)))
  let kept = slow.begin(late.task, node: "near", due: true, wait: false)
  var long = request("/wait", 60, body: Data("yo".utf8))
  long.setValue("near", forHTTPHeaderField: "X-Node")
  let beside = Sending(sessions, long)
  let waits = slow.begin(beside.task, node: "near", due: false, wait: true)
  let came = await late.ended(within: 6)
  precondition(came && late.status == 200 && !kept.lost && hub.times("fifth") == 1, "answered meanwhile")
  try? await Task.sleep(for: .seconds(2))
  precondition(!waits.lost && beside.task.state == .running, "the node answered: its long wait goes on")
}

// 7. A photo on its way up at a silent node: over soon, not after its whole time; one whose bytes still leave, however
// slowly, never, nor one while the hub does not answer, or while the system does not say what leaves.
do {
  final class Left: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes: UInt64? = 0, questions = 0
    func add(_ more: UInt64) { lock.withLock { bytes = bytes.map { $0 + more } } }
    func unknown() { lock.withLock { bytes = nil } }
    func ask() { lock.withLock { questions += 1 } }
    var now: UInt64? { lock.withLock { bytes } }
    var asked: Int { lock.withLock { questions } }
  }
  let sessions = make(probe: 3)
  func upload(_ left: Left, node: Bool = true, there: Bool = true) -> (Sending, StuckUploads.Asked, StuckUploads) {
    let uploads = StuckUploads(after: 1, again: 0.3, left: { left.now }) { left.ask(); return there }
    var asked = request("/upload", 60, body: Data(repeating: 1, count: 100_000))
    asked.setValue("near", forHTTPHeaderField: "X-Node")
    let sending = Sending(sessions, asked)
    return (sending, uploads.begin(sending.task, node: node), uploads)
  }
  hub.silence([])
  hub.silence(nodes: ["near"])
  let (stuck, one, _) = upload(Left())
  let ended = await stuck.ended(within: 3)
  precondition(ended && one.lost, "a photo at a silent node is lost soon")

  let slow = Left(), (going, two, _) = upload(slow)
  for _ in 0..<40 { slow.add(StuckUploads.quiet / 8); try? await Task.sleep(for: .seconds(0.1)) }
  precondition(going.task.state == .running && !two.lost && slow.asked == 0, "a slow one goes on")

  // Nothing leaves for a while (a tunnel), then it goes on just as the hub was asked.
  let pause = Left(), (back, three, _) = upload(pause)
  while pause.asked == 0 { try? await Task.sleep(for: .seconds(0.01)) }
  for _ in 0..<20 { pause.add(StuckUploads.quiet / 4); try? await Task.sleep(for: .seconds(0.1)) }
  precondition(back.task.state == .running && !three.lost, "one that goes on after a pause is left")

  let offline = upload(Left(), there: false), none = Left()
  none.unknown()
  let untold = upload(none), shared = upload(Left(), node: false)
  try? await Task.sleep(for: .seconds(1.7))
  precondition(shared.0.task.state == .running, "the shared name has twice the time")
  try? await Task.sleep(for: .seconds(1.8))
  precondition(shared.1.lost && !offline.1.lost && !untold.1.lost, "no hub, or no count: nothing ends")
  precondition(offline.0.task.state == .running && untold.0.task.state == .running, "they go on")

  let done = upload(Left())
  done.2.end(done.1)
  try? await Task.sleep(for: .seconds(2))
  precondition(!done.1.lost, "one that is over is left alone")
  precondition((StuckUploads.bytesOut() ?? 1) > 0, "this system's own count")
}
// Told that an upload has left the phone by the bytes that did, not before and not once it is over.
do {
  let out = Mutex<UInt64>(1000), told = Atomic(0)
  let one = StuckUploads.onceLeft(500, left: { out.withLock { $0 } }) { told.add(1, ordering: .relaxed) }
  out.withLock { $0 += 499 }
  try? await Task.sleep(for: .milliseconds(200))
  precondition(told.load(ordering: .relaxed) == 0, "a byte is still here")
  out.withLock { $0 += 1 }
  await one.value
  precondition(told.load(ordering: .relaxed) == 1, "all of it left")
  let over = StuckUploads.onceLeft(500, left: { out.withLock { $0 } }) { told.add(1, ordering: .relaxed) }
  over.cancel()
  out.withLock { $0 += 500 }
  await over.value
  precondition(told.load(ordering: .relaxed) == 1, "over: nothing is told")
}

print("hub-probe: ok")
exit(0)
