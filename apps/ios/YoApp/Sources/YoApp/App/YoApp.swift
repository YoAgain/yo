// The app: one scene, the list of friends; a UIKit app delegate only for the push token and silent pushes.
import CoreSpotlight
import SwiftUI
import Network
import UserNotifications
import YoCore
import os

@MainActor @Observable final class DeleteNotice {
  static let shared = DeleteNotice()
  let model = YoList()
  /// The list model's clock in ms: monotonic through sleep, so a seen Yo's fade runs in real time.
  nonisolated static var now: UInt64 { clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) / 1_000_000 }
  var receive: ((ListSnapshot) -> Void)?
  /// One Yo to a bar from outside the list (a group just made), as the list sends it (`FriendList.yoNow`).
  var yo: ((Friend) -> Void)?
  var banner: String?
}

/// The app's objects (made once, in `YoApp.init`), for the content of sheets: each sheet gets them once more
/// (`appObjects()`). On a Mac (the iPhone app in macOS 27) the Settings sheet's content found no `AccountStore` above
/// it although the list presenting it had one, and SwiftUI stopped the app (crash 318, "No Observable object").
@MainActor enum AppObjects {
  static var inbox: Inbox?
  static var friends: Friends?
  static var accounts: AccountStore?
  static var outbox: MediaOutbox?
}

/// "Offline" or a problem (tap: again), in a glass capsule floating over the content at the bottom edge: no room of its
/// own, so no bar moves as it comes and goes.
struct NoticeBar: View {
  private var notice: DeleteNotice { .shared }
  private func retry() {
    if !Availability.shared.offline { Problems.shared.retry?() }
    // "Offline" tapped: fresh connections and the inbox asked at once.
    else { Reconnect.now() }
  }

  var body: some View {
    ZStack {
      if let banner = notice.banner {
        HStack(spacing: 8) {
          Circle().fill(.red).frame(width: 7, height: 7)
          Text(banner).font(.custom("Montserrat-Bold", size: 16))
            .lineLimit(1).minimumScaleFactor(0.5)
          if banner == "Offline" {
            TimelineView(.periodic(from: .now, by: 0.45)) { context in
              let n = Int(context.date.timeIntervalSinceReferenceDate / 0.45) % 4
              Text(String(repeating: ".", count: n) + String(repeating: " ", count: 3 - n))
                .font(.custom("Montserrat-Bold", size: 16)).monospaced()
            }
            .padding(.leading, -6)
          }
        }
        // One element, the words alone: VoiceOver read the moving dots as an element of their own.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(banner)
        .accessibilityAddTraits(Problems.shared.retry == nil ? [] : [.isButton])
        .accessibilityAction { retry() }
        .foregroundStyle(.white)
        .padding(.horizontal, 18).frame(minHeight: 44)
        .contentShape(.capsule)
        .glassEffect(.regular, in: .capsule)
        .onTapGesture { retry() }
        .padding(.horizontal, 16)
        .transition(.opacity)
      }
    }
    .animation(.easeInOut(duration: 0.2), value: notice.banner)
  }
}

extension View {
  /// The app's objects again, on a sheet's content (`AppObjects`).
  func appObjects() -> some View {
    environment(AppObjects.inbox).environment(AppObjects.friends)
      .environment(AppObjects.accounts).environment(AppObjects.outbox)
  }
}

@main
struct YoApp: App {
  @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
  @State private var inbox: Inbox
  @State private var friends: Friends
  @State private var accounts: AccountStore
  @State private var outbox: MediaOutbox
  @Environment(\.scenePhase) private var phase
  private let notifications: NotificationDelegate

