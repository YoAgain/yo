// App Intents for the Action button, controls, widgets, Shortcuts and Siri. Sends open the state as a guest in the App
// Group (readable after first unlock), so they work while locked. Compiled into the app and YoControls; the system
// runs each where it chooses.
import ActivityKit
import AppIntents
import Foundation
import Security
import WidgetKit
import YoCore

struct FriendEntity: AppEntity {
  static let typeDisplayRepresentation: TypeDisplayRepresentation = "Friend or Group"
  static let defaultQuery = FriendQuery()

  /// A user id, a name before the first Yo, or "group:" and the group's id.
  let id: String
  let name: String
  /// A bot: "/" before its name, as its bar shows it.
  let bot: Bool

  var title: String { ShareBridge.Friend.title(name, to: id, bot: bot) }

  var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(title)") }

  init(_ friend: ShareBridge.Friend) {
    (id, name, bot) = (friend.to, friend.name, friend.bot == true)
  }
}

extension ShareBridge.Friend {
  /// A group's with one "#", as its bar shows it, whether the name brings its own or not (usernames can't hold one).
  var title: String { Self.title(name, to: to, bot: bot == true) }

  static func title(_ name: String, to: String, bot: Bool = false) -> String {
    listBarTitle(name: name, group: to.hasPrefix("group:"), bot: bot)
  }
}

extension ShareBridge.Friend {
  /// The friends a heard name means, the best first: the name itself, then names holding it, then names it sounds
  /// like (Siri hears "Lena" for lina): at most two letters apart, or the same first three; only the closest are kept.
  /// Case, accents and a group's "#" don't count.
  static func heard(_ name: String, in friends: [Self]) -> (friends: [Self], exact: Bool) {
    func key(_ name: String) -> [Character] {
      Array(name.trimmingCharacters(in: .whitespacesAndNewlines).drop(while: { $0 == "#" })
        .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current))
    }
    let query = key(name)
    guard !query.isEmpty else { return ([], false) }
    let keyed = friends.map { (friend: $0, keys: [key($0.name), key($0.title)]) }
    let exact = keyed.filter { $0.keys.contains(query) }.map(\.friend)
    if !exact.isEmpty { return (exact, true) }
    let holding = keyed.filter { $0.keys.contains { $0.count > query.count && String($0).contains(String(query)) } }
    if !holding.isEmpty { return (holding.map(\.friend), false) }
    let limit = min(2, max(1, query.count / 3))
    let near = keyed.compactMap { entry -> (friend: Self, distance: Int)? in
      let distance = entry.keys.map { distanceBetween($0, query) }.min() ?? .max
      let prefix = query.count >= 3 && entry.keys.contains { $0.starts(with: query.prefix(3)) }
      guard distance <= limit || prefix else { return nil }
      return (entry.friend, distance)
    }
    guard let best = near.map(\.distance).min() else { return ([], false) }
    return (near.filter { $0.distance == best }.map(\.friend), false)
  }

  /// Letters to change, add or drop to turn one into the other (Levenshtein).
  private static func distanceBetween(_ a: [Character], _ b: [Character]) -> Int {
    var row = Array(0...b.count)
    for (i, x) in a.enumerated() {
      var previous = row[0]
      row[0] = i + 1
      for (j, y) in b.enumerated() {
        let next = min(row[j + 1] + 1, row[j] + 1, previous + (x == y ? 0 : 1))
        previous = row[j + 1]
        row[j + 1] = next
      }
    }
    return row[b.count]
  }
}

/// In the list's order; a group is found with or without its "#", a name also as Siri may mishear it.
struct FriendQuery: EntityStringQuery {
  private var all: [FriendEntity] { (ShareBridge.readList()?.friends ?? []).map(FriendEntity.init) }

  func entities(for identifiers: [String]) async throws -> [FriendEntity] {
    all.filter { identifiers.contains($0.id) }
  }

  func entities(matching string: String) async throws -> [FriendEntity] {
    ShareBridge.Friend.heard(string, in: ShareBridge.readList()?.friends ?? []).friends.map(FriendEntity.init)
  }

