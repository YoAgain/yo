// Turns the hub's bare "Yo" push into one notification per new Yo, with its sender and avatar,
// as a guest on the app's state (SharedState). Media is prefetched before delivery: afterwards iOS may end the
// process mid-fetch, wasting the hub's fetch. A push with nothing new re-delivers the newest quietly in place of the
// shown ones, or says "No new Yos" quietly; one that cannot be read says "You may have received a Yo" (NotifyFallback)
// and records why.
import Foundation
import Security
import UserNotifications
import WidgetKit
import YoCore

@objc(YoNotificationService)
final class NotificationService: UNNotificationServiceExtension {
  private var pending = Pending()

  override func didReceive(
    _ request: UNNotificationRequest, withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void
  ) {
    Perf.mark("nse.start")
    ShareBridge.registerCategories()  // "Yo Back" on it, also before the app has run since a restart
    let content = (request.content.mutableCopy() as? UNMutableNotificationContent) ?? UNMutableNotificationContent()
    content.title = ""  // The fallback only has a body.
    let pending = Pending()
    self.pending = pending
    pending.set(content: content, handler: contentHandler)
    let start = Date.now
    // Asked at once, beside the fetch, for the sound (the first unread of a conversation sounds); waited for at most
    // half a second after the fetch, so no Yo waits on a slow answer. The badge is the core's count (YoClient.unread).
    let listing = Listing()
    UNUserNotificationCenter.current().getDeliveredNotifications { listing.set($0) }
    CoreThreads.start {
      pending.lifetime.run {
        switch Self.newest(until: start + Self.readingTime) {
        case .failure(let reason):
          pending.fallback(reason)
        case .success(let (client, _, false)):
          // Newer Yos than those read wait at the hub still, the push's among them: no sender is named (it would be
          // another's). What was read waits in the state for the app.
          _ = pending.update { content in
            content.body = NotifyFallback.newYos
            content.badge = NSNumber(value: client.unread())
          }
          pending.deliver()
        case .success(let (client, events, true)):
          // Before delivery (see header); new fetches start only within 5 s of the push.
          Prefetch.fetch(events, client: client, startingBefore: start + 5)
          // Read just before writing: what the app wrote meanwhile is in it. The newest few, after very many at once:
          // each is a notification with a picture made, and a name looked up.
          let senders = autoreleasepool {
            ShareBridge.yos(
              in: events,
              name: { user in autoreleasepool { ShareBridge.name(of: user, client: client) } },
              group: { id in (try? client.groups())?.first { $0.id == id }?.name ?? "" },
              requests: ShareBridge.requests(of: client, in: events))
          }
          Self.letGo()
          ShareBridge.noteLast(senders, client: client)
          Self.rise(senders, client: client)
          // What another device of this account showed (Sync Read): its notifications go and its Yos are not shown
          // again (a push whose Yos all were is one with nothing new). Matched against iOS's list as it is now, not
          // as asked at the start: another process may have posted meanwhile.
          var delivered = listing.notifications(waiting: 0.5)
          var fresh = senders
          if let marks = try? client.takeSeen(), !marks.isEmpty {
            let now = Listing()
            UNUserNotificationCenter.current().getDeliveredNotifications { now.set($0) }
            let listed = now.notifications(waiting: 0.5) ?? delivered ?? []
            let gone = Set(ShareBridge.seen(listed, by: marks))
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: Array(gone))
            delivered = listed.filter { !gone.contains($0.request.identifier) }
            fresh = senders.filter { !ShareBridge.covered(thread: $0.user, id: $0.id, by: marks) }
          }
          // iOS shows the push whatever its content, so it carries the newest Yo; the others are added beside it.
          let replaced = pending.update {
            ShareBridge.write($0, fresh, over: delivered ?? [], unread: client.unread(),
              // Out of time: a group of a Yo's may not have been asked for.
              unsure: client.unsure() || Date.now >= start + Self.readingTime)
          } ?? []
          pending.deliver(replacing: replaced)
        }
        Perf.mark("nse.delivered")
      }
    }
  }

  override func serviceExtensionTimeWillExpire() {
    pending.fallback(.timeout)
  }

  /// iOS's list of delivered notifications, once it answered.
  private final class Listing: @unchecked Sendable {
    private let lock = NSLock()
    private let answered = DispatchSemaphore(value: 0)
    private var answer: [UNNotification]?

    func set(_ notifications: [UNNotification]) {
      lock.withLock { answer = notifications }
      answered.signal()
    }

    /// Nil if iOS has not answered within `seconds` from now.
    func notifications(waiting seconds: Double) -> [UNNotification]? {
      if let answer = lock.withLock({ answer }) { return answer }
      guard answered.wait(timeout: .now() + seconds) == .success else { return nil }
      answered.signal()
      return lock.withLock { answer }
    }
  }

  /// The bars of `yos` (newest first) on top of the list the widgets show, as the app's list lifts them on taking
  /// them: the app may not run before the widgets are next looked at. The app writes its own list when it does.
  static func rise(_ yos: [ShareBridge.Yos], client: YoClient) {
    guard let file = ShareBridge.friendsFile, let list = ShareBridge.readList(),
      list.owner == Hub.bytes(client.userId())?.base64EncodedString()
    else { return }
    var rest = list.friends
    var risen: [ShareBridge.Friend] = []
    for yo in yos {
      if let at = rest.firstIndex(where: { $0.to == yo.user }) { risen.append(rest.remove(at: at)) }
    }
    let friends = risen + rest
    guard friends != list.friends,
      let data = try? JSONEncoder().encode(ShareBridge.List(owner: list.owner, friends: friends))
    else { return }
    Diagnostics.attempt({ try data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]) })
    WidgetCenter.shared.reloadAllTimelines()
  }

  /// How long the app may hold the state before the push goes out unread.
  static let lockWait = 10.0

  /// Memory freed goes back to iOS now: it counts against the service's 24 MB until then.
  private static func letGo() { malloc_zone_pressure_relief(nil, 0) }

  /// How long after the push the inbox is read on (`InboxPages`): iOS gives about 30 s, and a page under way may take
  /// its network's 10.
  /// Yo Dev only: YO_NSE_SECONDS sets it (0: the first few alone), to measure.
  static let readingTime: TimeInterval =
    (Hub.isDevApp ? ProcessInfo.processInfo.environment["YO_NSE_SECONDS"].flatMap(Double.init) : nil) ?? 15

  /// Notifications one push shows at most, its own among them.
  static let mostShown = 20

  /// The last Yos to come, of people or in groups: what else came (a changed name, what was read elsewhere) takes
  /// none of their places.
  static func lastYos(of events: [YoEvent]) -> [YoEvent] {
    events.filter {
      switch $0 {
      case .message, .groupMessage: true
      default: false
      }
    }.suffix(mostShown)
  }

  /// The last Yos new since, and whether the inbox was read to its end (`InboxPages`).
  private static func newest(until end: Date) -> Result<(YoClient, [YoEvent], Bool), NotifyFallback.Reason> {
    let client: YoClient
    switch Perf.timed("nse.open", {
      Guest.opened(within: lockWait, timeout: 10, followUps: FollowUps(budget: SharedAccess.requestBudget))
    }) {
    case .success(let opened): client = opened
    case .failure(.keychain(errSecInteractionNotAllowed)): return .failure(.lockedBeforeFirstUnlock)
    case .failure(.noGroup), .failure(.noAccount):
      // Signed out here, and the hub not told yet that this phone wants no more pushes: asked now (it is online).
      if PushOff.pending { PushOff.retry() }
      return .failure(.noAccount)
    case .failure(.restore): return .failure(.decrypt)
    case .failure(.busy): return .failure(.busy)
    case .failure(.keychain): return .failure(.other)
    }
    do {
      // Within a page too: it is several requests.
      client.readInboxFor(ms: UInt64(max(0, end.timeIntervalSinceNow) * 1000))
      let (events, whole) = try Perf.timed("nse.sync", {
        try InboxPages.read(
          until: end, keeping: mostShown,
          sync: {
            defer { letGo() }
            return try autoreleasepool { lastYos(of: try client.sync(waitS: 0)) }
          }, more: { client.inboxMore() }, later: { client.parkedPause(after: $0) != nil })
      })
      // A fetch as the app's: this device is in use, not one to clean up at a next sign-in.
      OwnDeviceCleanup(
        folder: FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: ShareBridge.group)
      ).markFetched(userID: client.userId(), deviceKey: client.deviceKey())
      // Its Yo is taken from the hub, but waits for its sender's new device to be looked up: not the last one said again.
      let waits = events.isEmpty && client.deferredDueMs() != nil
      return .success((client, events, whole && !waits))
    } catch YoError.Network(let message) {
      // A step's turn refused (SharedAccess.unavailable): the app held the state, not the network.
      return .failure(message == SharedAccess.unavailableMessage ? .busy : .network)
    } catch YoError.Clock {
      return .failure(.clock)
    } catch YoError.Refused(let status) {
      return .failure(.hubStatus(status))
    } catch YoError.Protocol, YoError.State, YoError.Closed {
      return .failure(.decrypt)
    } catch {
      return .failure(.other)
    }
  }

  /// Delivered once, by the work or by the time running out, whichever first.
  private final class Pending: @unchecked Sendable {
    let lifetime = SharedAccess.Lifetime()
    private let lock = NSLock()
    private var content: UNMutableNotificationContent?
    private var handler: ((UNNotificationContent) -> Void)?

    func set(content: UNMutableNotificationContent, handler: @escaping (UNNotificationContent) -> Void) {
      lock.withLock { (self.content, self.handler) = (content, handler) }
    }

    /// Written by `update`: the time running out hands it over as it is.
    private var read = false

    func update<T>(_ change: (UNMutableNotificationContent) -> T) -> T? {
      lock.withLock {
        guard let content else { return nil }
        read = true
        return change(content)
      }
    }

    func fallback(_ reason: NotifyFallback.Reason) {
      let unread = lock.withLock {
        guard let content, !read else { return false }
        content.body = NotifyFallback.text
        return true
      }
      if unread { NotifyFallback.record(reason) }
      deliver()
    }

    /// `replaced` is removed before handing over: afterwards iOS may freeze the process.
    func deliver(replacing replaced: [String] = []) {
      let (content, handler) = lock.withLock {
        defer { (self.content, self.handler) = (nil, nil) }
        return (self.content, self.handler)
      }
      if let content, let handler {
        lifetime.stop()
        if !replaced.isEmpty { UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: replaced) }
        handler(CommunicationNotification.updated(content))
      }
    }
  }
}