  init() {
    Perf.mark("launch.init")
    PerfProbe.watchLaunchLag()
    PerfProbe.profileLaunch()
    let foreground = ForegroundTurns()
    BackgroundTime.start(front: { foreground.isFront })
    StateStorage.access = StateAccessTime(front: { foreground.isFront })
    Launch.start()
    // A stuck "Offline" reported with the trail of the way to the hub (and one the last run was ended in).
    StuckOffline.start()
    Availability.shared.changed = { StuckOffline.offline($0, local: $1, remote: $2) }
    // Only once Yo is in front, never in a background launch (Action button, silent push).
    Launch.whenActive { MediaSignWarmup.start() }
    // Every turn is revocable, by Yo going to the background or by background time expiring. A sign-in's goes on there for
    // the time iOS gives, and is taken back before that ends (`SignInStep` makes it again).
    SharedAccess.foreground = { foreground.isActive }
    SharedAccess.hold = { expire in
      let signingIn = SharedStateFile.isSigningIn
      if !signingIn, let end = foreground.hold(expire) { return end }
      let task = Ended()
      let id = BackgroundTime.begin(signingIn ? "yo.signIn" : "yo.shared") {
        expire()
        task.end()
      }
      guard task.start(id) else { return signingIn ? foreground.hold(expire) : nil }
      return { task.end() }
    }
    NotSentYet.shared.system = NotSentYet.notifications()
    SendTime.shared.system = .init(
      begin: { over in
        let id = BackgroundTime.begin("yo.send") { over() }
        return id == .invalid ? nil : id.rawValue
      },
      end: { BackgroundTime.end(UIBackgroundTaskIdentifier(rawValue: $0)) },
      left: { UIApplication.shared.backgroundTimeRemaining })
    // A Yo from the Action button, Shortcuts or Siri: a success tap while Yo is in front.
    YoSend.sent = {
      Task { @MainActor in
        guard UIApplication.shared.applicationState == .active else { return }
        UINotificationFeedbackGenerator().notificationOccurred(.success)
      }
    }
    let inbox = Perf.timed("launch.inbox") { Inbox() }
    let friends = Perf.timed("launch.friends") { Friends() }
    let accounts = Perf.timed("launch.accounts") { AccountStore() }
    _inbox = State(initialValue: inbox)
    _friends = State(initialValue: friends)
    MediaStorage.sweepTemporary()
    let outbox = MediaOutbox()
    _accounts = State(initialValue: accounts)
    _outbox = State(initialValue: outbox)
    (AppObjects.inbox, AppObjects.friends, AppObjects.accounts, AppObjects.outbox) = (inbox, friends, accounts, outbox)
    NotSentYet.shared.waiting = [{ inbox.unsentHere }, { outbox.unsentHere }]
    NotSentYet.shared.began()
    // Another user than the one shown signed in: the list and what waited go.
    accounts.leaving = {
      Self.forget(friends, inbox, outbox)
      friends.add("YoGPT")
    }
    // Also signed out in the background, before there is a window.
    accounts.unsentHere = { inbox.unsentCount + outbox.unsentCount }
    accounts.wiping = {
      Self.forget(friends, inbox, outbox)
      outbox.clear(wiping: true)  // last: its files go only after this
    }
    inbox.undelivered.signedIn = { [weak accounts] in accounts?.client }
    notifications = NotificationDelegate(inbox: inbox, friends: friends, accounts: accounts)
    friends.stored = { [weak accounts] in accounts?.store($0, removed: $1, arrived: $2) }
    AppDelegate.silentSync = {
      let result = await inbox.syncOnce(accounts: accounts, friends: friends)
      var settled = false
      if let client = accounts.client { settled = (try? await Hub.run { client.waiting() == 0 }) ?? false }
      await YoSend.sendLate(settled: settled, gone: settled)
      return result
    }
    // Yos from outside the app that iOS cut off (LateYo): now, or told. For as long as the app runs.
    _ = NotificationCenter.default.addObserver(
      forName: UIApplication.didBecomeActiveNotification, object: nil, queue: nil
    ) { [weak accounts] _ in
      Task.detached { await YoSend.sendLate(settled: true) }
      Task {
        await accounts?.removed.again()
        await accounts?.saveSyncedAgain()
        await accounts?.readWaysBack()  // iCloud switched on or off in Settings
      }
    }
    Reconnect.inbox = { inbox.reconnect() }
    Reconnect.accounts = { accounts.openNow(wake: true) }
    Reconnect.outbox = { outbox.connected() }
    HubTransport.answered = { Problems.hubAnswered() }
    HubTransport.renewed = { Task { @MainActor in Reconnect.inbox?() } }
    Reconnect.watchPath()
    Reconnect.watchScenes()
    UNUserNotificationCenter.current().delegate = notifications
    WatchLink.shared.start()
    // Not in a launch for an intent, nor before the list.
    Launch.later { CrashReports.shared.start() }
    Perf.mark("launch.init.end")
  }

  /// What this phone kept of an account: the list, its media and what waited to go.
  private static func forget(_ friends: Friends, _ inbox: Inbox, _ outbox: MediaOutbox) {
    friends.reset()
    inbox.forgetMedia()
    outbox.clear()
    ShareInbox.clear()
    LateYo.forgetAll()
    NotSentYet.shared.forget()
  }

