import AVFoundation
import ImageIO
import SwiftUI
import UIKit
import UserNotifications
import YoCore

extension FriendList {
  /// Each bar's render slot and what it is sending.
  @MainActor @Observable final class Bars {
    /// Read only by its own bar (`LiveBar`), so a tap redraws that bar alone.
    @MainActor @Observable final class Bar {
      var hasNotice = false
      var modelTitle = ""
      var modelCount = 1
      var modelMarkCount = 0
      var modelMediaSign = ""
      var modelPaused = false
      /// Something to it did not go: a tap retries it (the core's `ListRow.unsent`).
      var modelUnsent = false
      /// Something to it was never delivered: a tap asks what to do (the core's `ListRow.undelivered`).
      var modelUndelivered = false
      /// What the bar's one line tells (the core's): the title, or the Yos that came after it.
      var modelLine: ListLine = .title
      /// Photos and videos on their way out; the ring at the bar's left undoes them.
      var outgoing: [Outgoing] = []
      /// Picked in the library and tapped, but not here yet; they join `outgoing` as they arrive.
      var coming: [Coming] = []
      /// Nil while captures join; the full undo interval starts after their flights settle.
      var countdownStarted: Date?
      /// The already-counted batch, visible after undo ends until its sends finish.
      var sendingBatch: (id: UUID, count: Int, items: [Outgoing])?
      /// The photos a "Sent Yo" confirms: they stay beside it and go when its words go.
      var sentStack: [Outgoing] = []
      /// The undo time: `sendDelay`, or the friend's "Undo Before Sending".
      var seconds = FriendList.sendDelay
      /// A video being held on this bar: the stack's countdown waits for it, so the video joins the same stack.
      var recording = false
      /// Where the bar stands in the list's viewport (its frame there, and the viewport's height): a reorder keeps a
      /// touched bar at this place. Not observed: it changes with every scrolled frame.
      @ObservationIgnored var place: Place?
      /// Where on the screen the finger came down on this bar, until its tap was looked at (`tapLocked`).
      @ObservationIgnored var finger: CGFloat?
    }

    struct Coming: Identifiable {
      let id: UUID
      let pick: Pick
    }

    struct Place: Equatable {
      let frame: CGRect
      let viewport: CGFloat
      /// Its upper edge on the screen, as a finger is measured.
      let top: CGFloat
    }

    @ObservationIgnored var each: [UUID: Bar] = [:]
    func of(_ friend: Friend) -> Bar {
      if let bar = each[friend.key] { return bar }
      let bar = Bar()
      each[friend.key] = bar
      return bar
    }
    @ObservationIgnored var preparing: [UUID: Task<Prepared?, Never>] = [:]
    /// Each new photo starts a new round; the stack goes when the newest round's time is over.
    @ObservationIgnored var stackRounds: [UUID: UUID] = [:]
    /// Per friend, the last stack going out: the next waits for it, so they go in the order taken.
    @ObservationIgnored var releasing: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored var awaitingThumbnail: Set<UUID> = []
    /// The bars whose group was left: a stack of theirs going out stops (a bar's key never comes again).
    @ObservationIgnored private(set) var left: Set<UUID> = []

    /// What is under a bar's undo ring stays here. Only capture and export to cancel: no outbox entry or media key
    /// exists during undo.
    func undo(_ friend: Friend) {
      let bar = of(friend)
      for one in bar.outgoing { cancel(one) }
      callOff(bar)
      stackRounds[friend.key] = nil
      bar.sendingBatch = nil
      bar.outgoing = []
      bar.countdownStarted = nil
    }

    /// Its group was left: nothing more goes to it, neither from under the ring nor what the ring let go already.
    func leave(_ friend: Friend) {
      left.insert(friend.key)
      for one in of(friend).sendingBatch?.items ?? [] { cancel(one) }
      undo(friend)
    }

    /// One that nobody else waits for and the camera no longer shows is let go with it.
    private func callOff(_ bar: Bar) {
      let gone = bar.coming
      bar.coming = []
      for one in gone {
        PickWaits.end(one.id)
        one.pick.wanted -= 1
      }
    }

    private func cancel(_ one: Outgoing) {
      awaitingThumbnail.remove(one.id)
      preparing.removeValue(forKey: one.id)?.cancel()
      Makings.shared.strike([one.id])
    }
  }

