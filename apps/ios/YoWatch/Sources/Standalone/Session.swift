// Standalone watchOS session: opens existing state on launch or links this watch via QR,
// sends Yos, and long-polls while the scene is active.
import Foundation
import Observation
import os
import WatchKit

import YoCore

private let syncLog = Logger(subsystem: "app.justyo.watch", category: "sync")
private let doorLog = Logger(subsystem: "app.justyo.watch", category: "door")

private let linkLog = Logger(subsystem: "app.justyo.watch", category: "link")

struct StandaloneFriend: Identifiable, Equatable, Sendable {
  let user: String
  let name: String
  let color: Int?
  /// A service: "/" before its name, as on the phones.
  var bot = false
  var title: String { listBarTitle(name: name, group: false, bot: bot) }
  /// No name known here: asked of the hub (`askNames`).
  static let unnamed = productText(text: .yoUser, lang: .english)
  var id: String { user }
}

enum StandaloneLinkStep: Equatable {
  case starting
  case waiting(text: String, deadline: Date)
  case registering
  case error(message: String, retryRegister: Bool)
}

enum StandaloneScreen: Equatable {
  case loading
  case link(StandaloneLinkStep)
  case friends
  case error(String)
}

@MainActor @Observable
final class StandaloneSession {
  private(set) var screen: StandaloneScreen = .loading
  private(set) var friends: [StandaloneFriend] = []
  private(set) var rowStatus: [String: String] = [:]
  private(set) var lastYoFrom: String?

  @ObservationIgnored private let hub: StandaloneHub?
  @ObservationIgnored private var transport: StandaloneTransport?
  @ObservationIgnored private var client: YoClient?
  @ObservationIgnored private var active = false
  @ObservationIgnored private var inactiveAt: ContinuousClock.Instant?
  @ObservationIgnored private var started = false
  @ObservationIgnored private var wiping = false
  @ObservationIgnored private var linkTask: Task<Void, Never>?
  @ObservationIgnored private var syncTask: Task<Void, Never>?
  @ObservationIgnored private var lastSyncTask: Task<Void, Never>?
  @ObservationIgnored private var syncToken = UUID()
  @ObservationIgnored private var sendTasks: [String: Task<Void, Never>] = [:]
  @ObservationIgnored private var statusTasks: [String: Task<Void, Never>] = [:]
  @ObservationIgnored private var pendingBundle: YoLinked?
  @ObservationIgnored private var askedNames: Set<String> = []

  private struct Absorbed: Sendable {
    let friends: [StandaloneFriend]
    let receivedFrom: String?
  }

  init() {
    let configured = StandaloneHub.fromDefaults()
    self.hub = configured
    if let configured {
      self.transport = StandaloneTransport(base: configured.url) { [weak self] in
        Task { @MainActor [weak self] in self?.handleUnsupported() }
      }
    }
  }

  func start() {
    guard !started else { return }
    started = true
    Task { await openOrLink() }
  }

  func retryStartup() {
    transport?.reconnect()
    Task { await openOrLink() }
  }

  func setSceneActive(_ isActive: Bool) {
    syncLog.info("scene active: \(isActive, privacy: .public)")
    if isActive {
      guard !active else { return }
      active = true
      if let since = inactiveAt, since.duration(to: .now) > .seconds(20) {
        transport?.reconnect()
      }
      inactiveAt = nil
      startSyncIfReady()
    } else {
      guard active else { return }
      active = false
      inactiveAt = .now
      syncTask?.cancel()
      syncTask = nil
      transport?.cancelPolls()
    }
  }