  private func updateBanner() {
    // A clock far off fails every request in TLS (the certificate's dates): not "Offline" but what to do about it.
    let clock = Availability.shared.wrongClock
    let snapshot = DeleteNotice.shared.model.connectivity(
      now: DeleteNotice.now,
      offline: Availability.shared.offline && !clock,
      failure: clock ? productProblemText(problem: .wrongClock, lang: .english) : Problems.shared.text)
    if let receive = DeleteNotice.shared.receive { receive(snapshot) }
    else { DeleteNotice.shared.banner = snapshot.banner }
  }

  var body: some Scene {
    WindowGroup {
      // A build the hub no longer takes (426): only the update screen, nothing behind it (VoiceOver included).
      Group {
        if AppUpdate.shared.needed {
          UpdateScreen().transition(.opacity)
        } else if accounts.account == nil {
          Onboarding().transition(.opacity)
        } else if accounts.updating {
          ProgressView("Yo is updating…").transition(.opacity)
        } else {
          FriendList().transition(.opacity)
        }
      }
      // A status bar at the side (the closed iPhone Duo): every sheet at full height (sheetDetents).
      .readsSideStatusBar()
      // The list shows it over its own controls (FriendList).
      .overlay(alignment: .bottom) {
        if accounts.account == nil || accounts.updating { NoticeBar().padding(.bottom, 10) }
      }
      // A scene means Yo opens for the screen: open the core now (a background launch opens it only on demand).
      .onAppear { accounts.openNow() }
      .onChange(of: Availability.shared.offline, initial: true) { _, _ in updateBanner() }
      .onChange(of: Availability.shared.wrongClock) { _, _ in updateBanner() }
      .onChange(of: Problems.shared.text) { _, _ in updateBanner() }
      .task(id: phase) {
        guard phase == .active else { return }
        HubTransport.front.store(true, ordering: .relaxed)
        // Every 20 s; every 3 s while a request failed ("Offline" shows or is about to): it goes as soon as the hub
        // answers, also while the inbox's own request still waits.
        var last = ContinuousClock.now - .seconds(20)
        while !Task.isCancelled {
          if Availability.shared.remote || last.duration(to: .now) >= .seconds(20) {
            last = .now
            await HubTransport.warmAnonymous()
          }
          do { try await Task.sleep(for: .seconds(Availability.shared.remote ? 3 : 1)) } catch { return }
        }
      }
      .task(id: phase) {
        guard phase == .active else { return }
        await accounts.watchState()
      }
      .animation(.smooth(duration: 0.5), value: accounts.account == nil)
      .animation(.smooth(duration: 0.5), value: AppUpdate.shared.needed)
      // Above every sheet, also one still appearing (`AccountAlert`).
      .onChange(of: AccountAlert.content(accounts), initial: true) { _, _ in AccountAlert.shared.update(accounts) }
      .onChange(of: accounts.account == nil) { _, out in
        // Out (signed out, deleted, or taken to another iPhone): this phone's friends go too.
        if out {
          Self.forget(friends, inbox, outbox)
        } else {
          // A new or re-signed-in account with nobody on the list gets YoGPT, who always answers.
          if friends.all.isEmpty {
            friends.add("YoGPT")
            Task { await inbox.identify(["YoGPT"], accounts: accounts, friends: friends) }
          }
          // An invite link opened on the way in comes next (FriendList), unless it is one's own name.
          if let me = accounts.account?.username { Invite.shared.signedIn(as: me) }
        }
      }
      // Invite links (justyo.co/NAME, yo://NAME); yo://camera and yo://open come from Yo's own intents.
      .onOpenURL { url in
        if url.scheme?.lowercased() == "yo", url.host()?.lowercased() == "camera" { AppRoute.shared.camera = true }
        else if url.scheme?.lowercased() == "yo", url.host()?.lowercased() == "open" {}
        else if Connect.link(url) { Connect.shared.open(url) }
        else { Invite.shared.open(url) }
      }
      .onContinueUserActivity(NSUserActivityTypeBrowsingWeb) { activity in
        if let url = activity.webpageURL { Invite.shared.open(url) }
      }
      // A friend or group tapped in Spotlight (FriendSpotlight): Yo opens on their bar.
      .onContinueUserActivity(CSSearchableItemActionType) { activity in
        if let target = activity.userInfo?[CSSearchableItemActivityIdentifier] as? String {
          AppRoute.shared.friend = target
        }
      }
      // The extensions, widgets and Siri see the list as it is (ShareBridge); at launch a few seconds after the first frame.
      .onChange(of: accounts.shareList(friends)) { _, list in
        Perf.timed("app.shareList") { ShareInbox.publish(list) }
      }
      .task { Launch.later { ShareInbox.publish(accounts.shareList(friends)) } }
      // The hub answers again though no other network came: what waited for it goes.
      .onChange(of: Availability.shared.offline) { _, offline in
        guard !offline else { return }
        outbox.connected(sure: false)
        inbox.wake()
      }
      .onChange(of: accounts.client == nil, initial: true) { _, none in
        guard !none, let client = accounts.client else { return }
        Perf.mark("app.client")
        outbox.received = { [inbox, friends, accounts] events, contacts, client in
          await inbox.handle(events, contacts: contacts, client: client, accounts: accounts, friends: friends)
        }
        outbox.flush(accounts: accounts)
        outbox.remake(accounts: accounts)
        ShareInbox.take(outbox: outbox, accounts: accounts)
        inbox.resendKept(from: true, accounts: accounts, friends: friends)
        inbox.fetchMedia(client: client)
        // A list with friends shows its saved copy and takes the storage later; one without takes it at once, and the
        // add row waits for it (`AccountStore.storageRead`).
        if friends.hasFriend {
          Launch.later { await accounts.takeStorage(into: friends) }
        } else {
          Task { await accounts.takeStorage(into: friends) }
        }
        Launch.later { CrashReports.shared.flush() }
        // Receipts, retries and prekeys due (spec 3.1, 3.2), also for a phone that only receives.
        Launch.later { await inbox.maintain(accounts: accounts, friends: friends) }
      }
        .environment(inbox)
        .environment(friends)
        .environment(accounts)
        .environment(outbox)
        .task(id: accounts.account == nil) {
          guard accounts.account != nil else { return }
          await inbox.askForNotifications()
          Push.shared.register()
        }
        // The push token to the hub once there is a token and an account (again for a new account or a reopened client).
        .task(id: "\(Push.shared.token ?? "")/\(accounts.account?.userID.base64EncodedString() ?? "")/\(accounts.client.map { "\(ObjectIdentifier($0).hashValue)" } ?? "")") {
          Launch.later { await accounts.refreshSupport() }
          await Push.shared.send(accounts)  // tries again for a while: last, so nothing waits for it
        }
        .onChange(of: phase, initial: true) { _, phase in
          // First, so what goes out on the return goes on fresh connections.
          Reconnect.phase(active: phase == .active, background: phase == .background)
          if phase == .background { accounts.refusedAskAgain() }
          guard phase == .active else { return }
          accounts.client?.hurry()
          WatchLink.shared.refresh()
          Perf.mark("app.active")
          accounts.openNow(wake: true)  // also resumes an unfinished old-install update
          AccountAlert.shared.update(accounts)  // one raised before the window was there
          Task { await inbox.collectDelivered() }
          Launch.later {
            await accounts.refreshSupport()
            await accounts.refreshFeaturesIfDue()
            await inbox.maintain(accounts: accounts, friends: friends)
          }
          // The push token the hub has not taken yet (its tries ended: offline, a TLS error) goes again.
          Task { await Push.shared.send(accounts, onReturn: true) }
          outbox.flush(accounts: accounts)
          outbox.remake(accounts: accounts)
          ShareInbox.take(outbox: outbox, accounts: accounts)
          if let client = accounts.client {
            inbox.fetchMedia(client: client)
            Task { _ = try? await Hub.run { client.markRead() } }  // the badge counts from none again
          }
          // The secure-account reminder of earlier builds, still pending on some phones.
          UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: ["yo.secure"])
        }
    }
  }
}

