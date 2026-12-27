// Yos through the hub (Rust core): sent from the list, and received while the list is on screen (the inbox's long
// wait). A plain Yo shows on its sender's bar for a moment; only photos and videos wait, until seen once.
import AVFoundation
import Intents
import Observation
import OSLog
import SwiftUI
import UIKit
import UserNotifications
import YoCore

struct Arrival: Equatable, Identifiable {
  let id: String
  let from: String
  /// A small picture of the photo, or of the video's first frame (the viewer reads the photo itself from `file`).
  var photo: UIImage? = nil
  var video: URL? = nil
  var file: URL? = nil
  /// Not downloaded yet: what it will be. On its bar, loading, from the moment its message comes; opened only once
  /// downloaded, written whole and checked.
  var pending: MediaFile.Kind? = nil

  var isVideo: Bool { video != nil || pending == .video }

  /// A photo's or video's id starts with its sender and the time (`Inbox.mediaID`).
  var sentAt: Date? { Self.sentAtMs(id).map { Date(timeIntervalSince1970: Double($0) / 1000) } }

  static func sentAtMs(_ id: String) -> UInt64? {
    let parts = id.split(separator: "/")
    return parts.count >= 2 ? UInt64(parts[1]) : nil
  }

  /// Oldest sent first, then by id: the order on a bar, whichever download finished first.
  static func older(_ a: Arrival, _ b: Arrival) -> Bool {
    (sentAtMs(a.id) ?? 0, a.id) < (sentAtMs(b.id) ?? 0, b.id)
  }

  /// How long ago, as stories say it: "now", "2m", "3h", "1d".
  static func age(_ date: Date, now: Date = .now) -> String { ShareBridge.age(date, now: now) }
}

@MainActor @Observable
final class Inbox {
  /// Settings › Encryption's "Hub Connected".
  var lastSync: Date?
  /// Counts each time Yos are ready for the list (`takeArrivals`): at most every `batchSeconds`, so a burst redraws
  /// the list a few times, not once per Yo.
  private(set) var arrived = 0
  /// Another device of this account sent these users a Yo (`YoEvent.sent`): their bars show "Sent Yo" as after a tap
  /// here. Counted, so the list takes them (`takeSentElsewhere`).
  private(set) var sentElsewhere = 0
  @ObservationIgnored private var sentUsers: [String] = []
  func takeSentElsewhere() -> [String] {
    defer { sentUsers = [] }
    return sentUsers
  }
  /// A device was linked to this account (`YoEvent.deviceAdded`): the list's "New device linked" banner.
  var deviceLinked = false
  /// This device was off so long that its inbox was full (`takeMissed`): said once.
  var yosMissing = false
  /// Yos of a long inbox that came after its first part (`syncPart`): shown, but no sound or haptic for each part.
  @ObservationIgnored private(set) var catchingUp = false
  @ObservationIgnored private var joining: Task<Void, Never>?

  /// Only in front, where it is seen; else with a later round.
  private func tellOfMissing(_ client: YoClient, accounts: AccountStore) async {
    guard UIApplication.shared.applicationState == .active,
      (try? await Hub.run(reportErrors: false, { try client.takeMissed() })) == true, client === accounts.client
    else { return }
    yosMissing = true
  }

  /// The banner, if a device joined that it did not tell of yet, as the hub lists them now; of the account signed in
  /// only. `anyway`: the hub not reachable just now, said all the same (a device more is never kept quiet).
  @discardableResult private func tellOfDevice(
    _ client: YoClient, accounts: AccountStore, anyway: Bool = false
  ) async -> Bool {
    var joined = anyway
    do { joined = try await Hub.run(reportErrors: false, { try client.deviceJoined() }) }
    catch YoError.Closed, YoError.Replaced { return false }
    catch {}
    guard joined, accounts.client === client else { return false }
    withAnimation(.smooth) { deviceLinked = true }
    accounts.devicesChanged()  // the banner may stand from the one before
    return true
  }

  /// After the approving tap: the hub is asked for a while whether the device is there. It may still be refused, or
  /// never come.
  func deviceApproved(_ client: YoClient, accounts: AccountStore) {
    joining?.cancel()
    joining = Task { [weak self] in
      for pause in joinPauses() {
        try? await Task.sleep(for: pause)
        guard !Task.isCancelled, let self, accounts.client === client else { return }
        if await self.tellOfDevice(client, accounts: accounts) { return }
      }
    }
  }
  /// Counts a service's answers (connected, ended): Settings › Services reads them again.
  var connectionsChanged = 0
  /// Sustained floods alone suppress list motion: more than twelve arrivals in one second.
  private(set) var busy = false
  @ObservationIgnored private var recentArrivals: [ContinuousClock.Instant] = []
  @ObservationIgnored private var lastArrival = ContinuousClock.now

  private func noteArrival() {
    let now = ContinuousClock.now
    lastArrival = now
    recentArrivals.removeAll { now - $0 >= .seconds(1) }
    if recentArrivals.count == 13 { recentArrivals.removeFirst() }
    recentArrivals.append(now)
    guard !busy, recentArrivals.count > 12 else { return }
    busy = true
    Perf.mark("flood.start")
    Task { [weak self] in
      while let deadline = self?.lastArrival.advanced(by: .milliseconds(1500)) {
        do { try await ContinuousClock().sleep(until: deadline) } catch { return }
        guard let self else { return }
        guard ContinuousClock.now - self.lastArrival >= .milliseconds(1500) else { continue }
        self.busy = false
        self.recentArrivals.removeAll(keepingCapacity: true)
        Perf.mark("flood.end")
        return
      }
    }
  }
  /// The Yos that came since the list last took them, in order (the photos stay in `unseenMedia`).
  @ObservationIgnored private var ready: [Arrival] = []
  @ObservationIgnored private var gathering = false
  @ObservationIgnored private var came = 0
  // Allow the 160 ms count transition to finish between batches.
  static let batchSeconds = 0.2
  /// Group members' names by user id, as their Yos came: who a group's photo is from in the viewer.
  var memberNames: [String: String] = [:]
  /// Contacts seen so far, by user id: updated per event or send instead of reading the whole list every time.
  @ObservationIgnored private var contactsByUser: [String: YoContact] = [:]
  @ObservationIgnored private weak var contactsClient: YoClient?
  /// Users updated while `respell` is paging contacts: skipped when `respell` seeds/reconciles so newer state stays.
  @ObservationIgnored private var updatedDuringRespell: (client: ObjectIdentifier, users: Set<String>)?

  func noteContact(_ contact: YoContact, client: YoClient) {
    updateContacts([contact], client: client)
  }

  private func updateContacts(_ contacts: [YoContact], client: YoClient) {
    if contactsClient !== client {
      contactsByUser = [:]
      contactsClient = client
    }
    guard !contacts.isEmpty else { return }
    let tracking = updatedDuringRespell?.client == ObjectIdentifier(client)
    for contact in contacts {
      contactsByUser[contact.user] = contact
      if tracking { updatedDuringRespell?.users.insert(contact.user) }
    }
  }

  private func applyRequests(_ requests: Set<String>, client: YoClient, friends: Friends) {
    friends.markRequests(requests)
    if contactsClient === client {
      let tracking = updatedDuringRespell?.client == ObjectIdentifier(client)
      for (user, contact) in contactsByUser where !contact.accepted && !requests.contains(user) {
        contactsByUser[user] = nil
        if tracking { updatedDuringRespell?.users.insert(user) }
      }
    }
  }

  private func seedContacts(_ contacts: [YoContact], client: YoClient, friends: Friends) {
    if contactsClient !== client {
      contactsByUser = [:]
      contactsClient = client
    }
    let friendNames = Dictionary(
      friends.all.compactMap { friend in friend.user.map { ($0, friend.name) } },
      uniquingKeysWith: { first, _ in first })
    for contact in contacts {
      contactsByUser[contact.user] = contact
      if let name = friendNames[contact.user] ?? contact.handles.first ?? contact.name, name != "?", !name.isEmpty {
        memberNames[contact.user] = name
      }
    }
  }

  /// Who a group's photo or video is from (their user id, hex): its id is the group's id (64 hex, spec 3.4), the
  /// sender's (32 hex), then the rest (`mediaID`).
  static func sender(of arrival: Arrival) -> String? {
    let head = arrival.id.split(separator: "/").first.map(String.init) ?? ""
    return head.count == 96 ? String(head.suffix(32)) : nil
  }
  /// Notifications already taken in, so one tapped and one collected on opening count once (the newest 2000).
  @ObservationIgnored private var taken: Set<String> = []
  @ObservationIgnored private var takenOrder: [String] = []
  private static let takenKept = 2000
  /// Photos and videos not yet seen, by `mediaKey`, oldest first: kept on this iPhone until then (ReceivedMedia).
  private var unseenMedia: [String: [Arrival]] = [:] {
    didSet { mediaChanges += 1 }
  }
  /// Counts changes of the photos and videos waiting: the list's signs follow it.
  private(set) var mediaChanges = 0