  private func openOrLink() async {
    guard let hub, let transport else {
      screen = .error("No hub set")
      return
    }
    screen = .loading
    do {
      let restored: YoClient? = try await StandaloneCore.run {
        guard let key = try StandaloneKey.load(), StandaloneState.exists else { return nil }
        let db = try StandaloneState.open(key: key)
        // A registration saved but not answered (a lost answer, the app killed) resumes in openDb.
        guard let opened = try Self.reopened(db, key: key, transport: transport) else { return nil }
        try hub.pin(opened)
        return opened
      }
      if let restored {
        await attach(restored)
      } else if await throughKeychainDoor(hub, transport) {
        return
      } else {
        startLink()
      }
    } catch is CancellationError {
      return
    } catch YoError.Replaced {
      // Taken out while the app was closed: nothing attached yet, the saved state goes, and the account's keychain
      // door brings the watch back no more without a code.
      SyncedDoor.takenOut()
      _ = try? await StandaloneCore.run {
        StandaloneState.wipe(key: try? StandaloneKey.load())
        StandaloneKey.delete()
      }
      startLink()
    } catch YoError.DeviceLimit(let devices) {
      full(devices.count)
    } catch {
      screen = .error(Self.errorText(error))
    }
  }

  /// The saved state's client; nil when there is none, also when a registration waiting there never reached the hub
  /// (the core lets it go: `openDb`).
  nonisolated private static func reopened(
    _ db: StateDb, key: Data, transport: StandaloneTransport
  ) throws -> YoClient? {
    guard try db.hasState() else { return nil }
    do { return try YoClient.openDb(transport: transport, db: db, stateKey: key, guest: false, lock: nil) }
    catch YoError.State where (try? db.hasState()) == false { return nil }
  }

  /// The account is full, and the watch lets none be chosen to go: its code may be good no longer once a place is
  /// free, so Try Again shows a new one.
  private func full(_ devices: Int) {
    pendingBundle = nil
    screen = .link(.error(message: Self.limitText(devices), retryRegister: false))
  }

  /// Fewer than 16 listed: the hub gives the place of a removed one again only after ten minutes (as the phones say).
  private static func limitText(_ devices: Int) -> String {
    devices < 16
      ? "The place of a device you removed is free after 10 minutes. Try again then."
      : "Your account has 16 devices. Remove one on your iPhone, then try again."
  }

  /// The iPhone's keychain door (Oy spec 2.6), when iCloud Keychain brought exactly one for this hub: the watch comes
  /// in through it as an iPhone does after a reinstall, with no code to scan, and opens the vault (a full device).
  /// False: no such door, the QR code instead.
  private func throughKeychainDoor(_ hub: StandaloneHub, _ transport: StandaloneTransport) async -> Bool {
    guard let host = hub.url.host() else { return false }
    #if DEBUG && targetEnvironment(simulator)
    SyncedDoor.seedForTests(host: host)
    #endif
    guard let found = SyncedDoor.find(host: host, left: SyncedDoor.left) else { return false }
    doorLog.info("signing in through the keychain door of \(found.username, privacy: .public)")
    screen = .link(.registering)
    do {
      let opened = try await StandaloneCore.run {
        let key = try StandaloneKey.loadOrCreate()
        let db = try StandaloneState.open(key: key)
        let client = try YoClient.registerThroughDoorDb(
          transport: transport, db: db, stateKey: key, lock: nil, door: .keychain(secret: found.door),
          pushPlatform: 0, pushToken: "")
        try hub.pin(client)
        return client
      }
      await attach(opened)
      return true
    } catch {
      doorLog.error("keychain door: \(String(describing: error), privacy: .public)")
      // A registration saved before it left (the hub may have taken it) is kept: Try Again resumes it in openDb.
      let saved = (try? await StandaloneCore.run {
        guard let key = try StandaloneKey.load(), StandaloneState.exists else { return false }
        return try StandaloneState.open(key: key).hasState()
      }) ?? false
      if saved {
        screen = .error(Self.errorText(error))
        return true
      }
      return false
    }
  }