/// Background time (`CountedTime`) around each access to the state database: the app is never suspended inside SQLite with
/// a lock on the group's database (0xdead10cc). Without time left the access is refused (tried again later); when time
/// runs out, the access under way (milliseconds, at most SQLite's busy wait) finishes before the time is given back.
private final class StateAccessTime: StateAccess, @unchecked Sendable {
  /// Not in the background: in front, also while inactive under Face ID, a passkey sheet or Control Center.
  private let front: @Sendable () -> Bool
  private static let key = "yo.stateAccess"

  init(front: @escaping @Sendable () -> Bool) {
    self.front = front
  }

  private let time = CountedTime(
    ask: { over in
      let id = BackgroundTime.begin("yo.state") { over() }
      return id == .invalid ? nil : id.rawValue
    },
    give: { BackgroundTime.end(UIBackgroundTaskIdentifier(rawValue: $0)) })

  /// What ends each access of this thread (the core calls are synchronous); nil: one without background time.
  private var stack: [(@Sendable () -> Void)?] {
    get { Thread.current.threadDictionary[Self.key] as? [(@Sendable () -> Void)?] ?? [] }
    set { Thread.current.threadDictionary[Self.key] = newValue.isEmpty ? nil : newValue }
  }

  func begin() -> Bool {
    guard let end = time.begin() else {
      // None before iOS has made the app (`BackgroundTime`), and iOS may refuse it. In front, inactive too, the app is not
      // suspended, so the access goes on without it; only the background suspends it.
      // Within an App Intent's request (YoSend from the Action button, Shortcuts, Siri) the request keeps the app up,
      // as an extension's: refused here, every Yo sent from the background said "open busy" and did not go.
      guard front() || SharedAccess.inRequest else {
        Logger(subsystem: "app.justyo", category: "state-access").error("background time refused")
        return false
      }
      stack.append(nil)
      return true
    }
    stack.append(end)
    return true
  }