  func unseen(id: String) -> Arrival? {
    for kept in unseenMedia.values { if let found = kept.first(where: { $0.id == id }) { return found } }
    return nil
  }

  func media(for friend: Friend) -> [Arrival]? { unseenMedia[friend.mediaKey] }

  /// A group's by its id, a friend's by the sender's user id, which starts the media's id. Never by a name: two
  /// people may have had the same one (Friend.mediaKey).
  private static func mediaKey(_ arrival: Arrival) -> String {
    arrival.from.hasPrefix("group:") ? arrival.from : "user:" + (arrival.id.split(separator: "/").first.map(String.init) ?? "")
  }

  init() {
    // Only once Yo is in front: a launch in the background (Action button, silent push) sounds nothing.
    Launch.whenActive { [sounds] in sounds.prepare() }
    Launch.whenActive { [weak self] in
      Task { @MainActor in
        for arrival in await ReceivedMedia.shared.waiting() { self?.add(arrival) }
      }
    }
  }

  /// Noted as its message comes (`pending`), then the downloaded one in its place, in the order sent.
  private func add(_ arrival: Arrival) {
    Perf.timed("inbox.media.handoff") {
      let key = Self.mediaKey(arrival)
      var waiting = unseenMedia[key] ?? []
      if let at = waiting.firstIndex(where: { $0.id == arrival.id }) {
        // Downloaded now: in its placeholder's place. Never the other way round (a late placeholder after a restart).
        guard waiting[at].pending != nil, arrival.pending == nil else { return }
        waiting[at] = arrival
      } else {
        waiting.insert(arrival, at: waiting.firstIndex { Arrival.older(arrival, $0) } ?? waiting.endIndex)
      }
      unseenMedia[key] = waiting
    }
  }

  /// A photo or video that will not come (gone at the hub, or it does not open).
  private func drop(_ id: String) {
    unseenMedia = unseenMedia.compactMapValues { kept in
      let rest = kept.filter { $0.id != id }
      return rest.isEmpty ? nil : rest
    }
  }

  /// Signed out: what waited to be seen is gone (MediaStorage.clearAll deleted it).
  func forgetMedia() {
    joining?.cancel()
    joining = nil
    deviceLinked = false
    yosMissing = false
    catchingUp = false
    unsent.clear()  // the account's Yos kept to send again: not the next account's
    phoneOver()
    undelivered.clear()
    resending?.cancel()
    resending = nil
    unseenMedia = [:]
    ready = []
    uncounted = [:]
    taken = []
    takenOrder = []
    unsentSeen = []
    contactsByUser = [:]
    contactsClient = nil
    updatedDuringRespell = nil
    memberNames = [:]
  }

  /// A few players taking turns, so Yos close together sound over each other, as the original's did. Made off the
  /// main thread once Yo is in front (the session and players took a quarter of a second at launch).
  @ObservationIgnored private let sounds = InboxSounds()

  /// At most `soundsPerSecond` in any second: a burst sounds like many Yos without players fighting over the speaker.
  @ObservationIgnored private var sounded: [ContinuousClock.Instant] = []
  static let soundsPerSecond = 10

  /// "Yo back" right on the notification, as the original had, sent without opening the app.
  nonisolated static let category = ShareBridge.yoCategory
  nonisolated static let yoBack = ShareBridge.yoBackAction

  /// The profile grants Siri (the Simulator has none: its signature is all there is).
  private static let siriEntitled: Bool = {
    guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
      let raw = try? Data(contentsOf: url),
      let start = raw.range(of: Data("<?xml".utf8)), let end = raw.range(of: Data("</plist>".utf8), in: start.lowerBound..<raw.endIndex),
      let profile = try? PropertyListSerialization.propertyList(from: raw[start.lowerBound..<end.upperBound], format: nil) as? [String: Any]
    else { return true }
    return (profile["Entitlements"] as? [String: Any])?["com.apple.developer.siri"] as? Bool == true
  }()

  func askForNotifications() async {
    let center = UNUserNotificationCenter.current()
    ShareBridge.registerCategories()
    _ = try? await center.requestAuthorization(options: [.alert, .sound, .badge])
    // Siri (SiriKit messaging, CarPlay) right after, whatever the answer: only when the signature carries it (Yo Dev
    // may be signed without).
    if Self.siriEntitled, INPreferences.siriAuthorizationStatus() == .notDetermined {
      await withCheckedContinuation { done in
        INPreferences.requestSiriAuthorization { _ in done.resume() }
      }
    }
  }

  // MARK: The hub

  /// A Yo through the hub (spec 3.2): nil when it went, else what the bar says instead. A friend's Yos go in the order
  /// tapped (a burst waits here, not in threads blocked on the core); Yos to other friends go meanwhile. It has one number
  /// from here to its end, with the core or as "Not Sent": whatever ends or closes in between, it goes once (`UnsentYos`).
  func send(to friend: Friend, accounts: AccountStore, friends: Friends) async -> String? {
    look(accounts)
    let account = accounts.account?.userID
    let number = UUID().uuidString
    let end = await Task { () async -> YoEnd in await SendTime.shared.during { () async -> YoEnd in
      let failed = YoEnd(words: productText(text: .notSent, lang: .english))
      // The first to somebody (the core can not take it before the hub said who they are), or slow (no answer, a dead
      // connection, one before it): Yo may end before it does. Any other is with the core long before: nothing is written.
      let first = Stats.lastSent(to: friend.name) == nil
      let hold = Task {
        if !first { try? await Task.sleep(for: .milliseconds(500)) }
        guard !Task.isCancelled, account != nil, accounts.account?.userID == account else { return }
        holding.insert(number)
        unsent.hold(friend.key, to: friend.target, number)
      }
      await take(turn: friend.key)
      defer {
        hold.cancel()
        holding.remove(number)
        ended[number] = nil
        give(turn: friend.key)
      }
      // One waiting here never goes from the next account; the same one's client may be another, opened again.
      guard account != nil, accounts.account?.userID == account else { return failed }
      // Held as it waited here, it went with the others: told already.
      if holding.contains(number), !unsent.has(friend.key, number) { return YoEnd(words: ended[number] ?? nil) }
      // Tapped right after a cold start: up to 5 s for the core to open.
      var client = accounts.client
      if client == nil { client = await accounts.clientSoon(seconds: 5) { accounts.account?.userID == account } }
      guard accounts.account?.userID == account else { return failed }
      await settle(client, accounts)
      guard accounts.account?.userID == account else { return failed }
      if client !== accounts.client { client = accounts.client }
      return await sendNow(to: friend, client: client, number: number, accounts: accounts, friends: friends) { hold.cancel() }
    } }.value
    report(end, of: friend, accounts: accounts, friends: friends)
    return end.words
  }

  /// One Yo at a time to a friend, tapped now or kept from before.
  @ObservationIgnored private var turns: [UUID: [CheckedContinuation<Void, Never>]] = [:]
  private func take(turn key: UUID) async {
    guard turns[key] != nil else { return turns[key] = [] }
    await withCheckedContinuation { turns[key]?.append($0) }
  }
  private func give(turn key: UUID) {
    if turns[key]?.isEmpty != false { turns[key] = nil } else { turns[key]?.removeFirst().resume() }
  }
  /// The numbers of those tapped that are slow, and how one of them ended that went with the kept ones.
  @ObservationIgnored private var holding: Set<String> = []
  @ObservationIgnored private var ended: [String: String?] = [:]

  /// How a Yo ended: `words` on its bar (nil: "Sent Yo"), `problem` why, for the banner. `kept`: it did not go and waits
  /// here (`unsent`).
  struct YoEnd {
    var words: String?
    var problem: ProductProblem?
    var kept = false
  }