  struct Outgoing: Equatable, Identifiable {
    let id = UUID()
    let started = Date.now
    /// What the bar says meanwhile ("Sent 📷!").
    let text: String
    var thumbnail: UIImage?
    let origin: CGPoint?
  }

  func send(to friend: Friend, origin: CGPoint?) {
    // The bars just changed place: a tap that meets another person than stood there goes nowhere.
    guard !tapLocked(friend) else { return }
    tapped(friend.key)
    // A request asks first (spec 3.3): a tap on its bar is the yes.
    if friend.request { chooseRequest(friend, yes: true); return }
    // "Not Sent · Tap to Retry": the tap sends what waits for it again, not one more.
    if bars.of(friend).modelUnsent, !cameraOn || picked.isEmpty, swiped == nil {
      retryUnsent(friend)
      return
    }
    // "Not Delivered": it asks, also for the second of two quick taps; nothing goes by itself.
    if bars.of(friend).modelUndelivered, !cameraOn, swiped == nil {
      Haptic.tap()
      undelivered = Undelivered(friend: friend)
      return
    }

    // Firing back into a group: its senders' lines stay longer, so the bar does not shrink under the finger.
    if friend.group != nil { publish(listModel.keepAlive(now: listNow, id: friend.key.uuidString)) }
    hintEpoch += 1
    if cameraOn { hintNeeded = false }
    Perf.mark("tap.action")
    Perf.mark("thumb.tap")
    defer { PerfProbe.frame("tap") }
    // A tap while a bar is swiped open only closes it, as in Mail.
    guard swiped == nil else { return withAnimation(.snappy) { swiped = nil } }
    // Here, as the finger lifts, not after the list has drawn the change.
    if cameraOn && picked.isEmpty { Haptic.shutter() } else { Haptic.tap() }
    if !cameraOn { Haptic.sendClick() }
    let library = cameraOn ? picked : []
    // "Undo Before Sending" (Per Contact): the Yo waits under the ring as a photo does; a tap on it keeps it here.
    if !cameraOn && library.isEmpty, let own = friends.all.first(where: { $0.key == friend.key }), own.undoFirst {
      let (inbox, accounts, friends) = (inbox, accounts, friends)
      run(friend, BarSendText.sentYo, seconds: own.undoSeconds) { _, _ in
        Prepared(
          send: {
            // One that waits (a request past its bucket: until its time or their yes) says so, never "Sent".
            guard let problem = await inbox.send(to: friend, accounts: accounts, friends: friends) else { return .sent }
            if problem == Inbox.groupEmpty { emptyGroup.found(friend) }
            return problem == BarSendText.notSent ? .not : .says(problem)
          })
      }
      return
    }
    guard cameraOn || !library.isEmpty else {
      Task { await sendYo(to: friend) }
      return
    }
    let client = accounts.client  // a photo waiting its undo time never goes from the next account
    let at = Date.now
    if !library.isEmpty {
      // What is here goes now, in order; what still comes goes as it arrives, and holds nothing up.
      for item in library {
        if item.step == .ready { sendPicked(item, to: friend, from: client, at: at, origin: origin) }
        else { sendOnceHere(item, to: friend, from: client, at: at) }
      }
    } else {
      run(friend, BarSendText.sentPhoto, origin: origin, placeholder: camera.previewThumbnail()) { id, thumbnail in
        guard let taken = await camera.photo() else {
          // Not taken (the camera stopped, or failed): told, never dropped without a word (#16).
          if !Task.isCancelled { Problems.shared.say(PhotoEncoding.unsentText(unsentPhotos.add(at: Date.now.timeIntervalSince1970))) }
          return nil
        }
        guard !Task.isCancelled else { return nil }
        Perf.mark("thumb.capture.done")
        async let noted: Void = note(id, .data(taken), .photo, to: friend, from: client, at: at)
        if let image = await Self.outgoingThumbnail(taken) { thumbnail(image) }
        await noted
        guard !Task.isCancelled, let file = await Task.detached(operation: { MediaFile.photo(taken) }).value,
          !Task.isCancelled else { return nil }
        return await stage(file, id: id, to: friend, from: client, at: at)
      }
    }
  }