  func end() {
    guard let end = stack.popLast() else { return }
    end?()
  }
}

final class Ended: @unchecked Sendable {
  private let lock = NSLock()
  private var id = UIBackgroundTaskIdentifier.invalid
  private var ended = false

  func start(_ id: UIBackgroundTaskIdentifier) -> Bool {
    let keep = lock.withLock {
      guard !ended, id != .invalid else { return false }
      self.id = id
      return true
    }
    if !keep { finish(id) }  // expiry may have arrived before beginBackgroundTask returned
    return keep
  }

  func end() {
    let id = lock.withLock {
      defer { self.id = .invalid }
      ended = true
      return self.id
    }
    finish(id)
  }

  private func finish(_ id: UIBackgroundTaskIdentifier) {
    if id != .invalid {
      BackgroundTime.end(id)
    }
  }
}

/// In front the app shows a Yo on the sender's row with its sound, not a system banner.
final class NotificationDelegate: NSObject, UNUserNotificationCenterDelegate, Sendable {
  let inbox: Inbox
  let friends: Friends
  let accounts: AccountStore

  init(inbox: Inbox, friends: Friends, accounts: AccountStore) {
    self.inbox = inbox
    self.friends = friends
    self.accounts = accounts
  }

  // Completion handlers, not the async forms: UIKit takes the answer only on the main thread (an async answer from
  // another thread crashed in UIKit's snapshot update).
  func userNotificationCenter(
    _ center: UNUserNotificationCenter, willPresent notification: UNNotification,
    withCompletionHandler completionHandler: @escaping @Sendable (UNNotificationPresentationOptions) -> Void
  ) {
    let info = notification.request.content.userInfo
    // A Yo that did not go: said also while Yo is in front.
    if LateYo.isNotice(notification.request.identifier) {
      return DispatchQueue.main.async { completionHandler([.banner, .list, .sound]) }
    }
    // A push that names nobody: the app's own wait at the hub brings the Yo.
    guard let sender = info["from"] as? String else {
      return DispatchQueue.main.async { [accounts] in
        accounts.client?.hurry()
        completionHandler([])
      }
    }
    let senderName = info["sender"] as? String
    let id = info["id"] as? String ?? notification.request.identifier
    Task { @MainActor [inbox] in
      inbox.received(id: id, from: sender, senderName: senderName)
      completionHandler([])
      // Nor left in Notification Center (listed only after this answer).
      try? await Task.sleep(for: .seconds(0.5))
      await inbox.collectDelivered()
    }
  }

