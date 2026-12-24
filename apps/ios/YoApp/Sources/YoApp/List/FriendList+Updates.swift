import PhotosUI
import SwiftUI
import UIKit
import YoCore

/// The list's reactions to what changes, and the core's snapshots rendered into the bars.
extension FriendList {
  func reacting(_ content: some View) -> some View {
    changes(content)
      // A video shared to a friend, too long, the share sheet closed before its part was chosen: the trimmer here, once
      // nothing else is on screen. It outlives this task, which ends as soon as the trimmer is up.
      .task(id: scenePhase == .active ? ShareInbox.trims.next?.share.id : nil) {
        guard scenePhase == .active, ShareInbox.trims.next != nil else { return }
        while !freeForTrimmer {
          do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
        }
        await ShareInbox.choose(outbox: outbox, accounts: accounts) { videoTrim = $0 }
      }
      .onChange(of: cheers) { Haptic.arrival() }
      .sensoryFeedback(.start, trigger: recordingFor) { (_: Friend?, new: Friend?) in new != nil }
      .sensoryFeedback(.selection, trigger: viewing) { (old: [Arrival]?, new: [Arrival]?) in old == nil && new != nil }
      .preferredColorScheme(.dark)  // white status bar and bar items on purple
  }

  /// No sheet, alert, picker, camera hold or viewer, and no banner of what did not go still to be read. The alerts have
  /// no state in common, so UIKit is asked too.
  var freeForTrimmer: Bool {
    let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
      .filter { $0.activationState == .foregroundActive }
    return listVisible && cameraEdgeEnabled && !edgeActive && !cameraCovered && Problems.shared.shown != .failed
      && !scenes.isEmpty
      && scenes.flatMap(\.windows).allSatisfy { $0.rootViewController?.presentedViewController == nil }
  }