  func suggestedEntities() async throws -> [FriendEntity] { all }
}

enum YoIntentError: Error, Equatable, CustomLocalizedStringResourceConvertible {
  case signedOut
  case noYoYet
  case notNow
  /// iOS cut it off: Yo sends it as soon as it runs again, or says that it did not (LateYo).
  case later
  /// It failed where nobody knows whether the core's outbox has it (`LateYo.Step.going`).
  case unsure
  /// It did not fail: for their new key, or their update. `queued`: in the core's outbox; sent again, it would go twice.
  case waits(ProductWait)
  case refused(String)

  var localizedStringResource: LocalizedStringResource {
    switch self {
    case .signedOut: "Open Yo once to sign in."
    case .noYoYet: LocalizedStringResource(String.LocalizationValue(productText(text: .noAnswerYet, lang: .english)))
    case .notNow: "Not sent. Yo could not reach the internet."
    case .later: "Not sent yet. Open Yo to send it."
    case .unsure: "It may not have been sent."
    case .waits(let wait): LocalizedStringResource(String.LocalizationValue(wait.sentence))
    case .refused(let why): "Not sent: \(why)."
    }
  }

  /// It goes by itself, once what it waits for is done.
  var queued: Bool { if case .waits(let wait) = self { wait.queued } else { false } }

  /// It only waits its turn (no connection, a limit): said where the tap shows, never a notification.
  var waitsToSend: Bool { if case .waits(let wait) = self { wait.text == .waitingToSend } else { false } }

  /// On a bar.
  static func words(for error: Error) -> String {
    if case .waits(let wait) = error as? YoIntentError { wait.words } else { productText(text: .notSent, lang: .english) }
  }

  /// Not over with this try: what became of it is told later (LateYo).
  var open: Bool { self == .later || self == .unsure }

  /// After "No Yo to lina.".
  var why: String {
    switch self {
    case .signedOut: "Open Yo once to sign in."
    case .noYoYet: "Nobody sent you a Yo yet."
    case .notNow: "Yo could not reach the internet."
    case .later: "Open Yo to send it."
    case .unsure: "It may not have been sent."
    case .waits(let wait): wait.sentence
    case .refused(let why): why.prefix(1).uppercased() + why.dropFirst() + "."
    }
  }
}

/// Siri and Shortcuts `wait` for the outcome and say it; the Action button, controls and widgets return once the
/// island stands (YoSend.dispatch).
enum IntentYo {
  /// No friend (a control left unconfigured): `choose` opens Yo.
  static func send(
    _ friend: FriendEntity?, wait: Bool, choose: () async throws -> Void = {}
  ) async throws -> some IntentResult & ProvidesDialog {
    guard let friend else {
      YoSend.count("noFriend", expected: true)
      try await choose()
      return .result(dialog: "Choose a friend in Yo.")
    }
    let timing = YoSentActivity.Timing()
    guard let list = ShareBridge.readList() else {
      YoSend.count("signedOut")
      throw YoIntentError.signedOut
    }
    // The name as the list shows it now: a control keeps the friend as it was picked.
    let shown = list.friends.first { $0.to == friend.id }
      ?? list.friends.first { $0.name.caseInsensitiveCompare(friend.name) == .orderedSame }
    let name = shown?.title ?? friend.title
    let outcome = await YoSend.dispatch(
      to: friend.id, owner: list.owner, shown: (name: name, color: shown?.color, back: false), timing: timing,
      wait: wait)
    if outcome == .later { return .result(dialog: "Yo to \(name) is not sent yet. Open Yo to send it.") }
    if let outcome, outcome == .unsure || outcome.queued { return .result(dialog: "Yo to \(name)? \(outcome.why)") }
    if let outcome { return .result(dialog: "No Yo to \(name). \(outcome.why)") }
    return .result(dialog: "Yo to \(name)!")
  }