  /// "Yo Back" on the notification sends without opening the app, also while locked: as a guest in the App Group
  /// (YoSend), to the notification's `user`, else to the sender of the newest Yo.
  func userNotificationCenter(
    _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
    withCompletionHandler completionHandler: @escaping @Sendable () -> Void
  ) {
    let info = response.notification.request.content.userInfo
    let sender = info["from"] as? String
    let senderName = info["sender"] as? String
    let id = info["id"] as? String ?? response.notification.request.identifier
    let user = info["user"] as? String
    let action = response.actionIdentifier
    if action == Inbox.yoBack {
      Task.detached { [self] in
        await yoBack(to: user, named: sender)
        DispatchQueue.main.async { completionHandler() }
      }
      return
    }
    guard let sender, action == UNNotificationDefaultActionIdentifier else {
      return DispatchQueue.main.async { completionHandler() }
    }
    Task { @MainActor [inbox] in
      StuckOffline.tapped()
      inbox.received(id: id, from: sender, senderName: senderName)
      completionHandler()
    }
  }

  /// Without a `user` (an older notification): by name through the app's own client, once it has opened.
  private func yoBack(to user: String?, named sender: String?) async {
    let last = ShareBridge.readLastYo()
    if let owner = ShareBridge.readList()?.owner ?? last?.owner, let target = user ?? (sender == nil ? last?.to : nil) {
      do {
        try await YoSend.send(to: target, owner: owner)
        WidgetSent.note(to: target, back: true)
      } catch {
        let bar = ShareBridge.readList()?.friends.first { $0.to == target }
        await LateYo.tell(error, name: bar?.title ?? sender ?? last?.name ?? target, back: true)
      }
      return
    }
    guard let sender else { return }
    await yoBackInApp(named: sender)
  }

  @MainActor private func yoBackInApp(named sender: String) async {
    guard accounts.account != nil, let friend = friends.shownFriend(named: sender), !friend.blocked else { return }
    _ = await accounts.clientSoon(seconds: 5)
    _ = await inbox.send(to: friend, accounts: accounts, friends: friends)
  }
}

/// Work for the screen only, never in a background launch (an App Intent, a silent push), where the intent's own Yo
/// should have the CPU and shared state. At `App.init` UIKit says `.active` in any launch: the first
/// `didBecomeActive` is what tells.
@MainActor enum Launch {
  private static var active = false
  private static var waiting: [@MainActor () -> Void] = []
  private static var observer: NSObjectProtocol?
  private static var scene = false
  private static var waitingForScene: [@MainActor () -> Void] = []
  private static var sceneObserver: NSObjectProtocol?

  static func whenScene(_ work: @escaping @MainActor () -> Void) {
    if scene { return work() }
    start()
    waitingForScene.append(work)
  }

  static func start() {
    guard observer == nil else { return }
    sceneObserver = NotificationCenter.default.addObserver(
      forName: UIScene.willConnectNotification, object: nil, queue: .main
    ) { _ in
      MainActor.assumeIsolated {
        guard !scene else { return }
        scene = true
        let due = waitingForScene
        waitingForScene = []
        for work in due { work() }
      }
    }
    observer = NotificationCenter.default.addObserver(
      forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
    ) { _ in
      MainActor.assumeIsolated {
        guard !active else { return }
        active = true
        let due = waiting
        waiting = []
        for work in due { work() }
      }
    }
  }

  static func whenActive(_ work: @escaping @MainActor () -> Void) {
    if active { return work() }
    start()
    waiting.append(work)
  }

  /// Work the list needs neither to show nor to send: `seconds` after Yo is in front, at low priority.
  static func later(_ seconds: Double = 3, _ work: @escaping @MainActor () async -> Void) {
    whenActive {
      Task(priority: .utility) { @MainActor in
        try? await Task.sleep(for: .seconds(seconds))
        await work()
      }
    }
  }
}

/// Force font fallback and color glyph rasterization before the first media bar needs them.
private enum MediaSignWarmup {
  static func start() {
    DispatchQueue.global(qos: .userInitiated).async {
      autoreleasepool {
        Perf.timed("media.sign.warmup") {
          let format = UIGraphicsImageRendererFormat()
          format.scale = 3
          _ = UIGraphicsImageRenderer(size: CGSize(width: 160, height: 64), format: format).image { _ in
            ("📷🎥" as NSString).draw(at: .zero, withAttributes: [.font: UIFont.systemFont(ofSize: 36)])
          }
        }
      }
    }
  }
}

/// No main-queue hop while Rust holds its mutex: main-thread identity reads may be waiting for that mutex.
private final class ForegroundTurns: @unchecked Sendable {
  private let gate = NSLock()
  private var active: Bool
  /// Not in the background (inactive counts): a process there is not suspended.
  private var front: Bool
  private var turns: [UUID: @Sendable () -> Void] = [:]
  /// Has been active since this launch: a background launch never was (see `init`).
  private var seenActive = false
  private var observers: [NSObjectProtocol] = []

