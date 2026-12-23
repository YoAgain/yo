import Foundation
import YoCore

func check(_ ok: Bool, _ what: String, line: Int = #line) {
  if !ok {
    FileHandle.standardError.write(Data("FAILED line \(line): \(what)\n".utf8))
    exit(1)
  }
}
let file = URL.applicationSupportDirectory.appending(path: "Undelivered/undelivered.json")
@MainActor func saved() -> String? { (try? Data(contentsOf: file)).map { String(decoding: $0, as: UTF8.self) } }

DispatchQueue.main.setSpecific(key: onMain, value: true)
var yos = UndeliveredYos()
var client: YoClient?
yos.signedIn = { client }
/// Account A with a photo nobody got, noted.
@MainActor func signedInAsA() async -> YoClient {
  client = nil
  yos.clear()
  let a = YoClient("A")
  client = a
  await yos.load()
  let noted = await yos.took([.notSent(user: "of A")], client: a)
  check(noted && yos.users == ["of A"] && saved() == "A:of A", "noted: \(yos.users) \(saved() ?? "none")")
  return a
}

// Signed out in the background, no window there to hear of it: only `wiping` (`AccountStore.reset`) tells. Then B.
do {
  let a = await signedInAsA()
  client = nil
  yos.clear()
  check(yos.users.isEmpty, "off the bars at once")
  let late = await yos.took([.notSent(user: "later of A")], client: a)
  check(!late, "its event is to come again")
  let b = YoClient("B")
  client = b
  await yos.load()
  check(yos.users.isEmpty && saved() == nil, "A's reached B: \(yos.users) \(saved() ?? "none")")
  // What still ran for A, over an `await` meanwhile.
  await yos.sent("of A", client: a)
  let later = await yos.took([.notSent(user: "later of A")], client: a)
  let none = await yos.queueAgain("of A", client: a)
  check(!later && none == nil && yos.users.isEmpty && saved() == nil, "A's work wrote into B's")
  let noted = await yos.took([.notSent(user: "of B")], client: b)
  // The window hears of the sign-out only now.
  yos.clear()
  await yos.load()
  check(noted && yos.users == ["of B"] && saved() == "B:of B", "B's own stays")
}

// The same in the middle of a batch, its write still to come; also with nobody telling (another user signed in at once).
for told in [true, false] {
  let a = await signedInAsA()
  let b = YoClient("B")
  let (inside, go) = (DispatchSemaphore(value: 0), DispatchSemaphore(value: 0))
  YoUndelivered.midway = {
    inside.signal()
    go.wait()
  }
  let batch = Task { await yos.took([.notSent(user: "later of A")], client: a) }
  await Task.detached { await withCheckedContinuation { done in Thread { inside.wait(); done.resume() }.start() } }.value
  client = told ? nil : b
  if told { yos.clear() }
  client = b
  async let loaded: Void = yos.load()
  go.signal()
  let noted = await batch.value
  await loaded
  await yos.load()
  // Nobody told: A's file may lie there, it counts for nothing.
  check(!noted && yos.users.isEmpty && (saved() == nil || !told), "told \(told): \(yos.users) \(saved() ?? "none")")
  let own = await yos.took([.notSent(user: "of B")], client: b)
  check(own && yos.users == ["of B"] && saved() == "B:of B", "told \(told), B's own: \(yos.users) \(saved() ?? "none")")
}

// The same account's client opened again: what is kept is kept.
do {
  _ = await signedInAsA()
  client = YoClient("A")
  await yos.load()
  check(yos.users == ["of A"] && saved() == "A:of A", "opened again: \(yos.users)")
  yos.forget("of A")
  while !yos.users.isEmpty { try? await Task.sleep(for: .milliseconds(5)) }
  check(saved() == "A:", "off the file")
}

// A Yo from a widget, heard of late: it ends only what is older than itself.
do {
  let a = await signedInAsA()
  let at = Date(timeIntervalSince1970: Double(YoUndelivered.at) / 1000)
  await yos.sent("of A", from: at, client: a)
  check(yos.users == ["of A"] && saved() == "A:of A", "its own: \(yos.users)")
  await yos.sent("of A", from: at + 1, client: a)
  check(yos.users.isEmpty && saved() == "A:", "a later one: \(yos.users)")
}

// A's lies there; signed out before anything opened it, and Yo ended before the files went. Then B.
do {
  _ = await signedInAsA()
  (yos, client) = (UndeliveredYos(), nil)
  yos.signedIn = { client }
  yos.clear()
  yos = UndeliveredYos()
  yos.signedIn = { client }
  check(saved() == "A:of A", "left behind")
  let b = YoClient("B")
  client = b
  await yos.load()
  check(yos.users.isEmpty, "A's reached B: \(yos.users)")
  let noted = await yos.took([.notSent(user: "of B")], client: b)
  check(noted && yos.users == ["of B"] && saved() == "B:of B", "B's own: \(yos.users) \(saved() ?? "none")")
}

// The client opened again while the old one is in a step (its lock held) and a batch of it still writes: nobody waits for
// the old one's core.
do {
  let a = await signedInAsA()
  let (held, free) = (DispatchSemaphore(value: 0), DispatchSemaphore(value: 0))
  let (inside, go) = (DispatchSemaphore(value: 0), DispatchSemaphore(value: 0))
  YoUndelivered.midway = {
    inside.signal()
    go.wait()
  }
  Thread { a.step.withLock { held.signal(); free.wait() } }.start()
  let batch = Task { await yos.took([.notSent(user: "later of A")], client: a) }
  await Task.detached { await withCheckedContinuation { done in Thread { held.wait(); inside.wait(); done.resume() }.start() } }.value
  client = YoClient("A")
  let opened = Task { await yos.load() }
  try? await Task.sleep(for: .milliseconds(200))
  go.signal()
  var done = false
  Task { _ = await batch.value; await opened.value; done = true }
  for _ in 0..<200 where !done { try? await Task.sleep(for: .milliseconds(10)) }
  check(done, "stuck behind the old client's step")
  free.signal()
  check(yos.users == ["of A"] && saved() == "A:of A", "kept: \(yos.users) \(saved() ?? "none")")
}
print("undelivered: ok")