  /// The banner says why a Yo did not go. What the person has to set right for one that waits stays said for as long.
  private func report(_ end: YoEnd, of friend: Friend, accounts: AccountStore, friends: Friends) {
    // Their old app: the bar says "Needs Update" and the Yo waits for it; nothing failed here. A group nobody else is
    // in: the list asks to delete it, a "Not Sent · Tap to Retry" beside that would only fail again (as Android).
    // A request past the hub's bucket waits by itself: the bar says so, no banner (nothing went wrong, spec 3.3). One
    // that waits for a network does have one: why.
    guard let words = end.words, words != productText(text: .needsUpdate, lang: .english), words != Self.groupEmpty,
      words != Self.requestWaiting || end.kept, words != Self.confirmNewKey
    else { return }
    let retry: (@MainActor () -> Void)?
    if unsent.count(friend.key) > 0 || delivering != nil {
      retry = { self.resume(accounts: accounts, friends: friends) }
    } else { retry = nil }
    let phone = end.kept && words == Self.requestWaiting && end.problem.map(Problems.ofPhone) == true
    phoneOver()
    if phone {
      if let said = phoneSaid, said != end.problem { Problems.shared.resolve(said) }
      phoneSaid = end.problem
    }
    Problems.shared.report(end.problem ?? .notSent, stays: phone, retry: retry)
  }

  /// What the banner says of this phone for as long as a kept Yo waits for it.
  @ObservationIgnored private var phoneSaid: ProductProblem?
  private func phoneOver() {
    guard let said = phoneSaid, !unsent.phoneInTheWay else { return }
    phoneSaid = nil
    Problems.shared.resolve(said)
  }

  enum Lookup {
    /// The name as its owner writes it ("YoGPT").
    case found(user: String, name: String?, bot: Bool, key: Data)
    case noSuchUser
    /// No answer (offline, the server): why, for the banner.
    case unknown(ProductProblem)
  }

  func lookUp(_ name: String, accounts: AccountStore) async -> Lookup {
    guard let client = await accounts.clientSoon(seconds: 3) else { return .unknown(.failed) }
    do {
      guard let found = try await Hub.run({ try client.whois(name: name) }) else { return .noSuchUser }
      return .found(user: found.user, name: found.username, bot: found.bot, key: found.accountKey)
    } catch {
      return .unknown(Problems.problem(of: error))
    }
  }

  /// Friends added by a typed name while offline, asked now so each shows as its owner writes it.
  func identify(_ names: [String], accounts: AccountStore, friends: Friends) async {
    for name in names {
      if case .found(let user, let spelled, let bot, _) = await lookUp(name, accounts: accounts) {
        friends.found(name, user: user, spelled: spelled, bot: bot)
      }
    }
  }

  /// Once per opening: the core's spellings, stored groups after a link, and up to 20 typed-only friends looked up.
  private func respell(client: YoClient, accounts: AccountStore, friends: Friends) async {
    let clientID = ObjectIdentifier(client)
    updatedDuringRespell = (clientID, [])
    let had = Set(friends.all.compactMap(\.user))
    let (contacts, open) = (try? await Hub.run({
      (try ContactPages.contacts(client), (try? client.openRequestUsers()) ?? [])
    })) ?? (nil, [])
    let newer: Set<String>
    if updatedDuringRespell?.client == clientID {
      newer = updatedDuringRespell?.users ?? []
      updatedDuringRespell = nil
    } else {
      newer = []
    }
    if let contacts, client === accounts.client {
      let paged = contacts.filter { !newer.contains($0.user) }
      seedContacts(paged, client: client, friends: friends)
      friends.spell(paged)
      friends.markGone(paged)
      _ = friends.reconcile(paged, users: [], changedKeys: [])
      friends.restoreRequests(open, from: paged, had: had)
    }
    await readGroups(client: client, accounts: accounts, friends: friends)
    if let (events, fetchedContacts) = try? await Hub.run(reportErrors: false, { () throws -> ([YoEvent], [YoContact]) in
      guard !client.storedGroups().isEmpty else { return ([], []) }
      let events = try client.fetchStoredGroups(limit: 20)
      return (events, (try? ContactPages.forEvents(events, client: client)) ?? [])
    }), !events.isEmpty, client === accounts.client {
      await take(events, contacts: fetchedContacts, client: client, accounts: accounts, friends: friends)
    }
    let typed = friends.all.filter { $0.user == nil && $0.group == nil && !$0.blocked }.prefix(20).map(\.name)
    await identify(Array(typed), accounts: accounts, friends: friends)
  }

  static let groupEmpty = productText(text: .groupEmpty, lang: .english)
  /// The bar's words for a Yo the hub does not have yet (`sendWaits`): no connection, a limit, their key. It goes by
  /// itself.
  static let requestWaiting = productText(text: .waitingToSend, lang: .english)

  /// It waits in the outbox until their new key is confirmed (`Held`), or was not queued beside one that does.
  static let confirmNewKey = productText(text: .confirmNewKey, lang: .english)

  /// Nobody can give a number now: the account signed out, its client was opened again, or its file does not read.
  private struct NotNow: Error {}

  /// In the friend's turn. `again`: one of those kept, `tapped`: for a tap on its bar. `over`: it ended, one way or the other.
  private func sendNow(
    to friend: Friend, client: YoClient?, number: String, again: Bool = false, tapped: Bool = false,
    accounts: AccountStore, friends: Friends, over: () -> Void = {}
  ) async -> YoEnd {
    let account = accounts.account?.userID
    let network = networks
    let notSent = productText(text: .notSent, lang: .english)
    /// With the core, or it never goes.
    func done() {
      over()
      guard account != nil, accounts.account?.userID == account else { return }
      unsent.done(friend.key, number)
      phoneOver()
    }
    // No "Yo Not Sent Yet" can come from here on.
    var lost: Int?, failed: Bool?
    defer { if lost != nil { NotSentYet.shared.tried(number, failed: failed) } }
    do {
      guard let client else { throw NotNow() }
      try written()
      await NotSentYet.shared.before(number)
      lost = HubTransport.lost
      if let group = friend.group {
        return YoEnd(words: try await sendToGroup(
          group, friend, client: client, accounts: accounts, friends: friends, number: number, went: done))
      }
      return YoEnd(words: try await sendToFriend(
        friend, client: client, accounts: accounts, friends: friends, number: number, went: done))
    } catch YoError.NotOnYo where friend.group == nil {
      done()
      if let user = friend.user, let client, let contact = try? await Hub.run({ try client.contact(user: user) }),
        client === accounts.client
      {
        noteContact(contact, client: client)
        friends.markGone([contact])
      }
      return YoEnd(words: productText(text: .notOnYo, lang: .english), problem: .notOnYo)
    } catch YoError.GroupEmpty {
      done()
      return YoEnd(words: Self.groupEmpty)  // nobody left in it: the list offers to delete it
    } catch YoError.Blocked where friend.group == nil {
      done()
      return YoEnd(words: productText(text: .blocked, lang: .english), problem: .blocked)
    } catch where ProductWait.of(error) != nil {
      done()
      // One app is too old: the Yo waits in the outbox until they update.
      if case YoError.Outdated = error { deliverLater(accounts: accounts, friends: friends) }
      return YoEnd(words: ProductWait.of(error)?.words)
    } catch {
      failed = lost == HubTransport.lost
      if case YoError.Replaced = error, let client { accounts.replaced(client) }
      // Opening takes its time, and Yo may end in it: until then the hold keeps it.
      if case YoError.Closed = error { _ = await accounts.reopenClosed() }
      let full = await MediaStorage.isFull(for: error)
      over()
      // Signed out: nothing is kept for the next account.
      guard account != nil, accounts.account?.userID == account else { return YoEnd(words: notSent) }
      var problem = full ? .storageFull : Problems.problem(of: error)
      // This phone's clock or full storage: it waits as without a network, for a while. Of any other failure to save it
      // nothing could be said, and nobody would know what to do: the bar asks.
      let phone = Problems.ofPhone(problem)
      let passing: Bool
      switch error {
      // Its client was another's by then: it goes with the one there is next.
      case is NotNow, YoError.Replaced: passing = true
      // The core says which pass, the same on both phones.
      default: passing = full || (error as? YoError).map { yoGoesLater(error: $0) } ?? false
      }
      if passing, problem == .failed { problem = .waiting }
      if !passing { Perf.mark("send.refused \(error)") }
      // Kept first: only what is on the disk may say that it waits. Any other is kept for a tap on its bar ("Not Sent · Tap
      // to Retry"), never dropped.
      let waits = again
        ? unsent.stays(friend.key, waits: passing, tapped: tapped, phone: phone)
        : unsent.add(friend.key, to: friend.target, number, waits: passing, phone: phone)
      if waits, problem == .noConnection { problem = .waiting }
      if passing, !waits { problem = unsent.full ? .storageFull : problem == .waiting ? .noConnection : problem }
      // One came while it was asked, or its connection was found dead: again at once, no pause first.
      resendKept(soon: network != networks, accounts: accounts, friends: friends)
      return YoEnd(words: waits ? Self.requestWaiting : notSent, problem: problem, kept: true)
    }
  }