  func changes(_ content: some View) -> some View {
    content
      .onChange(of: inbox.arrived, initial: true) { arrived() }
      .onAppear {
        listVisible = true
        cameraAuthorized = Camera.authorized
        Perf.timed("list.appear.publish") { publish(listModel.foreground(now: listNow, active: scenePhase == .active)) }
        #if YO_DEV
        HitchMonitor.shared.start()
        HitchMonitor.shared.scene = "list"
        #endif
        PerfProbe.install()
        Haptic.prepareArrival()
        Perf.mark("launch.appear.end")
      }
      .task {
        try? await Task.sleep(for: .milliseconds(700))
        while listScrolling && !Task.isCancelled {
          try? await Task.sleep(for: .milliseconds(250))
        }
        guard !Task.isCancelled, !cameraPrepared, !edgeActive, !cameraOn, !cameraCovered,
              scenePhase == .active, Camera.authorized else { return }
        HitchScene.event("camera prepare", then: "list")
        await camera.prepare()
        guard !Task.isCancelled, !edgeActive, !cameraOn, !cameraCovered, scenePhase == .active else { return }
        await readZooms()
        cameraPrepared = true
      }
      .task { await inbox.listen(accounts: accounts, friends: friends) }
      .onChange(of: listFriends, initial: true) { syncListFriends() }
      .onChange(of: inbox.memberNames) { syncSenderNames() }
      .onChange(of: inbox.mediaChanges) { syncListMedia() }
      .onChange(of: outbox.unsentTo, initial: true) { syncUnsent() }
      .onChange(of: inbox.unsentBars) { syncUnsent() }
      .onChange(of: inbox.undelivered.users, initial: true) { syncUndelivered() }
      .onChange(of: Set(friends.all.filter { !$0.blocked }.compactMap(\.user))) { before, now in
        // Removed or blocked, here or on another device: nothing of theirs is kept.
        for user in before.subtracting(now) { inbox.undelivered.forget(user) }
        syncUndelivered()
      }
      .task { await inbox.undelivered.load() }
      .onChange(of: inbox.sentElsewhere) {
        // Sent from another device of this account: the bar shows it as a Yo sent here.
        for user in inbox.takeSentElsewhere() {
          if let bar = friends.all.first(where: { $0.user == user }) { showSent(to: bar, BarSendText.sentYo, thenOnTop: true) }
        }
      }
      .onAppear {
        // A photo or video that did not go at first and went now: its bar tells it.
        outbox.wentLater = { to, kind in
          guard let friend = friends.all.first(where: { $0.target == to }) else { return }
          Stats.sent(to: friend.name, at: .now)  // its time; counts stay as they were
          Task { await showGone(to: friend, kind == .video ? BarSendText.sentVideo : BarSendText.sentPhoto) }
        }
        outbox.passedOn = { to in inbox.sentElsewhere(to: to, accounts: accounts) }
        outbox.waits = { to, words in
          guard let friend = friends.all.first(where: { $0.target == to }) else { return }
          showSent(to: friend, words)
        }
        // A Yo kept without a network and gone, or refused, now: its bar tells it, as after a tap.
        inbox.keptEnded = { friend, words in
          if words == Inbox.groupEmpty { emptyGroup.found(friend) }
          showSent(to: friend, words ?? BarSendText.sentYo, thenOnTop: words == nil)
        }
        // A photo for a group nobody else is in did not go and never will: the list asks to delete the group, as after
        // a Yo.
        outbox.groupEmpty = { to in
          guard let friend = friends.all.first(where: { $0.target == to }) else { return }
          emptyGroup.found(friend)
          showSent(to: friend, Inbox.groupEmpty)
        }
        let (queue, inbox, bars) = (outbox, inbox, bars)
        friends.leftGroups = { left, gone in
          emptyGroup.left(left)
          for bar in gone { bars.leave(bar) }
          inbox.dropUnsent(to: left)
          queue.drop(to: left)
        }
      }
      .onChange(of: scenePhase, initial: true) { publish(listModel.foreground(now: listNow, active: scenePhase == .active)) }
      // A Yo sent from outside the list (Action button, Control Center, Siri, a notification's Yo Back): on top.
      .task { IntentSent.listen(); takeIntentSent() }
      .onChange(of: scenePhase) { _, phase in
        guard phase == .active else { return }
        takeIntentSent()
      }
      .onReceive(NotificationCenter.default.publisher(for: IntentSent.changed)) { _ in takeIntentSent() }
      // An extension wrote the shared state: what it saved comes to the list at once.
      .task { StateChanged.listen() }
      .onReceive(NotificationCenter.default.publisher(for: StateChanged.changed)) { _ in
        guard scenePhase == .active else { return }
        Task { await inbox.takeSaved(accounts: accounts, friends: friends) }
      }
      // "Yo Camera" (Shortcuts, Siri, the Action button): open straight in camera mode, once no sheet is up.
      .onChange(of: AppRoute.shared.camera && !sheetUp && viewing == nil && videoTrim == nil && !libraryOpen, initial: true) { _, on in
        if on { AppRoute.shared.camera = false; if !cameraOn { cameraSwitched(true) } }
      }
      // A friend opened from Spotlight: their bar in view.
      .onChange(of: AppRoute.shared.friend, initial: true) { _, target in
        guard let target else { return }
        AppRoute.shared.friend = nil
        if cameraOn { cameraSwitched(false) }
        guard let friend = friends.shown.first(where: { $0.target == target }) else { return }
        withAnimation(.snappy) { position.scrollTo(id: friend.key.uuidString, anchor: .center) }
      }
      // A sheet coming up over the camera (none should): the list under it, not the camera.
      .onChange(of: sheetUp) { _, up in if up && cameraOn { cameraSwitched(false) } }
      // Back after more than 30 s away: the list again, not the camera (a quick app switch keeps the camera).
      .onChange(of: scenePhase) { _, phase in
        if phase == .background { leftAt = .now }
        if phase == .active {
          cameraAuthorized = Camera.authorized
          if let away = leftAt {
            leftAt = nil
            if cameraOn, Date.now.timeIntervalSince(away) > 30 { cameraSwitched(false) }
          }
        }
        syncCamera()
      }
      .onChange(of: cameraEdgeEnabled) { _, enabled in
        if !enabled && edgePrimed { edgePrimed = false }
      }
      .onChange(of: cameraShouldRun, initial: true) { _, _ in
        syncCamera()
      }
      // What an ended Yo still waited for from Photos: told, never dropped without a word.
      .task(id: scenePhase == .active) {
        guard scenePhase == .active else { return }
        let left = (Self.toldLeft ? [] : PickWaits.left) + (ShareBridge.container.map { PickNotes.lost(in: $0).take() } ?? [])
        Self.toldLeft = true
        guard !left.isEmpty else { return }
        // Until it is tapped: nobody may be looking in the first seconds.
        let words = PickWords.unsent(videos: left)
        Problems.shared.say(words, stays: true) { Problems.shared.unsay(words) }
      }
      .onDisappear {
        listVisible = false
        edgePrimed = false
        edgeActive = false
        edgeSettling = false
        edgeOffset = 0
        libraryOpen = false
        cameraSwitched(false)
        camera.setRunning(false)
        publish(listModel.rowsVisible(now: listNow, ids: []))
        publish(listModel.foreground(now: listNow, active: false))
        clocks.stop()
      }
      // An invite link's name, once the hub can be asked (Invite.swift); kept while it does not answer, asked again
      // when the connection is back or the app comes to the front.
      .task(id: "\(Invite.shared.pending ?? "")/\(accounts.client != nil)/\(Availability.shared.offline)/\(scenePhase)") {
        guard let name = Invite.shared.pending, accounts.client != nil, !Availability.shared.offline,
          scenePhase == .active
        else { return }
        if await invited(name), Invite.shared.pending == name { Invite.shared.pending = nil }
      }
      // A connect link's service, once the hub can be asked (Connect.swift): none there is "Not on Yo" at once, no
      // question; a hub that does not answer asks as before.
      .task(id: "\(Connect.shared.opened?.service ?? "")/\(Connect.shared.opened?.code ?? "")/\(accounts.client != nil)") {
        guard let request = Connect.shared.opened, let client = accounts.client else { return }
        let onYo = (try? await Hub.run(reportErrors: false) { client.serviceOnYo(service: request.service) }) ?? true
        guard Connect.shared.opened == request else { return }
        Connect.shared.opened = nil
        if onYo { Connect.shared.pending = request } else { Problems.shared.report(.notOnYo) }
      }
      .task { for await names in camera.codes() { codesSighted(names) } }
  }