  private func attach(_ opened: YoClient) async {
    client = opened
    SyncedDoor.signedIn(user: opened.userId())
    let initial: Absorbed? = try? await StandaloneCore.run {
      // An account with a vault: keep up with it at each start, as the iPhone does (a newer vault key, the synced
      // state sealed under it).
      if opened.hasVault() {
        do { try opened.vaultSync() } catch { doorLog.warning("vault sync: \(String(describing: error), privacy: .public)") }
      }
      let saved = (try? opened.savedEvents()) ?? []
      if !saved.isEmpty {
        return try Self.absorbOnWorker(opened, events: saved)
      }
      return Absorbed(friends: try Self.loadFriends(opened), receivedFrom: nil)
    }
    guard client === opened else { return }
    if let initial { apply(initial) }
    screen = .friends
    startSyncIfReady()
    // Not in the vault, or not yet: linked with the answer lost, or the account got one since. One request a start, once
    // the friends are shown; the key is there after one of the account's devices let this one in.
    let joined: Absorbed? = try? await StandaloneCore.run {
      guard !opened.hasVault() else { return nil }
      do { try opened.vaultSync() } catch { doorLog.warning("vault sync: \(String(describing: error), privacy: .public)") }
      return opened.hasVault() ? Absorbed(friends: try Self.loadFriends(opened), receivedFrom: nil) : nil
    }
    if let joined, client === opened { apply(joined) }
  }

  func startLink() {
    guard let transport else {
      screen = .error("No hub set")
      return
    }
    linkTask?.cancel()
    pendingBundle = nil
    screen = .link(.starting)
    linkTask = Task {
      do {
        let request = try await StandaloneCore.run { try linkStart(transport: transport) }
        guard !Task.isCancelled else { return }
        #if DEBUG
        linkLog.info("link \(request.text, privacy: .public)")  // the test reads it; never in a release
        #endif
        let deadline = Date.now.addingTimeInterval(600)
        screen = .link(.waiting(text: request.text, deadline: deadline))
        while !Task.isCancelled, Date.now < deadline {
          let linked: YoLinked?
          do {
            linked = try await StandaloneCore.run { try linkWait(transport: transport, request: request, waitS: 25) }
          } catch YoError.Network {
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
            continue
          }
          if let linked {
            guard !Task.isCancelled else { return }
            pendingBundle = linked
            await registerBundle()
            return
          }
        }
        if !Task.isCancelled { expireLink() }
      } catch is CancellationError {
        return
      } catch {
        guard !Task.isCancelled else { return }
        let waiting: Bool
        if case .link(.waiting) = screen { waiting = true } else { waiting = false }
        let message: String
        if waiting, case YoError.Refused(let status) = error, status == 404 {
          message = "Link expired"
        } else {
          message = Self.errorText(error)
        }
        screen = .link(.error(message: message, retryRegister: false))
      }
    }
  }

  func expireLink() {
    linkTask?.cancel()
    linkTask = nil
    pendingBundle = nil
    screen = .link(.error(message: "Link expired", retryRegister: false))
  }

  func retryLink() {
    guard case .link(.error(_, let retryRegister)) = screen else { return }
    if retryRegister, pendingBundle != nil {
      linkTask?.cancel()
      linkTask = Task { await registerBundle() }
    } else {
      startLink()
    }
  }