  static func back(wait: Bool) async throws -> some IntentResult & ProvidesDialog {
    let timing = YoSentActivity.Timing()
    guard let last = ShareBridge.readLastYo() else {
      YoSend.count("noYoYet", expected: true)
      await YoSentActivity.showNobody()
      throw YoIntentError.noYoYet
    }
    let bar = ShareBridge.readList()?.friends.first { $0.to == last.to }
    let name = bar?.title ?? last.name
    let outcome = await YoSend.dispatch(
      to: last.to, owner: last.owner, shown: (name: name, color: bar?.color, back: true), timing: timing, wait: wait)
    if outcome == .later { return .result(dialog: "Yo back to \(name) is not sent yet. Open Yo to send it.") }
    if let outcome, outcome == .unsure || outcome.queued { return .result(dialog: "Yo back to \(name)? \(outcome.why)") }
    if let outcome { return .result(dialog: "No Yo back to \(name). \(outcome.why)") }
    return .result(dialog: "Yo back to \(name)!")
  }
}

/// A LiveActivityIntent: the system runs it in the app's process, where the island may start (YoActivity.swift).
struct SendYoIntent: LiveActivityIntent {
  static let title: LocalizedStringResource = "Send Yo"
  static let description = IntentDescription("Sends one Yo to a friend or group, without opening Yo.")
  static let supportedModes: IntentModes = .background
  static let authenticationPolicy: IntentAuthenticationPolicy = .alwaysAllowed

  @Parameter(title: "Friend", requestValueDialog: "To whom?")
  var friend: FriendEntity

  static var parameterSummary: some ParameterSummary { Summary("Send Yo to \(\.$friend)") }

  init() {}

  init(friend: FriendEntity) {
    self.friend = friend
  }

  func perform() async throws -> some IntentResult & ProvidesDialog { try await IntentYo.send(friend, wait: true) }
}

/// Send Yo's non-waiting twin for controls and widgets; not offered in Shortcuts. A control with no friend chosen
/// can't be asked "To whom?" (Control Center, the Lock Screen, the Action button): it opens Yo instead, unlocking
/// first, where a tap on a name sends the Yo.
struct SendYoNowIntent: LiveActivityIntent {
  static let title: LocalizedStringResource = "Send Yo"
  static let description = IntentDescription("Sends one Yo to a friend or group, without opening Yo.")
  static let supportedModes: IntentModes = [.background, .foreground(.dynamic)]
  static let authenticationPolicy: IntentAuthenticationPolicy = .alwaysAllowed
  static let isDiscoverable = false

  @Parameter(title: "Friend")
  var friend: FriendEntity?

  static var parameterSummary: some ParameterSummary { Summary("Send Yo to \(\.$friend)") }

  init() {}

  init(friend: FriendEntity) {
    self.friend = friend
  }

  func perform() async throws -> some IntentResult & ProvidesDialog {
    try await IntentYo.send(friend, wait: false) { try await continueInForeground(alwaysConfirm: false) }
  }
}

/// Back to ShareBridge.LastYo.
struct YoBackIntent: LiveActivityIntent {
  static let title: LocalizedStringResource = "Yo Back"
  static let description = IntentDescription("Sends a Yo back to whoever sent you the last one, without opening Yo.")
  static let supportedModes: IntentModes = .background
  static let authenticationPolicy: IntentAuthenticationPolicy = .alwaysAllowed

  func perform() async throws -> some IntentResult & ProvidesDialog { try await IntentYo.back(wait: true) }
}

/// Yo Back's non-waiting twin for controls and widgets; not offered in Shortcuts.
struct YoBackNowIntent: LiveActivityIntent {
  static let title: LocalizedStringResource = "Yo Back"
  static let description = IntentDescription("Sends a Yo back to whoever sent you the last one, without opening Yo.")
  static let supportedModes: IntentModes = .background
  static let authenticationPolicy: IntentAuthenticationPolicy = .alwaysAllowed
  static let isDiscoverable = false

  func perform() async throws -> some IntentResult & ProvidesDialog { try await IntentYo.back(wait: false) }
}