  /// Written down before it is made into what goes (`Makings`): from here on it goes, whatever becomes of this Yo.
  private func note(
    _ id: UUID, _ source: Makings.Source, _ kind: MediaFile.Kind, to friend: Friend, from client: YoClient?, at: Date,
    share: String? = nil
  ) async {
    // Tapped before the core was open (`stage` waits for it): from its account, as the outbox names it.
    guard !Task.isCancelled, let owner = client.map({ $0.userId() }) ?? accounts.account.map({ $0.userID.map { String(format: "%02x", $0) }.joined() }) else {
      if case .file(let url) = source { try? FileManager.default.removeItem(at: url) }
      return
    }
    await Makings.shared.begin(id, owner: owner, to: friend.target, kind: kind, source: source, created: at, share: share)
  }

  private func sendPicked(_ item: Pick, to friend: Friend, from client: YoClient?, at: Date, origin: CGPoint?) {
    guard let made = item.file else { return }
    run(friend, item.isVideo ? BarSendText.sentVideo : BarSendText.sentPhoto, origin: origin) { id, thumbnail in
      if let image = item.thumbnail { thumbnail(image) }
      if let original = item.original?.link() {
        await note(id, .file(original), item.isVideo ? .video : .photo, to: friend, from: client, at: at, share: item.id.uuidString)
      }
      // Made while it was shown: ready by now, or awaited here, under the undo ring.
      let file = await made.value
      guard !Task.isCancelled else { return nil }
      guard let file else {
        // Could not be made, twice (recorded): told, never dropped without a word (#16).
        if !item.isVideo { Problems.shared.say(PhotoEncoding.unsentText(unsentPhotos.add(at: Date.now.timeIntervalSince1970))) }
        return nil
      }
      return await stage(file, id: id, to: friend, from: client, at: at, share: item.id.uuidString)
    }
  }

  /// Tapped before Photos delivered it: the bar shows it coming, a tap on that calls it off, and here it goes as any
  /// other, with its undo time. The camera may close and Yo be left meanwhile.
  private func sendOnceHere(_ item: Pick, to friend: Friend, from client: YoClient?, at: Date) {
    let bar = bars.of(friend)
    if item.step == .failed { item.again() }
    // Waits there already: a second tap is not a second one.
    guard !bar.coming.contains(where: { $0.pick === item }) else { return }
    let id = UUID()
    item.wanted += 1
    PickWaits.begin(id, video: item.isVideo)
    bar.coming.append(.init(id: id, pick: item))
    Task {
      let end = await item.ended()
      // Called off, or its group left.
      guard let place = bar.coming.firstIndex(where: { $0.id == id }) else { return }
      bar.coming.remove(at: place)
      PickWaits.end(id)
      defer { item.wanted -= 1 }
      switch end {
      case .ready: sendPicked(item, to: friend, from: client, at: at, origin: nil)
      case .failed:
        let words = "\(PickWords.notLoaded(videos: [item.isVideo])) · Try Again"
        Problems.shared.say(words, stays: true) {
          Problems.shared.unsay(words)
          sendOnceHere(item, to: friend, from: client, at: at)
        }
        showSent(to: friend, BarSendText.notSent)
      case .dropped, .coming: break
      }
    }
  }

  /// What did not go to `friend` goes again now: photos and videos in line, and Yos kept in the inbox.
  func retryUnsent(_ friend: Friend) {
    Haptic.tap()
    outbox.retryNow(to: friend.target)
    if inbox.unsentBars.contains(friend.key) { inbox.resume(accounts: accounts, friends: friends) }
    Problems.shared.resolve(.notSent)
  }

  /// A bar that said "Not Delivered" and was tapped.
  struct Undelivered: Equatable {
    let friend: Friend
    let came = Date.now
    var words: ProductUndelivered { productUndelivered(name: listBarTitle(name: friend.name, group: false, bot: friend.bot)) }
    /// A quick second tap was meant for the bar: just after the question came its buttons send nothing.
    var tooSoon: Bool { Date.now.timeIntervalSince(came) * 1000 < Double(productQuestionGuardMs()) }
  }