  private func registerBundle() async {
    guard let linked = pendingBundle, let hub, let transport else { return }
    screen = .link(.registering)
    do {
      let registered: YoClient = try await StandaloneCore.run {
        let key = try StandaloneKey.loadOrCreate()
        let db = try StandaloneState.open(key: key)
        let client: YoClient
        // A retry after a registration that was saved but not answered goes on with it (the core): v2's admit token is
        // good once, and the vault key comes only to a device that offered its mailbox.
        if linked.vault != nil {
          // Link v2 into an account with a vault: no keychain door on the watch. The watch holds the vault key like
          // any linked device, so its state has the vault's contents, the recovery key among them: a watch that may
          // not have them needs another kind of device (owner decision, #31).
          client = try YoClient.registerLinkedDb(
            transport: transport, db: db, stateKey: key, lock: nil, linked: linked,
            pushPlatform: 0, pushToken: ""
          )
        } else {
          client = try YoClient.registerUsernameDb(
            transport: transport, db: db, stateKey: key, lock: nil,
            username: linked.username, accountSecret: linked.accountSecret,
            legacySeed: nil, legacyStorageKey: linked.legacyStorageKey,
            name: nil, pushPlatform: 0, pushToken: "", attest: nil
          )
        }
        try hub.pin(client)
        return client
      }
      pendingBundle = nil
      await attach(registered)
    } catch is CancellationError {
      return
    } catch YoError.DeviceLimit(let devices) {
      full(devices.count)
    } catch {
      screen = .link(.error(message: Self.errorText(error), retryRegister: true))
    }
  }

  func sendYo(_ friend: StandaloneFriend) {
    guard let c = client else { return }
    WKInterfaceDevice.current().play(.click)
    let user = friend.user
    let previous = sendTasks[user]
    sendTasks[user] = Task {
      await previous?.value
      guard client === c else { return }
      do {
        // Past the hub's limit, or a request past its bucket: the core keeps it and `sync` sends it, also after a
        // restart.
        let (absorbed, waits): (Absorbed?, Bool) = try await StandaloneCore.run {
          let events = try c.send(target: sendTarget(to: user), kind: .yo)
          let waits = c.waitingUnheld() > 0 || c.requestHeld(user: user)
          return (events.isEmpty ? nil : try? Self.absorbOnWorker(c, events: events), waits)
        }
        guard client === c else { return }
        if let absorbed { apply(absorbed) }
        WKInterfaceDevice.current().play(.success)
        flashStatus(for: user, text: waits ? productText(text: .waitingToSend, lang: .english) : "Sent Yo!")
      } catch is CancellationError {
        return
      } catch YoError.Replaced {
        await handleReplaced(c)
      } catch {
        // It waits for their new key or their update: said so, as on the iPhone.
        let wait = (error as? YoError).flatMap { productWaitOf(error: $0) }
        WKInterfaceDevice.current().play(wait == nil ? .failure : .notification)
        flashStatus(for: user, text: wait.map { productText(text: $0.short, lang: .english) } ?? "Not Sent")
      }
    }
  }

  private func flashStatus(for user: String, text: String) {
    statusTasks[user]?.cancel()
    rowStatus[user] = text
    statusTasks[user] = Task {
      do { try await Task.sleep(for: .seconds(2)) } catch { return }
      rowStatus.removeValue(forKey: user)
    }
  }

  private func startSyncIfReady() {
    guard active, client != nil, syncTask == nil else { return }
    let token = UUID()
    syncToken = token
    let prior = lastSyncTask
    let task = Task {
      defer {
        if syncToken == token { syncTask = nil }
      }
      await prior?.value
      var pause = 1.0
      while !Task.isCancelled, active, let c = client {
        do {
          let saved: Absorbed? = try await StandaloneCore.run {
            let events = try c.savedEvents()
            guard !events.isEmpty else { return nil }
            return try Self.absorbOnWorker(c, events: events)
          }
          if let saved, client === c { apply(saved) }
          guard !Task.isCancelled, active, client === c else { break }

          let outcome: Absorbed = try await StandaloneCore.run {
            let events = try c.sync(waitS: 25)
            if !events.isEmpty {
              return try Self.absorbOnWorker(c, events: events)
            }
            return Absorbed(friends: try Self.loadFriends(c), receivedFrom: nil)
          }
          if client === c { apply(outcome) }
          pause = 1.0
        } catch is CancellationError {
          break
        } catch YoError.Replaced {
          await handleReplaced(c)
          break
        } catch {
          syncLog.error("sync: \(String(describing: error), privacy: .public)")
          guard !Task.isCancelled, active else { break }
          do { try await Task.sleep(for: .seconds(pause)) } catch { break }
          pause = min(pause * 2, 30.0)
        }
      }
    }
    syncTask = task
    lastSyncTask = task
  }

