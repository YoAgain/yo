import Foundation

@MainActor final class FakeSession: WatchSession {
  var isActivated = true
  var isReachable = false
  var reachableAfter: Duration?
  var reply: Bool?
  var waits: String?
  var replyAfter: Duration?
  var silent = false
  var sent: [[String: Any]] = []

  func sendMessage(_ message: [String: Any], replyHandler: (([String: Any]) -> Void)?,
                   errorHandler: ((any Error) -> Void)?) {
    sent.append(message)
    if silent { return }
    nonisolated(unsafe) let replyHandler = replyHandler
    nonisolated(unsafe) let errorHandler = errorHandler
    let reply = reply
    let waits = waits
    let after = replyAfter ?? .zero
    Task {
      try? await Task.sleep(for: after)
      if let reply { replyHandler?(waits.map { ["ok": reply, "waits": $0] } ?? ["ok": reply]) } else { errorHandler?(URLError(.notConnectedToInternet)) }
    }
  }

  func becomeReachable() {
    guard let reachableAfter else { return }
    Task {
      try? await Task.sleep(for: reachableAfter)
      isReachable = true
    }
  }
}

func deliver(_ session: FakeSession, reachableWait: Duration = .zero,
             replyWait: Duration = .milliseconds(200)) async -> WatchSendOutcome {
  await WatchDelivery.deliver(to: "friend", back: true, over: session, reachableWait: reachableWait,
                              replyWait: replyWait)
}

// The texts the watch shows: as short as the others.
precondition(WatchSendOutcome.sent.text == "Sent Yo!")
precondition(WatchSendOutcome.notSent.text == "Not Sent")
precondition(WatchSendOutcome.noPhone.text == "Couldn't Yo")

// No iPhone (not near, or a Wi-Fi away): nothing sent, nothing queued, never "Sent Yo!" (#31).
var session = FakeSession()
var got = WatchSendOutcome.sent
got = await deliver(session)
precondition(got == .noPhone && session.sent.isEmpty, "unreachable: Couldn't Yo")

// Not activated (yet): nothing either, even if it says reachable.
session = FakeSession()
session.isActivated = false
session.isReachable = true
got = await deliver(session, reachableWait: .milliseconds(100))
precondition(got == .noPhone && session.sent.isEmpty)

// Reachable a moment after opening: waited for, then sent.
session = FakeSession()
session.reachableAfter = .milliseconds(100)
session.reply = true
session.becomeReachable()
got = await deliver(session, reachableWait: .seconds(2))
precondition(got == .sent && session.sent.count == 1, "waits for the link")

// Never reachable within the wait: Couldn't Yo, after about the wait.
session = FakeSession()
let start = ContinuousClock.now
got = await deliver(session, reachableWait: .milliseconds(300))
precondition(got == .noPhone && session.sent.isEmpty)
precondition(ContinuousClock.now - start >= .milliseconds(300), "waited")

// The iPhone's answer decides: sent only when it says ok.
session = FakeSession()
session.isReachable = true
session.reply = true
got = await deliver(session)
precondition(got == .sent)
let message = session.sent[0]
precondition(Set(message.keys) == ["yo", "back", "id", "at"] && message["yo"] as? String == "friend"
  && message["back"] as? Bool == true && UUID(uuidString: message["id"] as? String ?? "") != nil && message["at"] is Double)
session = FakeSession()
session.isReachable = true
session.reply = false
got = await deliver(session)
precondition(got == .notSent, "the iPhone could not")
// It waits for their new key or their update: the iPhone's words, neither sent nor failed.
session = FakeSession()
session.isReachable = true
(session.reply, session.waits) = (false, "Confirm Key")
got = await deliver(session)
precondition(got == .waits("Confirm Key") && got.text == "Confirm Key", "it waits")

// An error on the way: Couldn't Yo.
session = FakeSession()
session.isReachable = true
got = await deliver(session)
precondition(got == .noPhone && session.sent.count == 1)

// No answer in time (silent, or too late): Couldn't Yo at the deadline, a late "ok" does not change it.
session = FakeSession()
session.isReachable = true
session.silent = true
let silentStart = ContinuousClock.now
got = await deliver(session, replyWait: .milliseconds(200))
precondition(got == .noPhone)
precondition(ContinuousClock.now - silentStart < .seconds(2), "the deadline holds")
session = FakeSession()
session.isReachable = true
session.reply = true
session.replyAfter = .milliseconds(500)
got = await deliver(session, replyWait: .milliseconds(100))
precondition(got == .noPhone, "too late")
try? await Task.sleep(for: .milliseconds(600))  // the late reply resumes nothing twice

print("watch-send: ok")