  /// Under its number, never without: none of it, no events, where the core had it before.
  private nonisolated static func send(
    _ target: SendTarget, _ number: String, _ numbers: YoUndelivered, _ client: YoClient
  ) throws -> [YoEvent] {
    try numbers.sendNumbered(target: target, kind: .yo, number: number, client: client) ?? []
  }

  /// What its bar says though it went.
  private func sendToGroup(
    _ group: String, _ friend: Friend, client: YoClient, accounts: AccountStore, friends: Friends, number: String, went done: () -> Void
  ) async throws -> String? {
    guard let numbers = await undelivered.numbers(client), client === accounts.client else { throw NotNow() }
    let account = accounts.account?.userID
    let (events, contacts, waits, waiting, unheld) = try await Hub.run {
      let events = try Self.send(.group(id: group), number, numbers, client)
      return (
        events, (try? ContactPages.forEvents(events, client: client)) ?? [], client.sendWaits(target: .group(id: group)),
        client.waiting(), client.waitingUnheld())
    }
    let went = Date.now
    done()  // first of all: it is not kept any more
    guard client === accounts.client else {  // signed out meanwhile: nothing of it stays
      // Or opened again: the outbox is the same.
      if waiting > 0, account != nil, accounts.account?.userID == account { deliverLater(accounts: accounts, friends: friends) }
      return nil
    }
    noteWaiting(waiting, unheld: unheld, accounts: accounts, friends: friends)
    await take(events, contacts: contacts, client: client, accounts: accounts, friends: friends)
    Stats.sentYo(to: friend.name, at: went)
    return waits?.words
  }

  /// The core keeps what the hub did not take and sends it; until the hub took it the banner says so. Not a request past
  /// its bucket: that one waits quietly (its bar says so) and goes by itself, at once with their yes.
  func noteWaiting(_ waiting: UInt32, unheld: UInt32, accounts: AccountStore, friends: Friends) {
    guard waiting > 0 else { return }
    if unheld > 0 { Problems.shared.report(.waiting, retry: { self.resume(accounts: accounts, friends: friends) }) }
    deliverLater(accounts: accounts, friends: friends)
  }

  /// What its bar says though it went.
  private func sendToFriend(
    _ friend: Friend, client: YoClient, accounts: AccountStore, friends: Friends, number: String, went done: () -> Void
  ) async throws -> String? {
    guard let numbers = await undelivered.numbers(client), client === accounts.client else { throw NotNow() }
    let account = accounts.account?.userID
    let target = friend.user ?? friend.name
    let friendUser = friend.user
    let friendSkeleton = friendUser == nil ? Username.skeleton(friend.name) : nil
    let (events, contacts, targetContact, waiting, unheld, waits) = try await Hub.run {
      try Perf.timed("send.core") {
        let events = try Self.send(.contact(id: target), number, numbers, client)
        let targetContact: YoContact? =
          if let friendUser {
            try? client.contact(user: friendUser)
          } else if let friendSkeleton {
            try? ContactPages.contact(client) { contact in
              contact.handles.contains { Username.skeleton($0) == friendSkeleton }
            }
          } else {
            nil
          }
        var contacts = (try? ContactPages.forEvents(
          events, excluding: targetContact.map { [$0.user] } ?? [], client: client)) ?? []
        if let targetContact { contacts.append(targetContact) }
        return (
          events, contacts, targetContact, client.waiting(), client.waitingUnheld(),
          client.sendWaits(target: .contact(id: targetContact?.user ?? target)))
      }
    }
    let went = Date.now
    done()  // first of all: it is not kept any more
    guard client === accounts.client else {  // signed out meanwhile: nothing of it stays
      // Or opened again: the outbox is the same.
      if waiting > 0, account != nil, accounts.account?.userID == account { deliverLater(accounts: accounts, friends: friends) }
      return nil
    }
    noteWaiting(waiting, unheld: unheld, accounts: accounts, friends: friends)
    if friend.user == nil, let targetContact {
      _ = friends.friend(user: targetContact.user, handles: targetContact.handles)
    }
    if let user = friend.user { await undelivered.sent(user, client: client) }
    await take(events, contacts: contacts, client: client, accounts: accounts, friends: friends)
    Stats.sentYo(to: friend.name, at: went)
    return waits?.words
  }

  /// The Yos kept here that are not on their way, for sure (`NotSentYet`).
  var unsentHere: Set<String>? { unsent.isRead ? Set(unsent.all.map(\.number).filter { NotSentYet.shared.isSure($0) }) : nil }
  /// Yos that are not with the core.
  @ObservationIgnored private let unsent = UnsentYos()
  var unsentCount: Int { unsent.all.count }
  /// The bars with a Yo kept here that failed, not for the network: they say "Not Sent · Tap to Retry".
  private(set) var unsentBars: Set<UUID> = []
  /// How a kept Yo ended, for its bar (nil: "Sent Yo"): nobody waits for the answer as after a tap.
  @ObservationIgnored var keptEnded: ((Friend, String?) -> Void)?
  @ObservationIgnored private var resending: Task<Void, Never>?
  /// What nobody got: "Not Delivered".
  let undelivered = UndeliveredYos()

  /// The bars follow what is kept, from the first look on.
  private func look(_ accounts: AccountStore) {
    if let account = accounts.account?.userID.base64EncodedString(), unsent.account != account { unsent.account = account }
    unsent.changed = { [weak self] bars in
      if self?.unsentBars != bars { self?.unsentBars = bars }
      NotSentYet.shared.changed()
    }
  }

  /// Those kept here that the core has: Yo ended before it was heard. All of them before the first new number, which makes
  /// the core forget those over an hour old: one forgotten would go a second time.
  private func settle(_ client: YoClient?, _ accounts: AccountStore) async {
    guard let client, !unsent.all.isEmpty, let numbers = await undelivered.numbers(client) else { return }
    let all = unsent.all
    let there = (try? await Hub.run { all.map { numbers.hasTap(number: $0.number, client: client) } }) ?? []
    guard client === accounts.client else { return }
    for (kept, there) in zip(all, there) where there { unsent.done(kept.bar, kept.number) }
    phoneOver()
  }

  private func written() throws {
    guard !unsent.settled() else { return }
    if unsent.full { throw YoError.Save(message: "Full") }
    throw NotNow()
  }

  /// Before the core takes a new number by another way ("Send Again"), as before each Yo here. Throws: not now.
  private func ready(_ client: YoClient, _ accounts: AccountStore) async throws {
    await settle(client, accounts)
    try written()
  }

  /// Sends what is kept again after 2 s, then less and less often (up to 30 s), at once when a network comes
  /// (`reconnect`), until nothing waits. `start`: the core opened, also after it had closed.
  func resendKept(from start: Bool = false, soon: Bool = false, accounts: AccountStore, friends: Friends) {
    look(accounts)
    if start { deliverKept(accounts: accounts, friends: friends) }
    guard !unsent.waiting.isEmpty else { return }
    if start { wake() }
    guard resending == nil else { return }
    resending = Task { await SendTime.shared.during {
      var pause = start || soon ? 0.1 : 2.0
      while !unsent.waiting.isEmpty {
        let before = networks
        await rest(pause)
        guard !Task.isCancelled else { return }  // signed out: `forgetMedia` cleared it, there may be the next one
        // None for a moment: it is opened again.
        guard accounts.client != nil else {
          pause = min(max(pause, 1) * 2, 5)
          continue
        }
        for key in unsent.waiting {
          await sendKept(key, tapped: false, accounts: accounts, friends: friends)
          guard !Task.isCancelled else { return }
        }
        pause = networks != before ? 1 : min(max(pause, 1) * 2, 30)
      }
      resending = nil
    } }
  }

  /// There is room again on this phone: what only lacked it goes by itself, as after a network came.
  func roomAgain(accounts: AccountStore, friends: Friends) {
    look(accounts)
    unsent.roomAgain()
    resendKept(soon: true, accounts: accounts, friends: friends)
  }

  /// What waited in the core's outbox when Yo ended: nobody asked for it since.
  private func deliverKept(accounts: AccountStore, friends: Friends) {
    guard let client = accounts.client else { return }
    Task {
      guard let waiting = try? await Hub.run({ client.waiting() }), waiting > 0, accounts.account != nil else { return }
      deliverLater(accounts: accounts, friends: friends)
    }
  }