  init() {
    // Active only from the first `didBecomeActive`: at `App.init` UIKit says `.active` in any launch, a background one
    // (a silent push) too, where nothing ever says that it left, to take a turn back. Such a turn (the push token's
    // request at launch) held its flock into the suspension: 0xdead10cc. Until then each turn has background time.
    active = false
    // Front likewise only once a scene comes to the screen: in a background launch nothing ever says it left, and a
    // state access whose background time iOS refused went on as if in front, into the suspension.
    front = false
    observers = [
      NotificationCenter.default.addObserver(
        forName: UIScene.willEnterForegroundNotification, object: nil, queue: nil
      ) { [weak self] _ in self?.setFront(true) },
      NotificationCenter.default.addObserver(
        forName: UIApplication.willEnterForegroundNotification, object: nil, queue: nil
      ) { [weak self] _ in self?.setFront(true) },
      NotificationCenter.default.addObserver(
        forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: nil
      ) { [weak self] _ in self?.setFront(false) },
      NotificationCenter.default.addObserver(
        forName: UIApplication.didBecomeActiveNotification, object: nil, queue: nil
      ) { [weak self] _ in self?.setActive(true) },
      NotificationCenter.default.addObserver(
        forName: UIApplication.willResignActiveNotification, object: nil, queue: nil
      ) { [weak self] _ in self?.setActive(false) },
    ]
  }

  var isActive: Bool { gate.withLock { active } }
  var isFront: Bool { gate.withLock { front } }

  /// Going to the background takes back every turn, before the app is suspended.
  private func setFront(_ front: Bool) {
    let expired = gate.withLock {
      self.front = front
      guard !front else { return [@Sendable () -> Void]() }
      let expired = Array(turns.values)
      turns.removeAll()
      return expired
    }
    for expire in expired { expire() }
  }

  /// Once Yo has been active, also while inactive in front (Face ID or a passkey over it, Notification Center pulled
  /// down): iOS may refuse background time there, and a hub step right after Face ID (Delete Account) failed with
  /// "can't reach its server" before the app was active again. Not suspended in front, so inactive alone takes back
  /// no turn either: a system alert or a call's banner ended a sign-in under way.
  func hold(_ expire: @escaping @Sendable () -> Void) -> (@Sendable () -> Void)? {
    gate.withLock {
      guard active || (seenActive && front) else { return nil }
      let id = UUID()
      turns[id] = expire
      return { _ = self.gate.withLock { self.turns.removeValue(forKey: id) } }
    }
  }

  private func setActive(_ active: Bool) {
    gate.withLock {
      self.active = active
      if active { (front, seenActive) = (true, true) }
    }
    if !active { SharedAccess.resetContention() }
  }
}

extension SignInStep {
  private static var timesLeft = 0
  private static var observer: NSObjectProtocol?

  static func run<T>(
    cancelled: @MainActor () -> Bool = { false }, _ step: @MainActor () async throws -> T
  ) async throws -> T {
    if observer == nil {
      observer = NotificationCenter.default.addObserver(
        forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
      ) { _ in MainActor.assumeIsolated { timesLeft += 1 } }
    }
    let phone = Phone(
      left: { timesLeft }, inBackground: { UIApplication.shared.applicationState == .background },
      untilInFront: { await Reconnect.untilInFront() },
      begin: {
        let task = Ended()
        _ = task.start(BackgroundTime.begin("yo.signInStep") { task.end() })
        return { task.end() }
      })
    return try await run(phone, cancelled: cancelled, step)
  }
}

/// Back in front after being away, or on another network: fresh connections, the inbox asked at once.
@MainActor
enum Reconnect {
  /// The inbox's retry waits end (`Inbox.reconnect`).
  static var inbox: (() -> Void)?
  /// The account's state opened again at once if a try to open it waits for its next round (`AccountStore.openNow`).
  static var accounts: (() -> Void)?
  /// Photos and videos that met no connection go (`MediaOutbox.connected`).
  static var outbox: (() -> Void)?
  /// Out of front (or not in front yet: a launch in the background for a push or a widget): the first time in front
  /// reconnects.
  private static var away = true
  private static var monitor: NWPathMonitor?
  private static var path: (NWPath.Status, [NWInterface.InterfaceType])?
  private static var scenes: [NSObjectProtocol] = []