  /// New Yos since the last batch (`Inbox.batchSeconds`): one haptic, each sender's bar on top once.
  func arrived() {
    Perf.timed("list.arrived") {
      let batch = inbox.takeArrivals()
      guard !batch.isEmpty else { return }
      syncListFriends()
      if !inbox.catchingUp { cheers += 1 }
      var changes: [ListChange] = []
      for arrival in batch {
        guard let friend = friends.shownBar(for: arrival) else { continue }
        let sender = groupSender(arrival, friend: friend)
        if let sender, let name = sender.name { changes.append(.senderNamed(user: sender.user, name: name)) }
        changes.append(.received(id: friend.key.uuidString,
          kind: arrival.video != nil ? .video : (arrival.photo != nil ? .photo : .yo), token: arrival.id,
          sender: sender?.user))
      }
      withAnimation(inbox.busy ? nil : .snappy(duration: 0.2)) { publish(changes) }
      syncListMedia()
    }
  }

  func groupSender(_ arrival: Arrival, friend: Friend) -> (user: String, name: String?)? {
    guard friend.group != nil else { return nil }
    // Plain group Yo ids are group/user/time; media ids start with group+user.
    guard let user = Inbox.sender(of: arrival) ?? arrival.id.split(separator: "/").dropFirst().first.map(String.init)
    else { return nil }
    return (user, inbox.memberNames[user] ?? friends.all.first(where: { $0.user == user })?.name)
  }

  /// Many changes at once: each snapshot is the whole list and `publish` goes through all of it, so one per contact or
  /// Yo held the screen for seconds with thousands of them (#54).
  func publish(_ changes: [ListChange]) {
    if !changes.isEmpty { publish(listModel.all(now: listNow, changes: changes)) }
  }

  func syncSenderNames() { publish(senderNames()) }

  func senderNames() -> [ListChange] {
    var names = Dictionary(friends.all.compactMap { friend in friend.user.map { ($0, friend.name) } },
      uniquingKeysWith: { first, _ in first })
    names.merge(inbox.memberNames) { _, known in known }
    return names.compactMap { user, name in name == "?" ? nil : .senderNamed(user: user, name: name) }
  }

  func syncListFriends() {
    Perf.timed("list.syncFriends") {
      // The names and media come with the rows: published once, below.
      let rows = listModel.friends(now: listNow, rows: listFriends)
      let changes = senderNames() + listMediaChanges()
      if changes.isEmpty { publish(rows) } else { publish(changes) }
    }
  }