  /// The Yos kept for a bar go, one after the other, until one does not.
  private func sendKept(_ key: UUID, tapped: Bool, accounts: AccountStore, friends: Friends) async {
    let account = accounts.account?.userID
    if tapped { unsent.trying(key, true) }
    defer { if tapped { unsent.trying(key, false) } }
    for _ in 0..<unsent.count(key) {
      guard let friend = friends.all.first(where: { $0.key == key }) else {  // removed
        unsent.drop { bar, _ in bar == key }
        return phoneOver()
      }
      await take(turn: key)
      defer { give(turn: key) }
      await settle(accounts.client, accounts)
      guard account != nil, accounts.account?.userID == account, let number = unsent.begin(key, tapped: tapped) else { return }
      let asked = !unsent.waiting.contains(key)
      let end = await sendNow(
        to: friend, client: accounts.client, number: number, again: true, tapped: tapped, accounts: accounts, friends: friends)
      guard account == accounts.account?.userID else { return }  // signed out
      if holding.contains(number) { ended[number] = .some(end.words) }
      if end.kept {
        // That one that waits still does is told already, but for what the person has to set right.
        let waits = end.words == Self.requestWaiting
        if tapped || !waits && !asked {
          tell(end, of: friend, accounts: accounts, friends: friends)
        } else if waits, end.problem.map(Problems.ofPhone) == true {
          report(end, of: friend, accounts: accounts, friends: friends)
        } else {
          phoneOver()
        }
        return
      }
      tell(end, of: friend, accounts: accounts, friends: friends)
    }
  }

  /// A kept Yo's end: as after a tap, the banner says why, the bar what.
  private func tell(_ end: YoEnd, of friend: Friend, accounts: AccountStore, friends: Friends) {
    report(end, of: friend, accounts: accounts, friends: friends)
    keptEnded?(friend, end.words)
  }

  /// The photo outbox gave the core one for `user`, or an extension sent a Yo that began at `from`: later than what
  /// nobody got, the extension's only than what is older. That one may have ended itself, heard of before this.
  func sentElsewhere(to user: String, from: Date? = nil, accounts: AccountStore) {
    let account = accounts.account?.userID
    Task {
      // Yo opened just now: its core comes in a moment.
      guard let client = await accounts.clientSoon(seconds: 5, while: { accounts.account?.userID == account }),
        accounts.account?.userID == account
      else { return }
      if let from { return await undelivered.sent(user, from: from, client: client) }
      await undelivered.sent(user, client: client)
      _ = await undelivered.took([], client: client)
    }
  }

  /// "Not Delivered", decided: what nobody got goes again, plain Yos as one; `asRequest`: signed, so the hub sees who
  /// sends. What its bar says then; nil: nothing was left to send (a tap before this one, another device).
  func sendAgain(_ friend: Friend, asRequest: Bool, accounts: AccountStore, friends: Friends) async -> String? {
    let failed = productText(text: .notSent, lang: .english)
    guard let user = friend.user, let client = accounts.client else { return failed }
    do { try await ready(client, accounts) } catch {
      Problems.shared.report(unsent.full ? .storageFull : .notSent)
      return failed
    }
    guard client === accounts.client else { return nil }
    guard let again = await undelivered.queueAgain(user, client: client), client === accounts.client else { return nil }
    do {
      let (events, contacts, waits) = try await Hub.run {
        var events = again.events
        if again.queued {
          // In the outbox: what fails here goes later from there. Should it end again, it comes back with its event.
          do {
            events += try asRequest ? client.sendAsRequest(user: user) : client.deliver()
          } catch YoError.Replaced { throw YoError.Replaced } catch {}
        }
        return (
          events, (try? ContactPages.forEvents(events, client: client)) ?? [],
          client.sendWaits(target: .contact(id: user)))
      }
      guard client === accounts.client else { return nil }
      if again.queued { deliverLater(accounts: accounts, friends: friends) }
      await take(events, contacts: contacts, client: client, accounts: accounts, friends: friends)
      guard let error = again.error else { return waits?.words ?? BarSendText.sentYo }
      if case .Replaced = error { throw error }
      if let wait = ProductWait.of(error) { return wait.words }
      Problems.shared.report(error)
    } catch {
      accounts.replaced(client)
    }
    return failed
  }

  /// Yos kept for groups this account is out of go.
  func dropUnsent(to gone: Set<String>) {
    unsent.drop { _, target in gone.contains(target) }
    phoneOver()
  }

  /// Yos the hub did not take yet (its per-sender rate, spec 4.1, or no network): sent again from the core's outbox
  /// after a second, then less and less often (up to 30 s), until none waits.
  private func deliverLater(accounts: AccountStore, friends: Friends) {
    deliverAgain = true
    guard delivering == nil else { return }
    delivering = Task { await SendTime.shared.during {
      var pause = 1.0
      var before = UInt32.max
      while accounts.account != nil, !Task.isCancelled, !HubTransport.unsupported {  // too old: nothing goes
        deliverAgain = false
        let network = networks
        await rest(pause)
        // None for a moment: it is opened again.
        guard let client = accounts.client else {
          pause = min(pause * 2, 5)
          continue
        }
        let (events, contacts, waiting, unheld): ([YoEvent], [YoContact], UInt32, UInt32)
        do {
          (events, contacts, waiting, unheld) = try await Hub.run {
            let events = try client.deliver()
            return (events, (try? ContactPages.forEvents(events, client: client)) ?? [], client.waiting(), client.waitingUnheld())
          }
        } catch {
          if case YoError.Replaced = error { accounts.replaced(client) }
          if case YoError.Closed = error { _ = await accounts.reopenClosed() }
          pause = networks != network ? 1 : min(pause * 2, 30)
          continue
        }
        guard client === accounts.client else {  // signed out meanwhile: on with the account in now, if any
          pause = 1
          continue
        }
        await take(events, contacts: contacts, client: client, accounts: accounts, friends: friends)
        if unheld == 0 { Problems.shared.resolve(.waiting) }  // a request past its bucket waits quietly
        if waiting == 0 && !deliverAgain { break }  // none waits, and no send asked meanwhile
        // Going out: at the hub's pace; a network came meanwhile: soon; else waiting longer.
        pause = waiting < before || networks != network ? 1 : min(pause * 2, 30)
        before = waiting
      }
      delivering = nil
    } }
  }

  /// What the core held for a friend goes now: their new key confirmed (spec 2.3), or unblocked.
  func resume(accounts: AccountStore, friends: Friends) {
    look(accounts)
    Task {
      for key in unsent.targets { await sendKept(key, tapped: true, accounts: accounts, friends: friends) }
      resendKept(accounts: accounts, friends: friends)
    }
    deliverLater(accounts: accounts, friends: friends)
  }

  @ObservationIgnored private var delivering: Task<Void, Never>?
  @ObservationIgnored private var deliverAgain = false