/// The widgets' "Sent Yo!" on a friend's bar for a moment (YoWidgets.swift); `waits`: "Waiting to Send" instead.
struct WidgetSent: Codable, Sendable {
  let to: String
  var back = false
  var waits: Bool?
  let until: Date

  static let shown: TimeInterval = Double(productDisplayTiming().widgetSentSecs)

  private static var file: URL? { ShareBridge.container?.appending(path: "widget-sent.json") }

  static func note(to: String, back: Bool = false, waits: Bool = false) {
    guard let file,
      let data = try? JSONEncoder().encode(WidgetSent(to: to, back: back, waits: waits, until: .now + shown))
    else { return }
    try? data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    WidgetCenter.shared.reloadAllTimelines()
  }

  static func read(now: Date = .now) -> WidgetSent? {
    guard let file, let data = try? Data(contentsOf: file),
      let sent = try? JSONDecoder().decode(WidgetSent.self, from: data), sent.until > now
    else { return nil }
    return sent
  }
}

/// `openAppWhenRun`: a custom URL scheme is refused to intents ("launch is prohibited").
struct YoCameraIntent: AppIntent {
  static let title: LocalizedStringResource = "Yo Camera"
  static let description = IntentDescription("Opens Yo in the camera.")
  static let openAppWhenRun = true

  @MainActor func perform() async throws -> some IntentResult {
    AppRoute.shared.camera = true
    return .result()
  }
}

struct OpenYoIntent: AppIntent {
  static let title: LocalizedStringResource = "Open Yo"
  static let description = IntentDescription("Opens Yo.")
  static let openAppWhenRun = true

  func perform() async throws -> some IntentResult { .result() }
}

/// Where an intent that opens the app asks it to go (FriendList takes it).
@MainActor @Observable final class AppRoute {
  static let shared = AppRoute()
  var camera = false
  /// A friend's bar to show (a Spotlight result opened): its target (ShareBridge.Friend.to).
  var friend: String?
}

/// A Yo from outside the app, sent as a guest; Yos that came meanwhile are notified as the service would.
enum YoSend {
  /// What became of a try.
  private enum Sent {
    /// It went. `cut`: the outbox has it, the time ended before the hub's answer could be noted; it waits for all
    /// anyone knows.
    case went(cut: Bool)
    /// Another try of the same Yo has it.
    case elsewhere
    case not(YoIntentError)

    var failed: YoIntentError? {
      switch self {
      case .not(let error): error
      case .went(cut: true): .waits(productWaitToSend())
      case .went(cut: false), .elsewhere: nil
      }
    }
    var outcome: YoSentAttributes.ContentState.Outcome {
      switch failed {
      case nil: if case .elsewhere = self { .sending } else { .sent }
      case .later, .unsure: .sending
      case .some(let failed): failed.queued ? .sending : .failed
      }
    }
  }

  /// The Yos this process is sending now: `sendLate` leaves them alone.
  private enum Trying {
    private static let gate = NSLock()
    nonisolated(unsafe) private static var ids: Set<String> = []

    static func begin(_ late: LateYo?) -> Bool { late.map { late in gate.withLock { ids.insert(late.tap.id).inserted } } ?? true }
    static func end(_ late: LateYo?) { if let late { _ = gate.withLock { ids.remove(late.tap.id) } } }
  }

  static func send(to target: String, owner: String) async throws {
    let began = Date.now
    let lifetime = SharedAccess.Lifetime()
    let sent = await CoreThreads.run { lifetime.run { sendNow(to: target, owner: owner) } }
    lifetime.stop()
    if let failed = sent.failed {
      if failed.waitsToSend { IntentSent.note(to: target, back: true, began: began, waits: true) }
      throw failed
    }
    IntentSent.note(to: target, back: true, began: began)
  }