  /// In front since the reconnect of the return: a request now goes on the fresh connections. Not yet while a tapped
  /// notification opens Yo (inactive until then, which may take a while behind Face ID): one made then went on the
  /// connections from before the suspension.
  static var inFront: Bool { !away }

  /// `inFront`, asked before a wait for it: with a window active before either scene phase said so (or another one gone
  /// to the background), the return's reconnect now, never a wait for good.
  static func isInFront() -> Bool {
    if away, UIApplication.shared.connectedScenes.contains(where: {
      $0 is UIWindowScene && $0.activationState == .foregroundActive
    }) {
      phase(active: true, background: false)
    }
    return inFront
  }

  /// Once in front. False: cancelled before it.
  static func untilInFront() async -> Bool {
    while !isInFront() { guard (try? await Task.sleep(for: .milliseconds(20))) != nil else { return false } }
    return !Task.isCancelled
  }

  /// The list's window scene leaving and coming back, as UIKit tells it, beside SwiftUI's scene phase (the app's, over
  /// all its scenes): a return it does not report as one still reconnects. Either comes first; the other then changes
  /// nothing.
  static func watchScenes() {
    guard scenes.isEmpty else { return }
    let center = NotificationCenter.default
    scenes = [
      center.addObserver(forName: UIScene.didEnterBackgroundNotification, object: nil, queue: .main) { note in
        guard note.object is UIWindowScene else { return }
        MainActor.assumeIsolated { phase(active: false, background: true) }
      },
      center.addObserver(forName: UIScene.didActivateNotification, object: nil, queue: .main) { note in
        guard note.object is UIWindowScene else { return }
        MainActor.assumeIsolated { phase(active: true, background: false) }
      },
    ]
  }

  static func phase(active: Bool, background: Bool) {
    let name = background ? "background" : active ? "active" : "inactive"
    if name != lastPhase {
      lastPhase = name
      StuckOffline.trail.note("phase \(name)" + (active && away ? " (back in front)" : ""))
    }
    // Here too, not only with SwiftUI's phase: a return UIKit alone tells left it off (`HubTransport.nodes`).
    if active, !background {
      HubTransport.front.store(true, ordering: .relaxed)
      NotSentYet.shared.back()
      SendTime.shared.back()
    }
    if background {
      SendTime.shared.left()
      NotSentYet.shared.left()
      away = true
      Availability.shared.background()
      HubTransport.front.store(false, ordering: .relaxed)
      HubTransport.dropPolls()
    } else if active, away {  // not after Control Center or a notification pulled over Yo: the wait goes on
      away = false
      StuckOffline.returned()
      Availability.shared.foreground()
      now()
    }
  }
  private static var lastPhase = ""

  /// The network the phone uses now, as the path monitor last said: "wifi", "cellular", "wired", "other", "none".
  static var network: String {
    guard let path else { return "unknown" }
    guard path.0 == .satisfied else { return "none" }
    let names: [NWInterface.InterfaceType: String] = [.wifi: "wifi", .cellular: "cellular", .wiredEthernet: "wired"]
    return path.1.compactMap { names[$0] }.first ?? "other"
  }

  static func now() {
    HubTransport.reconnect()
    inbox?()
    accounts?()
    outbox?()
    // A sign-out the hub did not confirm: asked again now, in front or on a network (`PushOff`).
    if PushOff.pending { Task.detached(priority: .utility) { PushOff.retry() } }
  }

  /// A network that comes or changes (Wi-Fi to cellular, out of a dead spot) while in front: asked again at once.
  static func watchPath() {
    guard monitor == nil else { return }
    let monitor = NWPathMonitor()
    monitor.pathUpdateHandler = { update in
      let types: [NWInterface.InterfaceType] = [.wifi, .cellular, .wiredEthernet, .other].filter(update.usesInterfaceType)
      let status = update.status
      Task { @MainActor in
        defer { path = (status, types) }
        if let old = path, old.0 != status || old.1 != types {
          StuckOffline.trail.note("network \(status == .satisfied ? types.map { "\($0)" }.joined(separator: "+") : "none")")
        }
        guard let old = path, old.0 != status || old.1 != types, status == .satisfied,
          UIApplication.shared.applicationState != .background
        else { return }
        Availability.shared.foreground()
        now()
      }
    }
    monitor.start(queue: DispatchQueue(label: "app.justyo.path"))
    self.monitor = monitor
  }
}