  /// While the list is on screen: the inbox's long wait at the hub (spec 4.1). Replaced elsewhere: signed out; this
  /// build too old (426): no more waits.
  func listen(accounts: AccountStore, friends: Friends) async {
    MediaStorage.again = { [weak self, weak accounts, weak friends] in
      guard let self, let accounts, let friends else { return }
      self.roomAgain(accounts: accounts, friends: friends)
      UnsentYos.keepRoom()
      AppObjects.outbox?.remake(accounts: accounts)
      self.reconnect()
    }
    UnsentYos.keepRoom()
    weak var respelledFor: YoClient?
    var storageTaken = false
    // After a failure (also one in the background) or while the hub counts as unreachable: a short look first, so
    // "Offline" goes as soon as the hub answers, not only at the end of a 25 s wait.
    var failed = false
    var failures = 0
    var limited = 0  // `429`s in a row: the hub's limit, never asked again at once
    var settledFor: YoClient?
    while !Task.isCancelled {
      // This build too old (426): waits, asked again once `reconnect` lets requests go (in front, another network).
      if HubTransport.unsupported {
        await nap(5)
        continue
      }
      guard let client = accounts.client else {
        try? await Task.sleep(for: .seconds(1))
        continue
      }
      // In the background iOS gives no turn on the shared state once its time is up (SharedAccess): wait for the
      // front rather than ask in vain. Pushes bring Yos meanwhile. Nor while a tapped notification opens Yo, before
      // the return's reconnect: that wait went on the connections from before the suspension (`Reconnect.inFront`).
      let state = UIApplication.shared.applicationState
      if !Reconnect.isInFront() || state == .background {
        await nap(1)
        continue
      }
      if respelledFor !== client {
        respelledFor = client
        Task { await respell(client: client, accounts: accounts, friends: friends) }
      }
      retryNow = false
      seenClient = client
      if !unsentSeen.isEmpty {
        markSeen(unsentSeen, client: client)
        unsentSeen = []
      }
      do {
        // What went again as Yo ended is off its bar, also offline.
        if settledFor !== client {
          settledFor = client
          _ = await undelivered.took([], client: client)
        }
        // What the notification service saved: on the bars before the hub is asked.
        // Best effort: a turn not given now (the notification service at work) never keeps the hub from being asked.
        if let (saved, known) = try? await Hub.run(reportErrors: false, {
          try Perf.timed("inbox.listen.saved.core") {
            let saved = try client.savedEvents()
            return (saved, (try? ContactPages.forEvents(saved, client: client)) ?? [])
          }
        }), !saved.isEmpty, client === accounts.client {
          await take(saved, contacts: known, client: client, accounts: accounts, friends: friends)
          fetchMedia(client: client)
        }
        let wait: UInt64 = failed || Availability.shared.remote ? 0 : 25
        let more = (try? await Hub.run(reportErrors: false) { client.inboxMore() }) ?? false
        // In front a long inbox shows part by part; behind, one round of notifications for all of it.
        let front = UIApplication.shared.applicationState == .active
        let (events, contacts) = try await Hub.run(reportErrors: false) {
          try Perf.timed("inbox.listen.sync.core") {
            let events = try front ? client.syncPart(waitS: wait) : client.sync(waitS: wait)
            return (events, (try? ContactPages.forEvents(events, client: client)) ?? [])
          }
        }
        AccountStore.ownDevice.markFetched(userID: client.userId(), deviceKey: client.deviceKey())
        failed = false
        failures = 0
        limited = 0
        if client === accounts.client { accounts.hubTook() }
        lastSync = .now
        Perf.mark("listen.events \(events.count)")
        if !events.isEmpty { MediaStorage.hasRoom() }
        guard client === accounts.client else { continue }  // signed out meanwhile: not for this account
        catchingUp = more
        await take(events, contacts: contacts, client: client, accounts: accounts, friends: friends)
        await tellOfMissing(client, accounts: accounts)
        await clearSeen(client: client)
        if !storageTaken {  // read by the core before its first receive, if registering could not
          storageTaken = true
          await accounts.takeStorage(into: friends, read: true)
        }
        fetchMedia(client: client)  // what a broken network left, also after a start
      } catch YoError.Replaced {
        // Only the account's own client: an old one (replaced by a reopen meanwhile) is no reason to stop.
        guard client === accounts.client else { continue }
        accounts.replaced(client)
        return
      } catch {
        // Only new senders whom the hub does not name yet: nothing failed. A friend's Yo may be behind theirs.
        if client === accounts.client,
          let pause = try? await Hub.run(reportErrors: false, { client.parkedPause(after: error) }) {
          (failed, failures, limited) = (false, 0, 0)
          if !retryNow { await nap(pause) }
          continue
        }
        let again = failed
        failed = true
        failures += 1
        // Failing again and again in front: the connections may be dead without saying so; new ones.
        if failures % 3 == 0, UIApplication.shared.applicationState == .active { HubTransport.reconnect() }
        // Back in front or on another network (`reconnect`): the wait from before was cut off on purpose, asked
        // again at once, without the retry wait it had grown to.
        if retryNow {
          retryNow = false
          continue
        }
        // Signed out meanwhile: the old client's wait fails with `State`, as expected.
        if client === accounts.client {
          Diagnostics.recordUnreported(error)
          // A Yo not saved for want of room stays at the hub: said, and fetched again.
          await MediaStorage.noRoom(for: error)
          await accounts.hubRefused(error, client: client)
        }
        // The hub's limit (`429`): a growing wait (`Backoff.limited`). Else the first failure is tried again soon,
        // before "Offline" shows; later ones about every 5 s (`Backoff.inbox`).
        if case YoError.Refused(429) = error {
          limited += 1
          await nap(Backoff.limited(limited))
        } else {
          limited = 0
          await nap(Backoff.inbox(again: again, network: Reconnect.network != "none"))
        }
      }
    }
  }

  @ObservationIgnored private var retryNow = false
  /// The account's client the inbox listens with: what `collectDelivered` tells the other devices through.
  @ObservationIgnored private weak var seenClient: YoClient?
  /// Threads `collectDelivered` cleared before `listen` had an open client: told once it does.
  @ObservationIgnored private var unsentSeen: Set<String> = []

  /// Threads shown in this app (user or group id): this account's other devices clear their notifications of them,
  /// through the newest message the core received (Sync Read, spec 3.2). The core asks nobody while it has one device.
  private func markSeen(_ threads: Set<String>, client: YoClient) {
    guard !threads.isEmpty else { return }
    let ids = threads.map(ShareBridge.threadID)
    // On the hub's own threads (`Hub.run`), as every core call: it may wait for the turn and tell the other devices
    // through the hub, seconds in which it held one of Swift's few shared threads (each opening by a notification).
    Task { _ = try? await Hub.run(reportErrors: false) { try client.markSeen(threads: ids) } }
  }

  /// What another device of this account showed: its notifications here of messages sent up to then go too.
  private func clearSeen(client: YoClient) async {
    guard let seen = try? await Hub.run({ try client.takeSeen() }), !seen.isEmpty else { return }
    let center = UNUserNotificationCenter.current()
    let delivered = await center.deliveredNotifications()
    let gone = ShareBridge.seen(delivered, by: seen)
    if !gone.isEmpty { center.removeDeliveredNotifications(withIdentifiers: gone) }
    if let unread = try? await Hub.run({ client.unread() }) {
      try? await center.setBadgeCount(Int(unread))
    }
  }

  @ObservationIgnored private var napping: Task<Void, Never>?

  /// Back in front after being away, or on another network (`Reconnect`): the inbox's wait from before is cut off
  /// (HubTransport.reconnect) and asked anew at once; a retry wait under way ends now.
  func reconnect() {
    retryNow = true
    napping?.cancel()
    wake()
  }

  /// Counts the networks that came, and the waits between tries of what waits for one: over when it comes.
  @ObservationIgnored private var networks = 0
  @ObservationIgnored private var rests: [UUID: Task<Void, Never>] = [:]
  private func rest(_ seconds: Double) async {
    let id = UUID()
    let rest = Task<Void, Never> { try? await Task.sleep(for: .seconds(seconds)) }
    rests[id] = rest
    await withTaskCancellationHandler { await rest.value } onCancel: { rest.cancel() }
    rests[id] = nil
  }
  /// What waits for a network or the hub is tried now: one came, or the hub answers again.
  func wake() {
    networks += 1
    for rest in rests.values { rest.cancel() }
  }

  /// A wait `reconnect` can end early.
  private func nap(_ seconds: Double) async {
    let nap = Task<Void, Never> { try? await Task.sleep(for: .seconds(seconds)) }
    napping = nap
    await withTaskCancellationHandler { await nap.value } onCancel: { nap.cancel() }
    napping = nil
  }

  /// An extension wrote the shared state (`StateChanged`): its saved Yos and the stored friends, without the hub.
  func takeSaved(accounts: AccountStore, friends: Friends) async {
    guard let client = accounts.client else { return }
    guard let (saved, known, requests) = try? await Hub.run({
      let saved = try client.savedEvents()
      return (saved, (try? ContactPages.forEvents(saved, client: client)) ?? [], try? Set(client.requestUsers()))
    }), client === accounts.client
    else { return }
    if !saved.isEmpty {
      await take(saved, contacts: known, client: client, accounts: accounts, friends: friends)
      fetchMedia(client: client)
    }
    if let requests { applyRequests(requests, client: client, friends: friends) }
    await clearSeen(client: client)
    await accounts.takeStorage(into: friends)
  }

  /// A silent push woke the app: one look at the hub without waiting. Whether it brought something; nil if not asked.
  func syncOnce(accounts: AccountStore, friends: Friends) async -> Bool? {
    // The core may still be opening. An old install signs in again only in the foreground (`AccountStore.updating`).
    guard !accounts.updating else { return nil }
    guard let client = await accounts.clientSoon(seconds: 10, while: { accounts.account != nil }),
      !HubTransport.unsupported
    else { return nil }
    do {
      let (events, contacts) = try await Hub.run(reportErrors: false) {
        let events = try client.sync(waitS: 0)
        return (events, (try? ContactPages.forEvents(events, client: client)) ?? [])
      }
      AccountStore.ownDevice.markFetched(userID: client.userId(), deviceKey: client.deviceKey())
      guard client === accounts.client else { return nil }
      accounts.hubTook()
      await take(events, contacts: contacts, client: client, accounts: accounts, friends: friends)
      await clearSeen(client: client)
      if !events.isEmpty { fetchMedia(client: client) }
      return !events.isEmpty
    } catch YoError.Replaced {
      accounts.replaced(client)
    } catch {
      // Only new senders whom the hub does not name yet: nothing failed.
      if let _ = try? await Hub.run(reportErrors: false, { client.parkedPause(after: error) }) { return false }
      Diagnostics.recordUnreported(error)
    }
    return nil
  }