  func sendAgain(_ asked: Undelivered, asRequest: Bool) {
    guard !asked.tooSoon else { return }
    Haptic.sendClick()
    let friend = asked.friend
    Task {
      let said = await inbox.sendAgain(friend, asRequest: asRequest, accounts: accounts, friends: friends)
      if let said { showSent(to: friend, said, thenOnTop: said == BarSendText.sentYo) }
    }
  }

  /// The bars of what nobody got say so until the person decided.
  func syncUndelivered() {
    let now = Set(
      friends.all.filter { bar in !bar.blocked && bar.user.map(inbox.undelivered.users.contains) == true }.map(\.key.uuidString))
    let before = listMedia.undelivered
    guard now != before else { return }
    listMedia.undelivered = now
    for id in now.subtracting(before) { publish(listModel.undelivered(now: listNow, id: id, on: true)) }
    for id in before.subtracting(now) { publish(listModel.undelivered(now: listNow, id: id, on: false)) }
  }

  /// The bars of what waits after a failed try (photos, videos, Yos) say so until it went; one that went later
  /// tells it.
  func syncUnsent() {
    var now: Set<String> = []
    for friend in friends.all {
      if outbox.unsentTo.contains(friend.target) || inbox.unsentBars.contains(friend.key) {
        now.insert(friend.key.uuidString)
      }
    }
    let before = listMedia.unsent
    guard now != before else { return }
    listMedia.unsent = now
    for id in now.subtracting(before) { publish(listModel.unsent(now: listNow, id: id, on: true)) }
    for id in before.subtracting(now) { publish(listModel.unsent(now: listNow, id: id, on: false)) }
    if now.isEmpty { Problems.shared.resolve(.notSent) }
  }

  /// The Yo a person's add sends (a contact typed in, a request accepted, a group made): "Sent Yo" where the bar
  /// stands, then it rises (`yo_ui::list`); if it does not go, the bar says why instead and stays.
  func yoNow(_ bar: Friend) async {
    syncListFriends()  // the list model has the bar before its Yo is told
    await sendYo(to: bar)
  }

  /// "Sent Yo" once the hub has it, never before; "Sending" where that takes a moment.
  private func sendYo(to friend: Friend) async {
    let slow = Task {
      guard (try? await Task.sleep(for: .milliseconds(500))) != nil, !bars.of(friend).hasNotice else { return }
      showSent(to: friend, BarSendText.sending)
    }
    let problem = await inbox.send(to: friend, accounts: accounts, friends: friends)
    slow.cancel()
    if problem == Inbox.groupEmpty { emptyGroup.found(friend) }
    showSent(to: friend, problem ?? BarSendText.sentYo, thenOnTop: problem == nil)
    if problem == nil { await sentYo() }
  }

  /// The first Yo ever sent from this phone: what the friend gets, and how to get a Yo back with notifications off.
  func sentYo() async {
    guard !UserDefaults.standard.bool(forKey: Self.firstYoKey) else { return }
    UserDefaults.standard.set(true, forKey: Self.firstYoKey)
    let status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
    try? await Task.sleep(for: .seconds(1))
    firstYo =
      switch status {
      case .authorized, .provisional, .ephemeral: .allowed
      case .notDetermined: .notAsked
      default: .denied
      }
  }

  func turnOnNotifications(_ notifications: Notifications) async {
    if notifications == .notAsked {
      await inbox.askForNotifications()
    } else if let url = URL(string: UIApplication.openNotificationSettingsURLString) {
      await UIApplication.shared.open(url)
    }
  }

  /// Only the prepared bytes during undo; sealing, disk storage and upload begin after it.
  func stage(
    _ file: MediaFile, id: UUID, to friend: Friend, from client: YoClient?, at: Date, share: String? = nil
  ) async -> Prepared? {
    guard !Task.isCancelled else { return nil }
    // Taken right after a cold start: it waits a moment for the core of the same account, it is not lost.
    var client = client
    if client == nil, let account = accounts.account?.userID {
      let soon = await accounts.clientSoon(seconds: 5) { accounts.account?.userID == account }
      if accounts.account?.userID == account { client = soon }
    }
    guard let client, client === accounts.client else { return nil }
    let outbox = outbox
    return Prepared(
      send: {
        guard client === accounts.client else { return .not }
        let end = await outbox.sendOnce(file, to: friend.target, from: client, accounts: accounts, id: id, at: at, share: share)
        if end == .sent { Stats.sentYo(to: friend.name) }
        return end
      })
  }