  private func apply(_ absorbed: Absorbed) {
    if friends != absorbed.friends {
      friends = absorbed.friends
    }
    askNames()
    if let from = absorbed.receivedFrom {
      lastYoFrom = from
      WKInterfaceDevice.current().play(.notification)
    }
  }

  /// Kept without a name by a device of before, and nothing here knows it: the hub is asked, once a start (as the
  /// phones), and the name kept for every device.
  private func askNames() {
    guard let c = client else { return }
    let due = friends.filter { $0.name == StandaloneFriend.unnamed && askedNames.insert($0.user).inserted }
    guard !due.isEmpty else { return }
    Task {
      let named: [StandaloneFriend]? = try? await StandaloneCore.run {
        var found = false
        for friend in due {
          guard let name = Self.nonBlank((try? c.whois(name: friend.user))?.username) else { continue }
          try c.setFriend(user: friend.user, name: name, color: friend.color.map { UInt8(clamping: $0) })
          found = true
        }
        guard found else { return nil }
        try? c.writeStorage()
        return try Self.loadFriends(c)
      }
      if let named, client === c { apply(Absorbed(friends: named, receivedFrom: nil)) }
    }
  }

  /// The account took this watch out: its state goes and it links anew. Only for the client that failed (a late
  /// answer of an old client leaves a newer one alone), once.
  private func handleReplaced(_ failed: YoClient) async {
    guard !wiping, client === failed else { return }
    wiping = true
    defer { wiping = false }

    SyncedDoor.takenOut()
    let old = failed
    client = nil
    syncTask?.cancel()
    syncTask = nil
    for task in sendTasks.values { task.cancel() }
    sendTasks.removeAll()
    for task in statusTasks.values { task.cancel() }
    statusTasks.removeAll()
    transport?.reconnect()

    _ = try? await StandaloneCore.run {
      old.close()
      let key = try? StandaloneKey.load()
      StandaloneState.wipe(key: key)
      StandaloneKey.delete()
    }
    friends = []
    rowStatus = [:]
    lastYoFrom = nil
    startLink()
  }

  private func handleUnsupported() {
    syncTask?.cancel()
    syncTask = nil
    linkTask?.cancel()
    linkTask = nil
    screen = .error("Please update Yo")
  }

  private nonisolated static func absorbOnWorker(_ client: YoClient, events: [YoEvent]) throws -> Absorbed {
    var profiles: [String: String] = [:]
    for event in events {
      if case .profile(let user, let name) = event {
        profiles[user] = name
      }
    }
    let refreshed = try loadFriends(client)
    let byUser = Dictionary(refreshed.map { ($0.user, $0) }, uniquingKeysWith: { _, newer in newer })
    var seenContacts: [String: YoContact?] = [:]
    var receivedFrom: String?
    for event in events {
      let sender: String? = switch event {
      case .message(let user, _, _): user
      case .groupMessage(_, let user, _, _): user
      default: nil
      }
      guard let sender else { continue }
      let contact: YoContact?
      if let cached = seenContacts[sender] {
        contact = cached
      } else {
        let fetched = try client.contact(user: sender)
        seenContacts[sender] = fetched
        contact = fetched
      }
      if contact?.blocked == true { continue }
      receivedFrom = nonBlank(profiles[sender])
        ?? nonBlank(byUser[sender]?.name)
        ?? nonBlank(contact?.name)
        ?? nonBlank(contact?.handles.first)
        ?? StandaloneFriend.unnamed
    }
    client.acknowledge(events: events)
    // Photos and videos: this watch never shows them, so its fetch of each is done at once at the hub, else every one
    // to an account with a watch stayed there until its time ran out (one is fetched by each device). Best effort.
    for event in events {
      let kind: MessageKind? = switch event {
      case .message(_, _, let kind): kind
      case .groupMessage(_, _, _, let kind): kind
      default: nil
      }
      let media: YoMedia? = switch kind {
      case .photo(let media): media
      case .video(let media, _): media
      default: nil
      }
      if let media { StandaloneMediaAcks.add(media.id) }
    }
    StandaloneMediaAcks.send(client)
    return Absorbed(friends: refreshed, receivedFrom: receivedFrom)
  }