  /// What the core handed over while the outbox sent, if `client` is still the account's.
  func handle(
    _ events: [YoEvent], contacts: [YoContact], client: YoClient, accounts: AccountStore, friends: Friends
  ) async {
    guard client === accounts.client else { return }
    await take(events, contacts: contacts, client: client, accounts: accounts, friends: friends)
  }

  /// When the core opens and on each foreground (spec 3.2): due key updates and the storage's write.
  @discardableResult
  func maintain(accounts: AccountStore, friends: Friends) async -> Bool {
    guard let client = accounts.client, !HubTransport.unsupported else { return false }
    // In front the listener goes on with a long inbox; in the background this may be the only call.
    let front = UIApplication.shared.applicationState == .active
    do {
      let (events, contacts) = try await Hub.run {
        let events = try front ? client.maintenancePart() : client.maintenance()
        return (events, (try? ContactPages.forEvents(events, client: client)) ?? [])
      }
      guard client === accounts.client else { return false }  // signed out meanwhile: not for this account
      await take(events, contacts: contacts, client: client, accounts: accounts, friends: friends)
      if let requests = try? await Hub.run({ Set(try client.requestUsers()) }), client === accounts.client {
        applyRequests(requests, client: client, friends: friends)
      }
      await clearSeen(client: client)
      return true
    } catch YoError.Replaced {
      accounts.replaced(client)
    } catch {}
    return false
  }

  func viewed(_ arrival: Arrival) {
    Task { await ReceivedMedia.shared.consumed(arrival.id) }
  }

  /// What a call besides the sync brought from the inbox (a group made, renamed or left): taken as a sync's, if
  /// `client` is still the account's.
  func absorb(_ events: [YoEvent], client: YoClient, accounts: AccountStore, friends: Friends) async {
    guard !events.isEmpty,
      let contacts = try? await Hub.run({ (try? ContactPages.forEvents(events, client: client)) ?? [] })
    else { return }
    await handle(events, contacts: contacts, client: client, accounts: accounts, friends: friends)
  }

  /// The list's groups as the core has them, if `client` is still the account's: never another account's.
  func readGroups(
    client: YoClient, accounts: AccountStore, friends: Friends, taking: (() -> Void) -> Void = { $0() }
  ) async {
    guard let groups = try? await Hub.run({ try client.groups() }), client === accounts.client else { return }
    taking { friends.takeGroups(groups) }
  }

  /// What the core handed over, onto the bars; then the core may forget what was kept (the rest comes again after a
  /// restart). `contacts`: the touched users' contacts, read with the events and merged into `contactsByUser`.
  private func take(
    _ events: [YoEvent], contacts: [YoContact], client: YoClient, accounts: AccountStore, friends: Friends
  ) async {
    let start = Perf.on ? CACurrentMediaTime() : 0
    defer { if Perf.on { Perf.mark("take \(events.count) " + String(format: "%.1f ms", (CACurrentMediaTime() - start) * 1000)) } }
    guard client === accounts.client else { return }
    updateContacts(contacts, client: client)
    let noted = await undelivered.took(events, client: client)
    guard client === accounts.client else { return }
    guard !events.isEmpty || !contacts.isEmpty else { return }
    var users: [String] = []
    var seenUsers: Set<String> = []
    var changedKeys: Set<String> = []
    for event in events {
      switch event {
      case .message(let user, _, _), .newChat(let user):
        if seenUsers.insert(user).inserted { users.append(user) }
      case .identityChanged(let user):
        if seenUsers.insert(user).inserted { users.append(user) }
        changedKeys.insert(user)
      case .deviceAdded(let user):
        // The hub lists a device more (this account's own: one of its devices, as Signal tells of a linked one).
        Logger(subsystem: "app.justyo", category: "devices").notice("device added for \(user, privacy: .private)")
        // Only this account's own devices are told; once a device (`tellOfDevice`).
        Task { [weak self] in await self?.tellOfDevice(client, accounts: accounts, anyway: true) }
      case .sent(let user, _, _):
        if seenUsers.insert(user).inserted { users.append(user) }
      default: break
      }
    }
    let resolved = friends.reconcile(contacts, users: users, changedKeys: changedKeys)
    // Shown in the front: this account's other devices let their notifications of these threads go (Sync, spec 3.2).
    if UIApplication.shared.applicationState == .active {
      markSeen(Set(events.compactMap { event -> String? in
        switch event {
        case .message(let user, _, _): user
        case .groupMessage(let group, _, _, _): group
        default: nil
        }
      }), client: client)
    }
    for contact in contacts {
      if let name = resolved[contact.user]?.name ?? contact.handles.first ?? contact.name, name != "?", !name.isEmpty {
        memberNames[contact.user] = name
      }
    }
    guard !events.isEmpty else { return }
    let knownContacts = contactsByUser
    // Resolve metadata once before the synchronous batch, never suspend between plain Yos.
    let needsGroups = events.contains { event in
      switch event { case .groupMessage, .groupChanged: true; default: false }
    }
    let groupsRead = needsGroups ? try? await Hub.run({ try client.groups() }) : nil
    guard client === accounts.client else { return }  // signed out meanwhile: not for this account
    if let groupsRead {
      Perf.timed("inbox.take.groups") { friends.takeGroups(groupsRead) }
    }
    let bars: [String: Friend] = needsGroups
      ? Dictionary(friends.all.compactMap { bar in bar.group.map { ($0, bar) } }, uniquingKeysWith: { a, _ in a })
      : [:]
    func friend(_ user: String) -> Friend {
      resolved[user] ?? Friend(name: knownContacts[user]?.handles.first ?? knownContacts[user]?.name ?? "?", color: 0, user: user)
    }
    var kept: [YoEvent] = []
    var mediaNotes: [(YoEvent, YoMedia, String, String, MediaFile.Kind)] = []
    Perf.timed("inbox.take.batch") {
      for event in events {
        switch event {
        case .message(let user, let sentAtMs, let kind):
          // A kind Yo does not show yet (text, link, place) is shown as a Yo (spec 3.2).
          let sender = friend(user)
          received(id: "\(user)/\(sentAtMs)", from: sender.name)
          count(from: sender.name, id: "\(user)/\(sentAtMs)")
          if let (media, kind) = kind.media {
            let id = Self.mediaID(user, sentAtMs, media)
            // Not noted (the disk full): the core keeps the Yo, which comes again after a restart.
            mediaNotes.append((event, media, id, sender.name, kind))
            add(Arrival(id: id, from: sender.name, pending: kind))  // on the bar at once; the download follows
            continue
          }
        case .groupMessage(let group, let user, let sentAtMs, let kind):
          guard let bar = bars[group] else { break }
          let from = knownContacts[user]
          let senderName = resolved[user]?.name ?? from?.handles.first ?? from?.name ?? "?"
          if senderName != "?" {
            memberNames[user] = senderName
          } else if memberNames[user] == nil {
            // Shown as "?" on the group's bar: recorded to find why.
            let roster = groupsRead?.first { $0.id == group }
            UnknownSender.record(place: "list", user: user, contact: from.map(UnknownSender.facts),
              group: (roster?.members.count ?? 0, roster.map { $0.members.contains(user) }),
              friend: friends.all.contains { $0.user == user }, groupsRead: groupsRead != nil)
          }
          received(id: "\(group)/\(user)/\(sentAtMs)", from: bar.name)
          count(from: bar.name, id: "\(group)/\(user)/\(sentAtMs)")
          if let (media, kind) = kind.media {
            let id = Self.mediaID(group + user, sentAtMs, media)
            // Kept by the group's id: a rename or a bar of the same name never takes it (Friend.mediaKey).
            mediaNotes.append((event, media, id, bar.mediaKey, kind))
            add(Arrival(id: id, from: bar.mediaKey, pending: kind))
            continue
          }
        case .groupChanged:
          break
        case .newChat(let user):
          _ = friend(user)
        case .identityChanged:
          break  // reconciled with the batch before publication
        case .sent(let user, let sentAtMs, _):
          // Sent by another device of this account (the Watch on its own, a linked phone): when it went.
          Stats.sent(to: friend(user).name, at: Date(timeIntervalSince1970: Double(sentAtMs) / 1000))
          sentUsers.append(user)
          sentElsewhere += 1
        case .connectionChanged:
          connectionsChanged += 1
        case .notSent:
          guard noted else { continue }  // comes again
        case .profile, .deviceAdded:
          break
        }
        kept.append(event)
      }
    }
    // Durably note media off main before acknowledging its event. Plain bursts have one main-actor turn.
    if !mediaNotes.isEmpty {
      let written = await ReceivedMedia.shared.expectBatch(mediaNotes.map { ($0.1, $0.2, $0.3, $0.4) })
      guard client === accounts.client else { return }
      kept += mediaNotes.filter { written.contains($0.2) }.map { $0.0 }
      // Not noted: off the bar again until its Yo comes again (after a restart); a download already there stays.
      for note in mediaNotes where !written.contains(note.2) && unseen(id: note.2)?.pending != nil { drop(note.2) }
    }
    // Who sent the newest, for Yo Back from the Action button, Shortcuts or Siri (ShareBridge.noteLast).
    let newest = ShareBridge.yos(
      in: kept, name: { friend($0).name }, group: { bars[$0]?.name ?? "" },
      requests: Set(contacts.filter { !$0.accepted }.map(\.user)))
    if !newest.isEmpty { _ = try? await Hub.run { ShareBridge.noteLast(newest, client: client) } }
    // Taken in the background (the wait still running): the notification the service would have written. In front:
    // the service's notifications written as the app opened go from Notification Center.
    switch UIApplication.shared.applicationState {
    case .background:
      let groups = (try? await Hub.run { try client.groups() }) ?? []
      let requests = (try? await Hub.run { [kept] in ShareBridge.requests(of: client, in: kept) }) ?? []
      let unread = try? await Hub.run { client.unread() }
      await ShareBridge.post(
        ShareBridge.yos(
          in: kept, name: { friend($0).name }, group: { id in groups.first { $0.id == id }?.name ?? "" },
          requests: requests), unread: unread)
    case .active:
      Task { await collectDelivered() }
      _ = try? await Hub.run { client.markRead() }  // shown on the list: off the badge
    default: break
    }
    // Photos and videos are noted (above) before the core may forget their Yos; fetched from here on.
    _ = try? await Hub.run { [kept] in client.acknowledge(events: kept) }
    fetchMedia(client: client)
  }