  func recordingChanged(_ friend: Friend?) {
    if let previous = recordingFor { bars.of(previous).recording = false }
    // A new video zooms from where the camera is; the end of one goes back there.
    if let start = recordZoomStart {
      recordZoomStart = nil
      if zoom != start { zoom = start }
    }
    recordZoomStart = friend == nil ? nil : zoom
    recordZoomTicked = false
    if let friend {
      let bar = bars.of(friend)
      bar.recording = true
      if !bar.outgoing.isEmpty { bar.countdownStarted = nil }  // the ring waits with the stack
    }
    recordingFor = friend
    publish(listModel.recording(now: listNow, id: friend?.key.uuidString))
  }

  /// The filming finger at `y`, drawn out of its `bar` (down or up): the camera zooms in, as far as `productRecordZoom`
  /// says; back on the bar, out again. A light tick as it starts.
  func recordZoom(_ friend: Friend, y: CGFloat, bar: CGRect, height: CGFloat) {
    guard recordingFor?.key == friend.key, let start = recordZoomStart else { return }
    let next = productRecordZoom(
      fingerY: Double(y), barTop: Double(bar.minY), barBottom: Double(bar.maxY), height: Double(height), start: start,
      cameraMost: zoomMost)
    if next > start + 0.01, !recordZoomTicked {
      recordZoomTicked = true
      Haptic.tap(.light)
    }
    if abs(next - zoom) > 0.001 { zoom = next }
  }

  func hold(_ friend: Friend, _ holding: Bool, origin: CGPoint?) {
    if holding { guard !tapLocked(friend) else { return } }
    tapped(friend.key)
    hintEpoch += 1
    if cameraOn { hintNeeded = false }
    if holding {
      guard recordingFor == nil else { return }  // one video at a time: a second finger records nothing
      recordingChanged(friend)
      camera.startVideo()
      Task { zoomMost = await camera.zoomMost() }  // the camera's own, as it is now
      // At the longest length the video goes as if the finger had lifted; the later lift finds no recording.
      let round = UUID()
      recordingRound = round
      Task {
        try? await Task.sleep(for: .seconds(MediaFile.longestVideo))
        guard recordingRound == round, let current = recordingFor, current.key == friend.key else { return }
        hold(current, false, origin: nil)
      }
    } else if recordingFor == friend {
      recordingChanged(nil)
      Haptic.tap()
      let client = accounts.client
      let at = Date.now
      run(friend, BarSendText.sentVideo, origin: origin, placeholder: camera.previewThumbnail()) { id, thumbnail in
        let recording: URL
        switch await camera.stopVideo() {
        case .file(let file): recording = file
        // Held too briefly, or cut off before the first frame: no video, and nothing failed ("Canceled").
        case .empty: return .nothing
        case .failed: return nil
        }
        Perf.mark("thumb.capture.done")
        guard !Task.isCancelled else {
          try? FileManager.default.removeItem(at: recording)
          return nil
        }
        // The recording is the note's from here on: it stays until the outbox has the video, or it is undone.
        let work = TemporaryFile(recording).link()
        async let noted: Void = note(id, .file(recording), .video, to: friend, from: client, at: at)
        if let image = await Self.outgoingVideoThumbnail(work ?? recording) { thumbnail(image) }
        await noted
        guard !Task.isCancelled, let work, let file = await MediaFile.video(work), !Task.isCancelled else {
          if let work { try? FileManager.default.removeItem(at: work) }
          return nil
        }
        return await stage(file, id: id, to: friend, from: client, at: at)
      }
    }
  }

