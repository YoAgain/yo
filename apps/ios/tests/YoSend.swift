import Foundation
import UserNotifications
import YoCore

func check(_ ok: Bool, _ what: String, line: Int = #line) {
  guard ok else { print("FAILED line \(line): \(what)"); exit(1) }
}

let folder = FileManager.default.temporaryDirectory.appendingPathComponent("yo-send-\(UUID().uuidString)")
ShareBridge.container = folder
defer { try? FileManager.default.removeItem(at: folder) }

func files() -> [String] {
  ((try? FileManager.default.contentsOfDirectory(atPath: LateYo.shared!.path)) ?? []).map { String($0.split(separator: ".").last!) }
}
/// The notices planned or shown: their words, and whether they wait for their time.
func notices() -> [(title: String, body: String, waits: Bool)] {
  UNUserNotificationCenter.current().requests.map { ($0.content.title, $0.content.body, $0.trigger != nil) }
}
func clearNotices() {
  let center = UNUserNotificationCenter.current()
  center.removePendingNotificationRequests(withIdentifiers: center.requests.map(\.identifier))
}
/// A tap on a widget, the core doing `core` with it.
@MainActor @discardableResult
func tap(wait: Bool = false, island: Bool = true, _ core: @escaping (OneSend) throws -> [YoEvent]?) async -> YoIntentError? {
  YoClient.once = core
  YoSentActivity.allowed = island
  YoSentActivity.shown = []
  return await YoSend.dispatch(
    to: "a", owner: owner, shown: (name: "lina", color: nil, back: false), timing: .init(), wait: wait)
}
@MainActor func kept(_ ago: TimeInterval = 0) -> LateYo {
  LateYo.keep(.init(to: "a", owner: owner, name: "lina", back: false, at: .now - ago), in: LateYo.shared!)!
}
@MainActor func reset() {
  LateYo.forgetAll()
  check(files().isEmpty && notices().isEmpty, "signed out: nothing stays")
}
let sentWords = "Yo to lina?", notSentWords = "No Yo to lina"

// The time ends just as the end is shown: it is that end, whichever call shows it last.
YoSentActivity.settling = { ProcessInfo.expire() }
await tap { _ in throw YoError.Blocked }
check(YoSentActivity.shown == [.failed, .failed], "refused is never sent: \(YoSentActivity.shown)")
check(files().isEmpty && notices().isEmpty, "the island said it")
YoSentActivity.settling = { ProcessInfo.expire() }
await tap { once in _ = once.take(); once.queued(); return [] }
check(YoSentActivity.shown == [.sent, .sent], "sent stays sent: \(YoSentActivity.shown)")
check(files().isEmpty && notices().isEmpty, "nothing to tell")

// The time ends while it is queued: nobody knows whether the outbox has it, and that is what is told.
await tap { once in
  _ = once.take()
  ProcessInfo.expire()
  check(YoSentActivity.shown == [.sending], "not known yet: \(YoSentActivity.shown)")
  let told = notices()
  check(told.count == 1 && told[0].title == sentWords && told[0].waits, "unsure: \(told)")
  check(!told[0].body.contains("Send it again"), "no second one asked for: \(told[0].body)")
  throw YoError.State
}
check(YoSentActivity.shown.last == .sending && files().sorted() == ["going", "told"], "still unsure: \(files())")
nonisolated(unsafe) var tries = 0
YoClient.once = { _ in tries += 1; return [] }
await YoSend.sendLate(settled: true)
check(tries == 0 && notices().first?.title == sentWords, "never sent again; an empty outbox says no more")
reset()

// Before it was queued: it did not go, and goes later.
await tap { once in ProcessInfo.expire(); return nil }
check(notices().first?.title == notSentWords && files().sorted() == ["due", "told"], "due: \(notices()) \(files())")
YoClient.once = { once in tries += 1; _ = once.take(); once.queued(); return [] }
await YoSend.sendLate(settled: true)
check(tries == 1 && files().isEmpty && notices().isEmpty, "sent later, once")

// Failed where nobody knows: unsure too, for who waits for the answer as well.
let answer = await tap(wait: true) { once in _ = once.take(); throw YoError.State }
check(answer == .unsure && YoSentActivity.shown == [.sending], "unsure: \(String(describing: answer))")
check(notices().first?.title == sentWords, "told as unsure")
reset()
// Not before: refused then, and nothing of it is kept.
check(await tap(wait: true) { _ in throw YoError.State } == .refused("try again in Yo"), "refused")
check(files().isEmpty, "over: \(files())")