  func syncListMedia() { publish(listMediaChanges()) }

  func listMediaChanges() -> [ListChange] {
    var changes: [ListChange] = []
    for friend in friends.shown {
      let id = friend.key.uuidString
      let waiting = inbox.media(for: friend) ?? []
      let videos = waiting.map(\.isVideo)
      guard (listMedia.each[id] ?? []) != videos else { continue }
      listMedia.each[id] = videos
      changes.append(.mediaChanged(id: id, kinds: videos.map { $0 ? .video : .photo }))
      // Kept from before a restart, no Yo told the model who sent it: the newest one's sender, from its id.
      if friend.group != nil, let user = waiting.last.flatMap(Inbox.sender(of:)) {
        changes.append(.mediaSender(id: id, user: user))
      }
    }
    return changes
  }

  /// Projects core state into per-row observable render slots; gestures and artwork stay here.
  func publish(_ snapshot: ListSnapshot) {
    DeleteNotice.shared.receive = { publish($0) }
    DeleteNotice.shared.yo = { bar in Task { await yoNow(bar) } }
    DeleteNotice.shared.banner = snapshot.banner
    let now = Date.now
    let order = snapshot.rows.map(\.id)
    let anchor = snapshot.lockedRow ?? lockedRow
    if order != listOrder {
      // Only a reshuffle of the same bars waits for the taps to end; a bar added or gone goes at once.
      if !listOrder.isEmpty && Set(order) == Set(listOrder) && orderHeld(now) {
        heldOrder = order
        if heldSince == nil { heldSince = now }
        scheduleHeldFlush()
      } else {
        applyOrder(order, anchor: anchor, promote: !listOrder.isEmpty)
      }
    } else {
      heldOrder = nil
      heldSince = nil
    }
    // A press alone never scrolls (a swipe up to the App Switcher starts as one on the lowest bar): only a reorder
    // does, and keeps the touched bar where it stands (`applyOrder`).
    lockedRow = snapshot.lockedRow
    let friendsByID = Dictionary(friends.shown.map { ($0.key.uuidString, $0) }, uniquingKeysWith: { a, _ in a })
    for row in snapshot.rows {
      guard let friend = friendsByID[row.id] else { continue }
      let bar = bars.of(friend)
      let sending = !bar.outgoing.isEmpty || !row.sending ? bar.sendingBatch : nil
      let title = sending == nil ? row.title : BarSendText.sentYo
      // The sent photos go with their "Sent Yo", in the same update.
      if !bar.sentStack.isEmpty, title != BarSendText.sentYo || !bar.outgoing.isEmpty || bar.sendingBatch != nil {
        bar.sentStack = []
      }
      let count = sending?.count ?? Int(row.count)
      if bar.modelTitle != title { bar.modelTitle = title }
      if bar.modelCount != count { bar.modelCount = count }
      if bar.modelMarkCount != Int(row.markCount) { bar.modelMarkCount = Int(row.markCount) }
      if bar.modelMediaSign != row.mediaSign { bar.modelMediaSign = row.mediaSign }
      if bar.hasNotice != (row.noticeDeadline != nil) { bar.hasNotice = row.noticeDeadline != nil }
      let paused = !row.clockRunning
      let pauseChanged = bar.modelPaused != paused
      if pauseChanged { bar.modelPaused = paused }
      if bar.modelUnsent != row.unsent { bar.modelUnsent = row.unsent }
      if bar.modelUndelivered != row.undelivered { bar.modelUndelivered = row.undelivered }
      if bar.modelLine != row.line { bar.modelLine = row.line }
      let previous = landings[friend.name]
      if row.yoCount > 0 {
        var landing = Landing(first: row.yoToken, count: Int(row.yoCount), total: Int(row.yoTotal))
        landing.paused = paused
        landing.fadeElapsed = Double(row.fadeElapsed ?? 0) / 1000
        if let elapsed = row.fadeElapsed {
          let date = now.addingTimeInterval(-Double(elapsed) / 1000)
          landing.fading = previous?.fading.flatMap { abs($0.timeIntervalSince(date)) < 0.05 ? $0 : nil } ?? date
        }
        if landing != previous { landings[friend.name] = landing }
      } else if previous != nil {
        landings[friend.name] = nil
      }
    }
    listDeadline = snapshot.nextTick
    if snapshot.nextTick != nil { clocks.start { tickClocks() } } else { clocks.stop() }
  }