  /// The island first ("sending", as early as iOS lets it), then the Yo. Without `wait` it returns once the island
  /// stands, so iOS's running mark does not stay for the network's time; performExpiringActivity keeps the process up
  /// for the send, and if that time ends first the turn is revoked (no lock held into a suspension) and the Yo goes
  /// later, or its sender is told (LateYo). With `wait`: nil when it went.
  @discardableResult
  static func dispatch(
    to target: String, owner: String, shown: (name: String, color: Int?, back: Bool), timing: YoSentActivity.Timing,
    wait: Bool = false
  ) async -> YoIntentError? {
    let began = Date.now
    let name = ShareBridge.Friend.title(shown.name, to: target)
    let late = LateYo.shared.flatMap {
      LateYo.keep(.init(to: target, owner: owner, name: shown.name, back: shown.back, at: .now), in: $0)
    }
    _ = Trying.begin(late)
    let activity = await YoSentActivity.start(name: name, color: shown.color, back: shown.back)
    timing.mark(activity == nil ? "activity none" : "activity requested")
    let lifetime = SharedAccess.Lifetime()
    let box = YoSentActivity.Box(activity)
    /// Whether it is still to be told: a notification for what nobody sees otherwise.
    @Sendable func ended(_ sent: Sent) -> Bool {
      timing.mark(sent.failed == nil ? "sent" : "not sent")
      switch sent {
      case .went(cut: false):
        WidgetSent.note(to: target, back: shown.back)
        self.sent?()
        IntentSent.note(to: target, back: shown.back, began: began)
        late?.settle()
        return false
      // The app notes it as it opens (`sendLate`).
      case .went(cut: true):
        WidgetSent.note(to: target, back: shown.back, waits: true)
        return true
      case .elsewhere: return false
      case .not(let failed) where failed.open: return true
      case .not(let failed):
        if failed.waitsToSend {
          WidgetSent.note(to: target, back: shown.back, waits: true)
          IntentSent.note(to: target, back: shown.back, began: began, waits: true)
        }
        late?.settle()
        return false
      }
    }
    /// Whether a notification is to say it: no island, or one that has no room for what to do.
    @Sendable func unseen(_ failed: YoIntentError) -> Bool {
      !failed.open && !failed.waitsToSend && (box.activity == nil || failed.queued)
    }
    // The intent's own request keeps the process up while it runs; its end (or ours) revokes the turn.
    @Sendable func sendHere() async -> YoIntentError? {
      var sent = Sent.not(.later)
      // Cut off while the intent still runs (iOS took back the turn, not the request): once more in its own time.
      for _ in 0..<2 where sent.failed == .later {
        let lifetime = SharedAccess.Lifetime()
        sent = await CoreThreads.run { lifetime.run { sendNow(to: target, owner: owner, late: late) } }
        lifetime.stop()
      }
      if ended(sent) { await late?.tell() }
      if !wait, let failed = sent.failed, unseen(failed) { await late?.tell(failed) }
      await YoSentActivity.finish(box.activity, as: sent.outcome)
      Trying.end(late)
      return sent.failed
    }
    if wait { return await sendHere() }
    // Called expired before it ran (the app's background time is spent): the intent's own time sends it. Ended
    // mid-send: the notification is planned and the island settled before the expiry block returns, as iOS suspends
    // right after.
    let ran = await withCheckedContinuation { (resume: CheckedContinuation<Bool, Never>) in
      let begun = Begun(resume)
      ProcessInfo.processInfo.performExpiringActivity(withReason: "Yo") { expired in
        guard !expired else {
          lifetime.stop()
          if begun.first(false) { return }
          late?.tellWaiting()
          Trying.end(late)
          // The step first: what became of it is noted before its file goes.
          let step = late?.step
          let outcome: YoSentAttributes.ContentState.Outcome =
            if let real = begun.outcome { real } else {
              switch step {
              case .due, .going, .queued: .sending
              // Could not be kept; or another process is done with it, and tells it if it did not go.
              case nil: late == nil ? .failed : .sending
              }
            }
          return YoSentActivity.finishWaiting(box.activity, as: outcome)
        }
        guard begun.first(true) else { return }
        let sent = CoreThreads.wait { lifetime.run { sendNow(to: target, owner: owner, late: late) } }
        lifetime.stop()
        begun.outcome = sent.outcome
        if ended(sent) { late?.tellWaiting() }
        if let failed = sent.failed, unseen(failed) { late?.tellWaiting(failed) }
        Trying.end(late)
        YoSentActivity.finishWaiting(box.activity, as: sent.outcome)
      }
    }
    if !ran {
      timing.mark("no background time")
      return await sendHere()
    }
    return nil
  }