// The process killed while it was queued, nothing told: planned as the app runs, in time and once.
check(kept().take(), "taken")
await YoSend.sendLate(settled: true)
check(notices().first?.title == sentWords && notices().first?.waits == true, "planned: \(notices())")
reset()
// Killed in a later try, "No Yo" planned before: that would ask for a second one.
let second = kept()
await second.tell()
check(second.take() && notices().first?.title == notSentWords, "planned while due")
await YoSend.sendLate(settled: true)
check(notices().count == 1 && notices()[0].title == sentWords, "unsure now: \(notices())")
reset()
// After its time: told at once, and done with.
check(LateYo.Step.allCases.count == 3, "each step below")
let old = kept(LateYo.sendFor - 1)
check(old.take(), "just in time")
try await Task.sleep(for: .seconds(1.1))
await YoSend.sendLate(settled: true)
check(notices().first?.title == sentWords && notices().first?.waits == false && files().isEmpty, "told: \(notices())")
clearNotices()

// The same with "No Yo", send it again, shown before: that goes, the notice is about its last step.
let shown = kept(LateYo.sendFor - 1)
await shown.tell()
check(shown.take() && notices().first?.title == notSentWords, "told while due")
try await Task.sleep(for: .seconds(1.1))
await YoSend.sendLate(settled: true)
check(notices().count == 1 && notices()[0].title == sentWords && files().isEmpty, "the last step: \(notices())")
clearNotices()
// Told right before: not told, nor heard, again.
let right = kept(LateYo.sendFor - 1)
_ = right.take()
await right.tell()
clearNotices()
try await Task.sleep(for: .seconds(1.1))
await YoSend.sendLate(settled: true)
check(notices().isEmpty && files().isEmpty, "once: \(notices())")

// In the outbox: open Yo; once that is empty, it went.
let queued = kept()
_ = queued.take(); queued.queued()
await queued.tell()
check(notices().first?.title == sentWords && notices().first?.body == "Open Yo to make sure it goes.", "queued")
await YoSend.sendLate(settled: false)
check(notices().count == 1, "not empty yet")
await YoSend.sendLate(settled: true)
check(notices().isEmpty && files().isEmpty, "it went")
check(IntentSent.notes.last == true, "in the outbox, for all anyone knows: never \"sent\"")
let empty = kept()
_ = empty.take(); empty.queued()
await YoSend.sendLate(settled: true, gone: true)
check(files().isEmpty && IntentSent.notes.last == false, "the outbox is empty: sent")

// In the outbox for their new key, or for their update: said, and when it goes; never one to send again, never "sent".
let queues = { (once: OneSend) in _ = once.take(); once.queued() }
let waits = [(YoError.Held, "It goes once you confirm their new key in Yo."), (.Outdated, "It goes once they update Yo.")]
for (error, words) in waits {
  for island in [true, false] {
    await tap(island: island) { once in queues(once); throw error }
    check(YoSentActivity.shown == [.sending] && files().isEmpty, "not failed: \(YoSentActivity.shown) \(files())")
    let told = notices().first
    check(told?.title == sentWords && told?.body == words && told?.waits == false, "waits: \(notices())")
    clearNotices()
  }
  let held = await tap(wait: true) { once in queues(once); throw error }
  check(held?.queued == true && notices().isEmpty, "said by who asked")
}
// From a notification's Yo Back, CarPlay, Siri or the watch: thrown with the bar's words, and told where nothing shows.
for (error, title, words) in [
  (YoError.Held, "Yo to lina?", "confirmNewKey"), (.Outdated, "Yo to lina?", "needsUpdate"),
  (.Unconfirmed, "No Yo back to lina", "confirmNewKey"),
] {
  YoClient.plain = { throw error }
  do {
    try await YoSend.send(to: "a", owner: owner)
    check(false, "not sent: \(error)")
  } catch {
    check(YoIntentError.words(for: error) == words, "words: \(YoIntentError.words(for: error))")
    await LateYo.tell(error, name: "lina", back: true)
    check(notices().count == 1 && notices()[0].title == title, "told: \(notices())")
    clearNotices()
  }
}
YoClient.plain = { throw YoError.Blocked }
do { try await YoSend.send(to: "a", owner: owner) } catch {
  check(YoIntentError.words(for: error) == "notSent", "failed: Not Sent")
  await LateYo.tell(error, name: "lina", back: true)
  check(notices().isEmpty, "as before")
}
// Never queued: refused, with what to do first.
let unconfirmed = await tap(wait: true) { _ in throw YoError.Unconfirmed }
check(unconfirmed?.why == "Confirm their new key in Yo first." && unconfirmed?.queued == false && files().isEmpty, "refused: \(String(describing: unconfirmed))")