  func applyOrder(_ order: [String], anchor: String?, promote: Bool) {
    heldOrder = nil
    heldSince = nil
    let old = listOrder
    var places: [String: Range<Double>] = [:]
    for id in old {
      guard let place = UUID(uuidString: id).flatMap({ bars.each[$0]?.place }) else { continue }
      places[id] = Double(place.top)..<Double(place.top + max(0, place.frame.height))
    }
    // In one frame, no sliding: the bars stand in their new places at once.
    var instant = Transaction(); instant.disablesAnimations = true
    withTransaction(instant) {
      if let anchor, let place = anchorPlace(anchor) { position.scrollTo(id: anchor, anchor: place) }
      else if !scrolled { position.scrollTo(edge: .top) }
      listOrder = order
      if promote { friends.promoteBatch(order.reversed().compactMap(UUID.init(uuidString:))) }
    }
    if !old.isEmpty, let first = order.indices.first(where: { $0 >= old.count || old[$0] != order[$0] }) {
      tapPlaces.reordered(moved: Set(order[first...]), places: places, now: .now)
    }
  }

  /// The touched bar's place in the viewport as a scroll anchor: the same point of bar and viewport meet, so the bar
  /// stays exactly where it is. None when it is not on screen (then nothing scrolls for it).
  func anchorPlace(_ id: String) -> UnitPoint? {
    guard let key = UUID(uuidString: id), let place = bars.each[key]?.place else { return nil }
    let room = place.viewport - place.frame.height
    guard room > 0, place.frame.maxY > 0, place.frame.minY < place.viewport else { return nil }
    return UnitPoint(x: 0.5, y: min(1, max(0, place.frame.minY / room)))
  }

  /// Any touch on a bar: the order stays until the taps have been quiet a moment.
  func tapped(_ key: UUID) {
    tapQuiet = Date.now + Self.tapQuietSeconds
  }

  /// A tap ignored: the bars just changed place, and another person stood under the finger before.
  func tapLocked(_ friend: Friend) -> Bool {
    let bar = bars.of(friend)
    defer { bar.finger = nil }
    return tapPlaces.locked(friend.key.uuidString, y: bar.finger.map(Double.init), now: .now)
  }

  func orderHeld(_ now: Date) -> Bool {
    // Taps going on hold it however long they last; the cap only frees a finger that seems stuck.
    if now < tapQuiet { return true }
    if let since = heldSince, now.timeIntervalSince(since) >= Self.heldOrderCap { return false }
    return !fingersDown.isEmpty
  }

  /// The held order always goes in the end: once the taps are quiet (or the cap is reached).
  func scheduleHeldFlush() {
    guard heldFlush == nil else { return }
    heldFlush = Task { @MainActor in
      defer { heldFlush = nil }
      while heldOrder != nil, !Task.isCancelled {
        let wait = max(0.05, min(tapQuiet.timeIntervalSinceNow, Self.heldOrderCap))
        try? await Task.sleep(for: .seconds(wait))
        if orderHeld(.now) { continue }
        releaseHold()
      }
    }
  }

  /// The taps are over: the bars take the held order in one move.
  func releaseHold() {
    let order = heldOrder
    var instant = Transaction(); instant.disablesAnimations = true
    withTransaction(instant) {
      if let order, Set(order) == Set(listOrder) { applyOrder(order, anchor: lockedRow, promote: true) }
    }
    heldOrder = nil
    heldSince = nil
  }

  func tickClocks() {
    guard let deadline = listDeadline, listNow >= deadline else { return }
    withAnimation(.easeOut(duration: 0.15)) { publish(listModel.tick(now: listNow)) }
  }

  func pressed(_ key: UUID, _ down: Bool) {
    if down { fingersDown.insert(key) } else { fingersDown.remove(key) }
    tapped(key)
    publish(listModel.press(now: listNow, id: key.uuidString, down: down))
  }

  func flushRise() {
    publish(listModel.flight(now: listNow, active: !bars.awaitingThumbnail.isEmpty))
  }
}