  /// The Yos iOS cut off, now that the app runs: those still young enough go, the others are told. `settled`: what
  /// the core's outbox had is sent (`gone`), or the app shows it waiting.
  static func sendLate(settled: Bool, gone: Bool = false) async {
    guard let folder = LateYo.shared else { return }
    for late in LateYo.all(in: folder) where Trying.begin(late) {
      defer { Trying.end(late) }
      let tap = late.tap
      switch late.step {
      case nil: break
      case .queued:
        guard settled else { break }
        IntentSent.note(to: tap.to, back: tap.back, began: tap.at, at: tap.at, waits: !gone)
        late.settle()
      case .due where !late.over:
        let lifetime = SharedAccess.Lifetime()
        let began = Date.now
        let sent = await CoreThreads.run { lifetime.run { sendNow(to: tap.to, owner: tap.owner, late: late) } }
        lifetime.stop()
        switch sent {
        case .went(cut: false):
          count("sent later", expected: true)
          IntentSent.note(to: tap.to, back: tap.back, began: began)
          late.settle()
        case .elsewhere: break
        case .went(cut: true), .not(.later), .not(.unsure), .not(.notNow): await late.tell()
        case .not(let failed) where failed.waitsToSend:
          IntentSent.note(to: tap.to, back: tap.back, began: began, waits: true)
          late.settle()
        // Another account now: nobody here waits for it.
        case .not(.signedOut): late.settle()
        case .not(let failed):
          late.untell()
          await late.tell(failed)
          late.done()
        }
      // Its process ended in it: told in time, over what was planned while it was still to go.
      case .going where !late.over: await late.tell()
      case .due, .going:
        count("too late", expected: true)
        if !late.told { await late.tell() }
        late.done()
      }
    }
  }
  /// Resumes the intent once, from whichever call of the expiring activity's block came first.
  private final class Begun: @unchecked Sendable {
    private let lock = NSLock()
    private var ended: YoSentAttributes.ContentState.Outcome?
    /// What became of the Yo, for the expired call that comes while the first one is still telling it.
    var outcome: YoSentAttributes.ContentState.Outcome? {
      get { lock.withLock { ended } }
      set { lock.withLock { ended = newValue } }
    }
    private var resume: CheckedContinuation<Bool, Never>?
    init(_ resume: CheckedContinuation<Bool, Never>) { self.resume = resume }

    func first(_ ran: Bool) -> Bool {
      guard let resume = lock.withLock({ () -> CheckedContinuation<Bool, Never>? in
        defer { self.resume = nil }
        return self.resume
      }) else { return false }
      resume.resume(returning: ran)
      return true
    }
  }

  /// Set by the app: a success haptic (plays only in front).
  nonisolated(unsafe) static var sent: (@Sendable () -> Void)?