  /// A photo or video joins the friend's stack, which goes `seconds` after the newest settled (each one restarts the
  /// time), in order; `prepare` takes the photo or ends the video meanwhile. A tap on the ring keeps the whole stack.
  func run(
    _ friend: Friend, _ text: String, seconds: Double = FriendList.sendDelay, origin: CGPoint? = nil, placeholder: UIImage? = nil,
    prepare: @escaping @MainActor (UUID, @MainActor (UIImage) -> Void) async -> Prepared?
  ) {
    let bars = bars  // the object itself into the task, not this view's copy
    let one = Outgoing(text: text, thumbnail: placeholder, origin: origin)
    let bar = bars.of(friend)
    bar.seconds = seconds
    bar.outgoing.append(one)
    bar.countdownStarted = nil
    bar.sendingBatch = (bar.outgoing.first!.id, bar.outgoing.count, bar.outgoing)
    let snapshot = listModel.sendStarted(now: listNow, id: friend.key.uuidString,
      kind: productMediaKind(label: text),
      undoMs: UInt64(seconds * 1000))
    publish(snapshot)
    bars.awaitingThumbnail.insert(one.id)
    flushRise()
    bars.preparing[one.id] = Task {
      defer {
        if !bar.outgoing.contains(where: { $0.id == one.id && $0.thumbnail != nil }) {
          bars.awaitingThumbnail.remove(one.id)
          Task { await Task.yield(); flushRise() }
        }
      }
      return await prepare(one.id) { image in
        Perf.mark("thumb.thumbnail.ready")
        // Capture may finish after the undo queue has moved into sending.
        if let index = bar.sendingBatch?.items.firstIndex(where: { $0.id == one.id }) {
          bar.sendingBatch?.items[index].thumbnail = image
        }
        guard let index = bar.outgoing.firstIndex(where: { $0.id == one.id }) else { return }
        // Superseded thumbnails no longer have a view to report their fly-in.
        for previous in bar.outgoing.prefix(index) {
          bars.awaitingThumbnail.remove(previous.id)
        }
        bar.outgoing[index].thumbnail = image
        if bar.outgoing.dropFirst(index + 1).contains(where: { $0.thumbnail != nil }) {
          bars.awaitingThumbnail.remove(one.id)
          Task { await Task.yield(); flushRise() }
        }
      }
    }
    let key = friend.key
    let round = UUID()
    bars.stackRounds[key] = round
    Task { await SendTime.shared.during {  // also while the ring runs: leaving Yo is no undo
      // Capture and fly-in belong to this batch, even if the core's deadline expires meanwhile.
      while bar.outgoing.contains(where: { bars.awaitingThumbnail.contains($0.id) }) {
        try? await Task.sleep(for: .milliseconds(20))
        guard bars.stackRounds[key] == round else { return }
      }
      guard bars.stackRounds[key] == round else { return }
      // A video held on this bar pauses the countdown and joins this stack; a canceled hold gives the full time back.
      while true {
        if bar.recording {
          if bar.countdownStarted != nil { bar.countdownStarted = nil }
        } else if let started = bar.countdownStarted {
          if Date.now.timeIntervalSince(started) >= seconds { break }
        } else {
          bar.countdownStarted = .now
        }
        try? await Task.sleep(for: .milliseconds(50))
        guard bars.stackRounds[key] == round, !bar.outgoing.isEmpty else { return }  // another came, or undone
      }
      guard bars.stackRounds[key] == round, !bar.outgoing.isEmpty else { return }  // another came, or undone
      let stack = bar.outgoing
      let batchID = bar.sendingBatch?.id
      bars.stackRounds[key] = nil
      bar.outgoing = []
      bar.countdownStarted = nil
      publish(listModel.tick(now: listNow))
      for one in stack { bars.awaitingThumbnail.remove(one.id) }
      flushRise()
      let before = bars.releasing[key]
      let releasing = Task {
        await before?.value
        var failed = false
        var says: String?
        var went: [Outgoing] = []
        for one in stack {
          let prepared = await bars.preparing.removeValue(forKey: one.id)?.value
          if bars.left.contains(key) { return }
          // Made again later, from its note: it waits.
          @MainActor func fails() {
            if Makings.shared.failed(one.id, front: UIApplication.shared.applicationState != .background) {
              says = productText(text: .waitingToSend, lang: .english)
            } else {
              failed = true
            }
          }
          guard let prepared else {
            fails()
            continue
          }
          if prepared.nothing { continue }
          switch await prepared.send() {
          case .sent:
            went.append(one)
            // "Sending 3× Yo!" counts down as they go; its end says how many went.
            if bar.sendingBatch?.id == batchID, bar.sendingBatch!.count > 1 {
              bar.sendingBatch!.count -= 1
              publish(listModel.tick(now: listNow))
            }
          case .says(let words): says = words
          case .not: fails()
          }
        }
        // Asked while the bar still says "Sending": it goes from there to its end, never by way of "Sent".
        let waits = !failed && says == nil && !went.isEmpty ? await waitsToSend(friend) : false
        if bars.left.contains(key) { return }  // no bar to tell it on
        // Starts already counted every item: finish the batch once, without replaying those counts.
        if bar.sendingBatch?.id == batchID {
          bar.sentStack = failed || waits ? [] : Recorded.sent(bar.sendingBatch?.items ?? [], went: went)
          bar.sendingBatch = nil
        }
        // Only videos with no data: nothing went and nothing failed, as an undo.
        if !failed, says == nil, went.isEmpty {
          bar.sentStack = []
          showSent(to: friend, BarSendText.canceled)
          return
        }
        // The hub does not have it yet: it waits by itself, and the bar says so, as for a Yo sent at once.
        if waits {
          showSent(to: friend, Inbox.requestWaiting)
          return
        }
        // To a group nobody else is in: the bar says so, the list asks to delete it (`MediaOutbox.groupEmpty`).
        if failed, emptyGroup.asked?.key == friend.key { return showSent(to: friend, Inbox.groupEmpty) }
        // It waits, for their new key or their update: the bar says for what, no banner (nothing failed).
        if !failed, let says { return showSent(to: friend, says) }
        showSent(to: friend, failed ? BarSendText.notSent : (went.last?.text ?? BarSendText.notSent), thenOnTop: !failed)
      }
      bars.releasing[key] = releasing
      await releasing.value
      if bars.releasing[key] == releasing { bars.releasing[key] = nil }
    } }
  }