// In the outbox, the hub does not have it yet: never "sent" on the island, the widget or by Siri, no notification.
YoClient.waits = true
for island in [true, false] {
  (WidgetSent.notes, IntentSent.notes) = ([], [])
  let waiting = await tap(wait: true, island: island) { once in queues(once); return [] }
  check(waiting?.waitsToSend == true && waiting?.why == "waitingToSend. It goes by itself.", "said: \(String(describing: waiting))")
  await tap(island: island) { once in queues(once); return [] }
  check(YoSentActivity.shown == [.sending], "never sent: \(YoSentActivity.shown)")
  check(WidgetSent.notes == [true, true] && IntentSent.notes == [true, true], "the widget and the list say so too")
  check(notices().isEmpty && files().isEmpty, "nothing told, nothing kept: \(notices())")
}
YoClient.plain = {}
do {
  try await YoSend.send(to: "a", owner: owner)
  check(false, "not sent yet")
} catch {
  check(YoIntentError.words(for: error) == "waitingToSend", "the watch, CarPlay: \(error)")
  await LateYo.tell(error, name: "lina", back: true)
  check(notices().isEmpty, "no notification")
}
_ = kept()
await YoSend.sendLate(settled: true)
check(files().isEmpty && notices().isEmpty && IntentSent.notes.last == true, "sent late into the outbox")
YoClient.waits = false

// Any other error once it is queued: refused for good is told so, what the outbox still has is not.
for error in [YoError.Refused(status: 400), .NotOnYo, .Blocked, .Replaced] {
  await tap { once in queues(once); throw error }
  check(YoSentActivity.shown == [.failed] && files().isEmpty, "refused: \(error)")
}
for error in [YoError.State, .Network(message: "")] {
  (WidgetSent.notes, IntentSent.notes) = ([], [])
  await tap { once in queues(once); throw error }
  check(YoSentActivity.shown == [.sending] && notices().first?.body == "Open Yo to make sure it goes.", "waits: \(error)")
  check(WidgetSent.notes == [true] && IntentSent.notes.isEmpty, "never sent on the widget either: \(WidgetSent.notes)")
  await YoSend.sendLate(settled: true)
  check(files().isEmpty && notices().isEmpty, "and went: \(error)")
}

// The time ends with it in the outbox: nobody knows whether the hub has it, so nobody says "sent".
await tap { once in queues(once); ProcessInfo.expire(); return [] }
check(YoSentActivity.shown == [.sending, .sending], "cut off: \(YoSentActivity.shown)")
await YoSend.sendLate(settled: true)
reset()
YoClient.plain = { SharedAccess.requestEnded = true }
IntentSent.notes = []
do {
  try await YoSend.send(to: "a", owner: owner)
  check(false, "cut off, not sent")
} catch {
  check(YoIntentError.words(for: error) == "waitingToSend" && IntentSent.notes == [true], "cut off: \(error)")
}
YoClient.plain = {}

// The list's note says when it began, before the core made the Yo: noted with the time after it, the Yo that ended would
// count as older than itself ("Not Delivered" gone from the bar).
for waits in [false, true] {
  YoClient.waits = waits
  nonisolated(unsafe) var made = Date.distantPast
  let makes = { Thread.sleep(forTimeInterval: 0.01); made = .now; Thread.sleep(forTimeInterval: 0.01) }
  func early(_ what: String) {
    check(IntentSent.began <= made && IntentSent.began > made - 60, "\(what), waits \(waits): \(IntentSent.began) \(made)")
    IntentSent.began = .distantPast
  }
  for wait in [false, true] {
    await tap(wait: wait) { once in makes(); queues(once); return [] }
    early("tapped, wait \(wait)")
  }
  YoClient.plain = makes
  try? await YoSend.send(to: "a", owner: owner)
  early("Siri")
  YoClient.plain = {}
  _ = kept()
  YoClient.once = { once in makes(); queues(once); return [] }
  await YoSend.sendLate(settled: true)
  early("late")
}
YoClient.waits = false
reset()

// No island: a refusal is told at once, and no file stays for it.
for wait in [false, true] {
  await tap(wait: wait, island: false) { _ in throw YoError.NotOnYo }
  check(wait || notices().first.map { $0.title == notSentWords && $0.body == "Not on Yo." && !$0.waits } == true, "told")
  check(files().isEmpty, "left behind: \(files())")
}
clearNotices()

// What an older version left without its Yo goes at sign-out.
_ = kept()
try Data().write(to: LateYo.shared!.appendingPathComponent("x.told"))
reset()
print("yo send: ok")