  private nonisolated static func allContacts(_ client: YoClient) throws -> [YoContact] {
    var all: [YoContact] = []
    var after: String?
    while true {
      let page = try client.contactsPage(after: after, limit: 200)
      all.append(contentsOf: page.contacts)
      guard let next = page.next, next != after else { return all }
      after = next
    }
  }

  private nonisolated static func allFriends(_ client: YoClient) throws -> [YoFriend] {
    var all: [YoFriend] = []
    var after: String?
    while true {
      let page = try client.friendsPage(after: after, limit: 200)
      all.append(contentsOf: page.friends)
      guard let next = page.next, next != after else { return all }
      after = next
    }
  }

  private nonisolated static func loadFriends(_ client: YoClient) throws -> [StandaloneFriend] {
    let stored = Dictionary(try allFriends(client).map { ($0.user, $0) }, uniquingKeysWith: { _, newer in newer })
    let contacts = try allContacts(client)
    var result: [String: StandaloneFriend] = [:]
    for contact in contacts {
      if contact.blocked || contact.gone { continue }
      let kept = stored[contact.user]
      if kept?.blocked == true { continue }
      let name = nonBlank(kept?.name)
        ?? nonBlank(contact.name)
        ?? nonBlank(contact.handles.first)
        ?? StandaloneFriend.unnamed
      result[contact.user] = StandaloneFriend(
        user: contact.user, name: name, color: kept?.color.map(Int.init), bot: contact.bot)
    }
    for kept in stored.values {
      if kept.blocked || result[kept.user] != nil { continue }
      let name = nonBlank(kept.name) ?? StandaloneFriend.unnamed
      result[kept.user] = StandaloneFriend(user: kept.user, name: name, color: kept.color.map(Int.init), bot: kept.bot)
    }
    return result.values.sorted {
      ($0.name.lowercased(), $0.user) < ($1.name.lowercased(), $1.user)
    }
  }

  private nonisolated static func nonBlank(_ text: String?) -> String? {
    guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
    return text
  }

  private static func errorText(_ error: Error) -> String {
    switch error {
    case YoError.Network: "Can't reach Yo"
    case YoError.Refused(429): productText(text: .tooManyTries, lang: .english)
    case YoError.Refused(let status) where status >= 500: "Can't reach Yo"
    case YoError.Refused(let status): "Refused (\(status))"
    case YoError.Clock: "Check Watch Date & Time"
    case YoError.State: "Account unavailable"
    case YoError.DeviceLimit(let devices): limitText(devices.count)
    default:
      error.localizedDescription.isEmpty ? "Something went wrong" : error.localizedDescription
    }
  }
}

/// Photos and videos to acknowledge at the hub (`absorbOnWorker`): kept while it fails (no connection, the hub busy)
/// and tried again with the next events; given up when the hub refuses it for good. Not saved: one left at an end of
/// the app goes with its time at the hub.
private enum StandaloneMediaAcks {
  nonisolated(unsafe) private static var pending: [Data] = []
  private static let lock = NSLock()

  static func add(_ id: Data) {
    lock.withLock { if !pending.contains(id) { pending.append(id) } }
  }

  static func send(_ client: YoClient) {
    for id in lock.withLock({ pending }) {
      do {
        try client.ackMedia(id: id)
      } catch let error as YoError where retryLater(error: error) {
        return
      } catch {}
      lock.withLock { pending.removeAll { $0 == id } }
    }
  }
}
