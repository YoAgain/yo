import Foundation
import Testing
@testable import YoWatch

@MainActor private final class FakeSession: WatchSession {
  var isActivated = true
  var isReachable = false
  var reply: Bool?
  var waits: String?
  var silent = false
  var sent: [[String: Any]] = []

  func sendMessage(_ message: [String: Any], replyHandler: (([String: Any]) -> Void)?,
                   errorHandler: ((any Error) -> Void)?) {
    sent.append(message)
    if silent {
      return
    } else if let reply {
      replyHandler?(waits.map { ["ok": reply, "waits": $0] } ?? ["ok": reply])
    } else {
      errorHandler?(URLError(.notConnectedToInternet))
    }
  }
}

// The same cases run on Linux too: apps/ios/tests/watch-send.sh.
@MainActor struct WatchLinkTests {
  private func deliver(_ session: FakeSession) async -> WatchSendOutcome {
    await WatchDelivery.deliver(to: "friend", back: true, over: session, reachableWait: .zero,
                                replyWait: .milliseconds(100))
  }

  @Test func unreachableSendsNothing() async {
    let session = FakeSession()
    #expect(await deliver(session) == .noPhone)
    #expect(session.sent.isEmpty)
  }

  @Test func sendErrorIsNoPhone() async {
    let session = FakeSession()
    session.isReachable = true
    #expect(await deliver(session) == .noPhone)
    #expect(session.sent.count == 1)
  }

  @Test func silentPhoneIsNoPhone() async {
    let session = FakeSession()
    session.isReachable = true
    session.silent = true
    #expect(await deliver(session) == .noPhone)
    #expect(session.sent.count == 1)
  }

  @Test(arguments: [true, false]) func reachableReturnsReply(_ ok: Bool) async throws {
    let session = FakeSession()
    session.isReachable = true
    session.reply = ok
    #expect(await deliver(session) == (ok ? .sent : .notSent))
    let message = try #require(session.sent.first)
    #expect(Set(message.keys) == ["yo", "back", "id", "at"])
    #expect(message["yo"] as? String == "friend")
    #expect(message["back"] as? Bool == true)
    #expect(UUID(uuidString: message["id"] as? String ?? "") != nil)
    #expect(message["at"] is Double)
  }

  @Test func whatWaitsIsSaidAsTheIPhoneSaysIt() async {
    let session = FakeSession()
    session.isReachable = true
    (session.reply, session.waits) = (false, "Confirm Key")
    #expect(await deliver(session) == .waits("Confirm Key"))
  }

  @Test func inactiveSendsNothing() async {
    let session = FakeSession()
    session.isActivated = false
    session.isReachable = true
    #expect(await deliver(session) == .noPhone)
    #expect(session.sent.isEmpty)
  }
}
