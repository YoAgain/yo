import Foundation
import YoCore

enum Keychain { struct Failure: Error {} }

/// The phone: how often Yo was left, whether it is in the background, and the background time given and given back.
@MainActor final class Phone {
  var left = 0, background = false, begun = 0, ended = 0
  var given: SignInStep.Phone {
    SignInStep.Phone(
      left: { self.left }, inBackground: { self.background },
      untilInFront: {
        while self.background { guard (try? await Task.sleep(for: .milliseconds(20))) != nil else { return false } }
        return !Task.isCancelled
      },
      begin: {
        self.begun += 1
        var over = false
        return { if !over { over = true; self.ended += 1 } }
      })
  }
  /// Left, and back in front a moment later.
  func leave() {
    (left, background) = (left + 1, true)
    Task { try? await Task.sleep(for: .milliseconds(300)); background = false }
  }
}

@MainActor func tries(_ phone: Phone, _ step: @escaping @MainActor (Int) throws -> Void) async -> (Int, Error?) {
  var n = 0
  do {
    try await SignInStep.run(phone.given) { n += 1; try step(n) }
    return (n, nil)
  } catch { return (n, error) }
}

let ended = YoError.Network(message: "OHTTP: " + SharedAccess.endedMessage)
/// The same as the transport tells it (`HubAnswer.turnEnded`): the nearest node does not rest for it.
let taken = YoError.Network(message: "OHTTP: cut: " + SharedAccess.endedMessage)
let offline = YoError.Network(message: "offline")

@MainActor func check() async {
  var phone = Phone()
  // Left for longer than the time given, whatever the step then failed with: again once in front, never in the background.
  for error in [ended, taken, SharedAccess.unavailable, offline, YoError.Save(message: "turn"), YoError.State] {
    phone = Phone()
    let (n, failed) = await tries(phone) { n in
      precondition(!phone.background, "never tried in the background")
      if n <= 2 { phone.leave(); throw error }
    }
    precondition(n == 3 && failed == nil, "\(error): \(n) \(String(describing: failed))")
    precondition(phone.begun == 3 && phone.ended == 3, "the time is given back each time")
  }
  // The hub's answer is one, left or not: a taken name is not asked for again.
  phone = Phone()
  let refused = await tries(phone) { _ in phone.leave(); throw YoError.Refused(status: 409) }
  precondition(refused.0 == 1 && refused.1 != nil && phone.ended == 1)
  // In front all the time: no connection is told at once; a state another process keeps is tried three times more, then told.
  phone = Phone()
  let network = await tries(phone) { _ in throw offline }
  precondition(network.0 == 1 && network.1 != nil)
  let busy = await tries(phone) { _ in throw SharedAccess.unavailable }
  precondition(busy.0 == 4 && busy.1 != nil && phone.begun == phone.ended)
  // Back in front its request goes with the connections of before, once more in the next try: made again, a few times.
  phone = Phone()
  let cut = YoError.Network(message: "cut: cancelled")
  let back = await tries(phone) { n in if n <= 2 { throw cut } }
  precondition(back.0 == 3 && back.1 == nil)
  let always = await tries(phone) { _ in throw cut }
  precondition(always.0 == 4 && always.1 != nil && phone.begun == phone.ended)
  // The same for a turn taken back, told only as Yo is in front again.
  let late = await tries(phone) { n in if n == 1 { throw taken } }
  precondition(late.0 == 2 && late.1 == nil)
  // The screen was closed meanwhile: not made again.
  phone = Phone()
  var (n, cancelled) = (0, false)
  let closed = Task { try await SignInStep.run(phone.given) { n += 1; phone.left += 1; phone.background = true; throw ended } }
  try? await Task.sleep(for: .milliseconds(100))
  closed.cancel()
  let over = await closed.result
  if case .success = over { preconditionFailure("closed") }
  precondition(n == 1)
  // The person's Cancel, which ends the core's tries only: never another one. Left and back during it, cut off, or the
  // state kept by another process.
  for error in [offline, YoError.Closed, SharedAccess.unavailable, cut, taken] {
    phone = Phone()
    var (n, cancelled) = (0, false)
    let ended = Task {
      try await SignInStep.run(phone.given, cancelled: { cancelled }) {
        n += 1
        if n == 1 {
          phone.leave()
          try? await Task.sleep(for: .milliseconds(600))
          precondition(phone.left == 1 && !phone.background, "back in front")
          cancelled = true
          throw error
        }
      }
    }
    if case .success = await ended.result { preconditionFailure("signed in after Cancel: \(error), \(n) tries") }
    precondition(n == 1 && phone.begun == phone.ended, "\(error): \(n) tries after Cancel")
  }
  // In front all the time, and while it waits to be back in front.
  phone = Phone()
  (n, cancelled) = (0, false)
  do {
    try await SignInStep.run(phone.given, cancelled: { cancelled }) { n += 1; cancelled = true; throw cut }
    preconditionFailure("signed in after Cancel")
  } catch { precondition(n == 1) }
  phone = Phone()
  (n, cancelled) = (0, false)
  do {
    try await SignInStep.run(phone.given, cancelled: { cancelled }) {
      n += 1
      phone.leave()
      Task { try? await Task.sleep(for: .milliseconds(100)); cancelled = true }
      throw ended
    }
    preconditionFailure("signed in after Cancel")
  } catch { precondition(n == 1, "\(n) tries") }
  // Cancelled before it began. And an answer that came all the same counts: the account is there.
  let never = try? await SignInStep.run(phone.given, cancelled: { true }) { 1 }
  precondition(never == nil)
  cancelled = false
  let came = try? await SignInStep.run(phone.given, cancelled: { cancelled }) { cancelled = true; return 1 }
  precondition(came == 1)
  // The words: never the connection's for a turn taken back.
  precondition(SharedAccess.interrupted(cut) && SharedAccess.interrupted(taken) && !SharedAccess.isUnavailable(taken) && SharedAccess.interrupted(ended) && SharedAccess.interrupted(SharedAccess.unavailable) && !SharedAccess.interrupted(offline))
}
await check()
print("Sign-in step: left and back, the hub's answers, another process, a closed screen, Cancel and the words passed")