  /// One persistent worker: its first job exercises the exact JPEG/ImageIO path before capture.
  nonisolated static let outgoingThumbnailQueue: DispatchQueue = {
    let queue = DispatchQueue(label: "yo.outgoing-thumbnail", qos: .userInitiated)
    queue.async {
      guard let context = CGContext(data: nil, width: 2, height: 2, bitsPerComponent: 8,
        bytesPerRow: 8, space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
        let pixels = context.makeImage(), let data = UIImage(cgImage: pixels).jpegData(compressionQuality: 0.8)
      else { return }
      _ = decodeOutgoingThumbnail(data)
    }
    return queue
  }()

  nonisolated static func outgoingThumbnail(_ data: Data) async -> UIImage? {
    await withCheckedContinuation { continuation in
      outgoingThumbnailQueue.async {
        continuation.resume(returning: decodeOutgoingThumbnail(data))
      }
    }
  }

  nonisolated static func decodeOutgoingThumbnail(_ data: Data) -> UIImage? {
    guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
    let options: [CFString: Any] = [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceThumbnailMaxPixelSize: 360,
      kCGImageSourceShouldCacheImmediately: true,
    ]
    return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary).map { UIImage(cgImage: $0) }
  }

  /// The first frame, read while the undo time runs, upright as `MediaFile.video` stands it.
  nonisolated static func outgoingVideoThumbnail(_ url: URL) async -> UIImage? {
    await Task.detached(priority: .userInitiated) { () async -> UIImage? in
      do {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 360, height: 360)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let frame = try await generator.image(at: .zero)
        return UIImage(cgImage: frame.image)
      } catch {
        return nil
      }
    }.value
  }

  /// Prepared bytes, without an outbox entry or media key yet; `send` makes the attempt.
  struct Prepared {
    let send: @MainActor () async -> SendEnd
    /// Nothing to send (a video with no data): neither sent nor failed.
    var nothing = false

    static let nothing = Prepared(send: { .sent }, nothing: true)
  }

  func cancelSending(_ friend: Friend) {
    bars.undo(friend)
    showSent(to: friend, BarSendText.canceled)
  }

  /// Whether what was sent to `friend` is still in the outbox, by the core's word (`else`: no client to ask, so nobody
  /// knows); what waits is sent again as a Yo's, one group member's too though another's went.
  func waitsToSend(_ friend: Friend, else unknown: Bool = true) async -> Bool {
    guard let client = await accounts.clientSoon(seconds: 5) else { return unknown }
    let target = sendTarget(to: friend.target)
    guard let (waits, waiting, unheld) = try? await Hub.run({
      (client.sendWaits(target: target) != nil, client.waiting(), client.waitingUnheld())
    }) else { return unknown }
    if client === accounts.client {
      inbox.noteWaiting(waiting, unheld: unheld, accounts: accounts, friends: friends)
    }
    return waits
  }

  /// Something that went from elsewhere or later: "Sent", unless it only reached the outbox.
  func showGone(to friend: Friend, _ text: String, waits: Bool = true) async {
    showSent(to: friend, await waitsToSend(friend, else: waits) ? Inbox.requestWaiting : text, thenOnTop: true)
  }

  /// Yos sent from outside the list (IntentSent), oldest first: the newest ends on top.
  func takeIntentSent() {
    guard scenePhase == .active else { return }
    var gone: [(Friend, waits: Bool)] = []
    for sent in IntentSent.take() {
      let skeleton = Username.skeleton(sent.to)
      let bar = friends.all.first { $0.target == sent.to }
        ?? friends.all.first { $0.group == nil && $0.user == nil && Username.skeleton($0.name) == skeleton }
      guard let bar, !bar.blocked else { continue }
      // Its last Yo is when the extension sent it, not when the list heard of it; on top only if that was today.
      Stats.sent(to: bar.name, at: sent.at)
      if let user = bar.user, let began = sent.began { inbox.sentElsewhere(to: user, from: began, accounts: accounts) }
      guard sent.at > .now - IntentSent.kept else { continue }
      gone.append((bar, sent.waits == true))
    }
    let bars = gone
    if !bars.isEmpty { Task { for (bar, waits) in bars { await showGone(to: bar, BarSendText.sentYo, waits: waits) } } }
  }

  func showSent(to friend: Friend, _ text: String, thenOnTop: Bool = false) {
    // Never silent: the banner says why (a problem told already, such as "No Connection", stays).
    if text == BarSendText.notSent, Problems.shared.text == nil {
      Problems.shared.report(.notSent, retry: { retryUnsent(friend) })
    }
    let id = friend.key.uuidString
    let snapshot: ListSnapshot
    switch text {
    case BarSendText.canceled: snapshot = listModel.sendUndone(now: listNow, id: id)
    case BarSendText.notSent: snapshot = listModel.sendFailed(now: listNow, id: id, text: text)
    case BarSendText.sentYo where thenOnTop: snapshot = listModel.sendFinished(now: listNow, id: id, kind: .yo)
    case BarSendText.sentPhoto where thenOnTop: snapshot = listModel.sendFinished(now: listNow, id: id, kind: .photo)
    case BarSendText.sentVideo where thenOnTop: snapshot = listModel.sendFinished(now: listNow, id: id, kind: .video)
    default: snapshot = listModel.notice(now: listNow, id: id, text: text, rise: thenOnTop)
    }
    withAnimation(.snappy(duration: 0.2)) { publish(snapshot) }
  }

  /// A finger on a bar's media sign plays them, oldest first: held, letting go closes them; a short tap lets them run.
  func see(_ friend: Friend, _ touch: ThumbnailTouch) {
    if case let .moved(point, barBottom) = touch {  // the viewer alone follows it: not a tap on the list
      heldFinger.barBottom = barBottom
      heldFinger.point = point
      return
    }
    tapped(friend.key)
    switch touch {
    case .down:
      shown = []
      heldFinger.point = nil
      // Only what is downloaded, written whole and checked (ReceivedMedia): one still loading stays on its bar, and
      // the viewer never waits for a file or takes one in while open. A group's as "LEO in FAMILY".
      let ready = (inbox.media(for: friend) ?? []).filter { $0.pending == nil }
      guard !ready.isEmpty else { return }
      viewing = ready.map {
        let user = Inbox.sender(of: $0)
        let name = user.flatMap { u in inbox.memberNames[u] ?? friends.all.first { $0.user == u }?.name }
        let from = friend.group == nil ? friend.name : "\(name ?? productText(text: .someone, lang: .english)) in \(friend.name)"
        return Arrival(id: $0.id, from: from, photo: $0.photo, video: $0.video, file: $0.file)
      }
    case .tapped:
      heldFinger.point = nil
    case .released:
      closeViewer()
    case .moved:
      break
    }
  }

  func closeViewer() {
    heldFinger.point = nil
    viewing = nil
    inbox.seen(shown)
    shown = []
    syncListMedia()
  }
}