  /// Every failure is counted for the admin page. `late`: the Yo as kept for a later try.
  private static func sendNow(to target: String, owner: String, late: LateYo? = nil) -> Sent {
    let client: YoClient
    // Under the notification service's lock wait (NotificationService.lockWait, 10 s), so a push meanwhile is read.
    switch Guest.opened(within: 8, timeout: 8) {
    case .success(let opened): client = opened
    case .failure(let failure):
      if late != nil, SharedAccess.requestEnded {
        count("cut off opening", expected: true)
        return .not(.later)
      }
      // Before the first unlock since a restart: expected.
      let locked: Bool = if case .keychain(let status) = failure { status == errSecInteractionNotAllowed } else { false }
      count("open " + reason(failure), expected: locked)
      return .not(.notNow)
    }
    guard Hub.bytes(client.userId())?.base64EncodedString() == owner else {
      count("otherAccount")
      return .not(.signedOut)
    }
    do {
      let events: [YoEvent]
      if let late {
        guard let sent = try client.sendOnce(target: sendTarget(to: target), kind: .yo, once: late) else {
          return late.step == .due ? .not(.later) : .elsewhere
        }
        events = sent
      } else {
        events = try client.send(target: sendTarget(to: target), kind: .yo)
      }
      notify(events, client: client)
      if SharedAccess.requestEnded { return .went(cut: true) }
      if let wait = client.sendWaits(target: sendTarget(to: target)) { return .not(.waits(wait)) }
      return .went(cut: false)
    } catch let error as YoError where ProductWait.of(error) != nil {
      let reason = switch error {
      case .Outdated: "outdated"
      case .Held: "held"
      default: "unconfirmed"
      }
      count(reason, expected: true)
      return .not(ProductWait.of(error).map { .waits($0) } ?? .notNow)
    } catch YoError.NotOnYo {
      count("notOnYo", expected: true)
      return .not(.refused("not on Yo"))
    } catch YoError.Blocked {
      count("blocked", expected: true)
      return .not(.refused("blocked"))
    } catch YoError.GroupEmpty {
      count("groupEmpty", expected: true)
      return .not(.refused("the group is empty"))
    } catch YoError.Refused(429) {
      // The hub's limit, and only a name to send to (a user's or a group's Yo the core keeps and sends).
      count("limited", expected: true)
      return .not(late?.step == .due ? .later : .refused("too many Yos at once, try again in a minute"))
    } catch let error as YoError where retryLater(error: error) {
      // iOS took the turn back before the Yo was queued: no failure, it goes later.
      if late?.step == .due, SharedAccess.requestEnded || SharedAccess.isUnavailable(error) {
        count("cut off", expected: true)
        return .not(.later)
      }
      count("later " + described(error))
      return late?.step == .queued ? .went(cut: true) : .not(.notNow)
    } catch {
      count("error " + described(error))
      Diagnostics.record(error)
      if refusedForGood(error) { return .not(.refused("try again in Yo")) }
      return switch late?.step {
      case .going: .not(.unsure)
      // The error is about something after it (LateYo's table).
      case .queued: .went(cut: true)
      case .due, nil: .not(.refused("try again in Yo"))
      }
    }
  }

  /// It did not go and never will, queued before or not: the hub took it for no delivery, or this phone is out.
  private static func refusedForGood(_ error: Error) -> Bool {
    switch error as? YoError {
    case .Refused, .Replaced: true
    default: false
    }
  }

  static func count(_ reason: String, expected: Bool = false) {
    let process = Bundle.main.bundleURL.pathExtension == "appex" ? "extension" : "app"
    CountedErrors.record(domain: "IntentSend", place: "YoSend." + process, code: reason, expected: expected)
  }

  /// Without URLs (they could name someone), at most 120 characters.
  private static func described(_ error: Error) -> String {
    let text = String(describing: error)
      .replacingOccurrences(of: #"[a-z]+://\S+"#, with: "<url>", options: .regularExpression)
    return String(text.prefix(120))
  }

  private static func reason(_ failure: Guest.Failure) -> String {
    switch failure {
    case .noGroup: "noGroup"
    case .keychain(let status): "keychain/\(status)"
    case .noAccount: "noAccount"
    case .busy: "busy"
    case .restore(let error): "restore " + described(error)
    }
  }

  private static func notify(_ events: [YoEvent], client: YoClient) {
    let yos = ShareBridge.yos(
      in: events, name: { ShareBridge.name(of: $0, client: client) },
      group: { id in (try? client.groups())?.first { $0.id == id }?.name ?? "" },
      requests: ShareBridge.requests(of: client, in: events))
    guard !yos.isEmpty else { return }
    ShareBridge.noteLast(yos, client: client)
    Task { await ShareBridge.post(yos) }
  }
}