  /// Who, when, and which blob (two at the same moment are two).
  private static func mediaID(_ user: String, _ sentAtMs: UInt64, _ media: YoMedia) -> String {
    "\(user)/\(sentAtMs)/" + media.id.map { String(format: "%02x", $0) }.joined()
  }

  func fetchMedia(client: YoClient) {
    Task { [weak self] in
      await ReceivedMedia.shared.fetchWaiting(client: client) { [weak self] arrival in
        Perf.timed("inbox.media.add") { self?.add(arrival) }
      } dropped: { [weak self] id in
        self?.drop(id)
      }
    }
  }

  /// A Yo notification that arrived while the app is open, or was tapped.
  func received(id: String, from sender: String, senderName: String? = nil) {
    let parts = id.split(separator: "/")
    if parts.count == 3, let senderName, senderName != "?", !senderName.isEmpty {
      memberNames[String(parts[1])] = senderName
    }
    Perf.timed("inbox.arrived") {
      guard taken.insert(id).inserted else { return }
      // The bar's last Yo is when it was sent (its id's time), also when taken from Notification Center hours later.
      if let sentAt = ShareBridge.sentAt(id) {
        Stats.received(from: sender, at: Date(timeIntervalSince1970: Double(sentAt) / 1000))
      }
      takenOrder.append(id)
      if takenOrder.count > Self.takenKept {
        let gone = takenOrder.prefix(takenOrder.count - Self.takenKept)
        taken.subtract(gone)
        takenOrder.removeFirst(gone.count)
      }
      show(Arrival(id: id, from: sender))
    }
  }

  /// On opening: the Yo notifications in Notification Center come in, oldest first, and leave it.
  @ObservationIgnored private var collectingDelivered = false
  func collectDelivered() async {
    guard !collectingDelivered else { return }
    collectingDelivered = true
    defer { collectingDelivered = false }
    let (waiting, threads) = await Task.detached(priority: .utility) {
      let center = Perf.timed("inbox.notifications.center") { UNUserNotificationCenter.current() }
      let delivered = await center.deliveredNotifications()
      let waiting = Perf.timed("inbox.notifications.decode") {
        delivered.filter { $0.request.content.categoryIdentifier == Self.category }
          .sorted { $0.date < $1.date }.compactMap { notification -> (Arrival, String?)? in
            let info = notification.request.content.userInfo
            guard let sender = info["from"] as? String else { return nil }
            return (Arrival(id: info["id"] as? String ?? notification.request.identifier, from: sender), info["sender"] as? String)
          }
      }
      Perf.timed("inbox.notifications.remove") {
        center.removeDeliveredNotifications(
          withIdentifiers: delivered.map(\.request.identifier).filter { !LateYo.isNotice($0) })
      }
      let threads = Set(delivered.filter { $0.request.content.categoryIdentifier == Self.category }
        .map(\.request.content.threadIdentifier).filter { !$0.isEmpty })
      try? await center.setBadgeCount(0)
      return (waiting, threads)
    }.value
    // Shown now: this account's other devices let theirs go too (Sync, spec 3.2).
    if let client = seenClient { markSeen(threads, client: client) }
    else { unsentSeen.formUnion(threads) }
    Perf.timed("inbox.notifications.apply") {
      for (arrival, name) in waiting { received(id: arrival.id, from: arrival.from, senderName: name) }
    }
  }

  func seen(_ shown: [Arrival]) {
    for arrival in shown {
      Task { await ReceivedMedia.shared.forget(arrival.id) }
      unseenMedia = unseenMedia.compactMapValues { kept in
        let rest = kept.filter { $0.id != arrival.id }
        return rest.isEmpty ? nil : rest
      }
    }
  }

  func playYo() { sounds.play() }

  /// Statistics, written a second after the first Yo, once per sender.
  private func count(from sender: String, id: String) {
    uncounted[sender, default: []].append(id)
    guard uncounted.count == 1 && uncounted[sender]?.count == 1 else { return }
    Task {
      try? await Task.sleep(for: .seconds(1))
      for (name, ids) in uncounted { Stats.receivedYos(from: name, ids) }
      uncounted = [:]
    }
  }

  @ObservationIgnored private var uncounted: [String: [String]] = [:]

  func takeArrivals() -> [Arrival] {
    return Perf.timed("inbox.takeArrivals") {
      var batch: [Arrival] = []
      swap(&batch, &ready)  // transfer the buffer without copying elements
      return batch
    }
  }

  /// The first Yo after a quiet moment goes to the list at once; what comes within `batchSeconds` goes together.
  private func show(_ arrival: Arrival) {
    Perf.timed("inbox.show") {
      noteArrival()
      if !catchingUp { chime() }
      ready.append(Arrival(id: arrival.id, from: arrival.from))
      if arrival.photo != nil { unseenMedia[Self.mediaKey(arrival), default: []].append(arrival) }
      came += 1
      guard !gathering else { return }
      gathering = true
      PerfProbe.nextFrame { [weak self = self] in self?.arrived += 1 }
      Task {
        var told = came
        while true {
          try? await Task.sleep(for: .seconds(Self.batchSeconds))
          guard came != told else { break }  // a quiet moment: the next Yo goes at once again
          told = came
          PerfProbe.nextFrame { [weak self = self] in self?.arrived += 1 }
        }
        gathering = false
      }
    }
  }

  private func chime() {
    let now = ContinuousClock.now
    sounded.removeAll { now - $0 > .seconds(1) }
    guard sounded.count < Self.soundsPerSecond else { return }
    sounded.append(now)
    playYo()
  }
}

/// Audio session, player preparation and playback stay on the same serial worker.
private final class InboxSounds: @unchecked Sendable {
  private let queue = DispatchQueue(label: "yo.inbox.audio", qos: .userInitiated)
  // Only on `queue`.
  private var players: [AVAudioPlayer] = []
  private var prepared = false
  static let atOnce = Int(productSoundLimit())

  func prepare() {
    queue.async { [self] in prepareNow() }
  }

  private func prepareNow() {
    guard !prepared else { return }
    prepared = true
    Perf.timed("inbox.sound.prepare") {
      guard let url = Bundle.main.url(forResource: "yo", withExtension: "caf") else { return }
      try? AVAudioSession.sharedInstance().setCategory(.ambient)
      try? AVAudioSession.sharedInstance().setActive(true)  // ready before the first Yo, not woken by it
      players = (0..<Self.atOnce).compactMap { _ in
        let player = try? AVAudioPlayer(contentsOf: url)
        player?.prepareToPlay()
        return player
      }
    }
  }

  func play() {
    queue.async { [self] in
      prepareNow()
      Perf.timed("inbox.sound.play") {
        guard let slot = productSoundSlot(playing: players.map(\.isPlaying)) else { return }
        players[Int(slot)].play()
      }
    }
  }
}
