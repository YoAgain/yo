// The share sheet: tap bars to send the same media to several friends, then Done. Each tap counts at once; it sends with
// the app's own state (SharedState) one friend, one item after the other (an extension has about 120 MB). Each lies in
// the group's outbox for the app from the tap on (ShareNote): what cannot go now, cannot be made small for lack of
// memory, or is cut off, the app sends. A video over the limit goes through VideoTrimmer first; closed before that came
// up, the app asks instead (ShareInbox).
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import YoCore
import os

@objc(YoShareViewController)
final class ShareViewController: UIViewController {
  private var trim: VideoTrim?
  private var appeared = false
  private var presentingTrim = false
  private lazy var model = ShareModel(showTrim: { [weak self] in
    self?.showTrim($0)
  }, done: { [weak self] in
    self?.trim?.finish(.cancelled)
    self?.extensionContext?.completeRequest(returningItems: nil)
  })

  override func viewDidAppear(_ animated: Bool) {
    super.viewDidAppear(animated)
    appeared = true
    presentTrimIfReady()
  }

  override func viewDidDisappear(_ animated: Bool) {
    super.viewDidDisappear(animated)
    appeared = false
    if !presentingTrim { model.cancel() }
  }

  private func showTrim(_ trim: VideoTrim?) {
    self.trim = trim
    if trim == nil, presentingTrim {
      dismiss(animated: true) { self.presentingTrim = false }
    } else {
      presentTrimIfReady()
    }
  }

  private func presentTrimIfReady() {
    guard appeared, !presentingTrim, let trim else { return }
    presentingTrim = true
    let controller = UIHostingController(rootView: VideoTrimmer(trim: trim))
    controller.modalPresentationStyle = .fullScreen
    controller.overrideUserInterfaceStyle = .dark
    present(controller, animated: true)
  }

  @objc private func hostInactive() { model.inactive() }
  @objc private func hostActive() { model.active() }
  @objc private func hostInBackground() { model.cancel() }

  override func viewDidLoad() {
    super.viewDidLoad()
    overrideUserInterfaceStyle = .dark
    for (name, told) in [
      (Notification.Name.NSExtensionHostWillResignActive, #selector(hostInactive)),
      (.NSExtensionHostDidBecomeActive, #selector(hostActive)),
      (.NSExtensionHostDidEnterBackground, #selector(hostInBackground)),
    ] {
      NotificationCenter.default.addObserver(self, selector: told, name: name, object: nil)
    }
    let host = UIHostingController(rootView: ShareView(model: model))
    addChild(host)
    host.view.frame = view.bounds
    host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    view.addSubview(host.view)
    host.didMove(toParent: self)
    let providers = (extensionContext?.inputItems as? [NSExtensionItem] ?? []).flatMap { $0.attachments ?? [] }
    model.prepare(providers)
  }
}

@MainActor @Observable
final class ShareModel {
  enum Feedback: Equatable {
    /// `next`: tapped, and it goes once those tapped before it did.
    case next, sending, sent, queued, failed
    /// It waits, and for what (`ProductWait`).
    case waits(String)
  }

  /// `original`: no memory left here, or cut off; the app makes it. `cut`: its part was chosen here.
  enum Shared: Sendable {
    case ready(MediaFile)
    case original(URL, MediaFile.Kind, cut: Bool = false)
  }

  let list = ShareBridge.readList()
  let ready = ShareBridge.container != nil
  private(set) var feedback: [String: Feedback] = [:]
  /// Something tapped is on its way or in line.
  private(set) var sending = false
  private(set) var counts = (photos: 0, videos: 0)
  /// Over the limit and the trimmer could not cut it: nothing of this share goes.
  /// A video left out (too long and not cut, or one that cannot be opened): nothing of this share goes.
  private(set) var refused: VideoRefusal?
  /// What the other app has not handed over yet, how far it is; from iCloud Photos that can take long.
  private var coming: PickProgress?
  private var long = false
  /// Ends the wait for the one that is coming, to ask for it again.
  private var asking: Task<URL?, Never>?
  private var askAgain = false
  private struct Pick {
    let id = UUID()
    let provider: NSItemProvider
    let kind: MediaFile.Kind
  }
  private var picks: [Pick] = []
  /// What did not come at all: nothing says "Sent" then.
  private var missing: [Pick] = []
  private var files: Task<Void, Never>?
  /// What is ready, each from the moment it is; `whole`: nothing more comes.
  private var here: [(media: Shared, pick: UUID)] = []
  private var whole = false
  private var waiting: [CheckedContinuation<Void, Never>] = []
  private let rest = ShareRest(ShareBridge.container.map { .lost(in: $0) })
  /// iOS lets the process go on until this is signalled.
  private var held: DispatchSemaphore?
  private var originals: [URL] = []
  private var cancelled = false
  private let stop = Stop()
  /// With an item's place, what names it for every friend it goes to: uploaded once for all of them.
  private let sheet = UUID().uuidString
  private struct Tap {
    let friend: ShareBridge.Friend
    /// Each is in the group's outbox as soon as it is ready, for the app should this end; over once all of it is.
    let keeping: Task<[(item: Given, note: ShareNote)], Never>
  }
  /// The one being made small now, as it was shared: whoever is tapped has it in the group's outbox at once.
  private var making: (url: URL, kind: MediaFile.Kind, cut: Bool)?
  /// Those of it, by its place and the friend.
  private var early: [String: (share: ShareBridge.Share, note: ShareNote)] = [:]
  /// Who was tapped, in that order.
  private var taps: [Tap] = []
  /// Sends to them, one after the other.
  private var turns: Task<Void, Never>?
  private var trim: VideoTrim?
  /// Done was tapped while it sends: the sheet closes by itself.
  private var closing = false
  let lifetime = SharedAccess.Lifetime()
  private let showTrim: (VideoTrim?) -> Void
  private let done: () -> Void

  init(showTrim: @escaping (VideoTrim?) -> Void, done: @escaping () -> Void) {
    self.showTrim = showTrim
    self.done = done
  }

  var friends: [ShareBridge.Friend]? { list?.friends }

  var mark: String { productMediaSign(kind: counts.videos > 0 ? .video : .photo) }

  /// Made one after the other while a name is chosen; what has no `room` or fails goes to the app as shared.
  func prepare(_ providers: [NSItemProvider]) {
    Self.sweep()
    var picked: [Pick] = []
    let limits = productShareLimits()
    for provider in providers {
      if provider.hasItemConformingToTypeIdentifier(UTType.movie.identifier), counts.videos < Int(limits.videos) {
        counts.videos += 1
        picked.append(Pick(provider: provider, kind: .video))
      } else if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier), counts.photos < Int(limits.photos) {
        counts.photos += 1
        picked.append(Pick(provider: provider, kind: .photo))
      }
    }
    picks = picked
    files = Task { [picked] in
      var at = 0
      while at < picked.count, !Task.isCancelled {
        let pick = picked[at]
        let provider = pick.provider
        at += 1
        switch pick.kind {
        case .photo:
          if let url = await copyFile(provider, type: .image) {
            guard !Task.isCancelled, Self.room(for: .photo) else { came(.original(url, .photo), pick); continue }
            make(url, .photo)
            let file = await Task.detached(priority: .userInitiated) {
              // Mapped, not read in: a large original costs no memory of its own.
              (try? Data(contentsOf: url, options: .alwaysMapped)).flatMap(MediaFile.photo)
            }.value
            try? FileManager.default.removeItem(at: url)
            Self.measure("photo made")
            if let file { came(.ready(file), pick) } else { unmade(); missing.append(pick) }
          } else if Task.isCancelled {
            at -= 1  // asked for once more, with the rest
          } else {
            missing.append(pick)
          }
        case .video:
          guard var url = await copyFile(provider, type: .movie) else {
            if Task.isCancelled { at -= 1 } else { missing.append(pick) }
            continue
          }
          var chosen = false
          // In a task of its own: cut off halfway, a good video would look unreadable.
          let (seconds, pictures) = await Task.detached { [url] in
            (await MediaFile.length(of: url), await MediaFile.pictures(in: url))
          }.value
          // Nothing the app could make a video of either: said now, not "Will Send When Yo Opens". With the sheet gone
          // the app says it, and what else was tapped still goes.
          if let why = VideoRefusal.of(seconds: seconds, pictures: pictures), !cancelled {
            try? FileManager.default.removeItem(at: url)
            refused = why
            return dropAll()
          }
          // Trimmer closed: the share closes; it cannot cut: nothing of this share goes. Cut off, the app asks.
          if let seconds, !MediaFile.fits(seconds), !Task.isCancelled {
            closing = false  // it asks first
            var asked: VideoTrim?
            let result = await VideoTrim.run(url) {
              asked = $0 ?? asked
              trim = $0
              showTrim($0)
            }
            try? FileManager.default.removeItem(at: url)
            if case .cut(let cut) = result {
              (url, chosen) = (cut, true)
            } else if case .cancelled = result, asked?.refused == false, sending {
              // Ended with the cut open: never a part they did not choose; what else was tapped still goes.
              if cancelled { missing.append(pick) }
              continue
            } else {
              if case .failed(let why) = result { refused = why } else { cancel() }
              return dropAll()
            }
          }
          // MediaFile deletes what it reads: a clone, so the original stays for the app should it fail.
          let work = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).\(url.pathExtension)")
          guard !Task.isCancelled, Self.room(for: .video), (try? FileManager.default.copyItem(at: url, to: work)) != nil else {
            came(.original(url, .video, cut: chosen), pick)
            continue
          }
          // Cut off, it is not waited for: the original goes to the app.
          make(url, .video, cut: chosen)
          let (ends, end) = AsyncStream.makeStream(of: MediaFile?.self)
          let encoding = Task {
            end.yield(await MediaFile.video(work))
            end.finish()
          }
          end.onTermination = { _ in encoding.cancel() }
          var file: MediaFile?
          for await video in ends { file = video }
          Self.measure("video made")
          if let file {
            try? FileManager.default.removeItem(at: url)
            came(.ready(file), pick)
          } else {
            came(.original(url, .video, cut: chosen), pick)
          }
        }
      }
      // Cut off: with a name tapped the app gets the rest as shared, whatever of it comes within a moment.
      if Task.isCancelled, sending, at < picked.count {
        let rest = picked[at...]
        let files = await PickFetch.last(rest.map { Self.source($0.provider, $0.kind == .photo ? .image : .movie) })
        for (pick, url) in zip(rest, files) {
          if let url { came(.original(url, pick.kind), pick) } else { missing.append(pick) }
        }
      }
      if cancelled, !sending { removeOriginals() }
      // Tapped, and the sheet is gone: the app says it when it is open. Else the sheet did.
      for pick in missing {
        if cancelled, sending { self.rest.lost(pick.id, video: pick.kind == .video) } else { self.rest.forget(pick.id) }
      }
      ended()
    }
  }

  /// It is here and made small from now on.
  private func make(_ url: URL, _ kind: MediaFile.Kind, cut: Bool = false) {
    making = (url, kind, cut)
    for tap in taps { keepEarly(for: tap.friend) }
  }

  /// Should iOS end this process while it makes it (it asks nobody before), the app makes it instead.
  private func keepEarly(for friend: ShareBridge.Friend) {
    guard let making, let owner = list?.owner, refused == nil else { return }
    let place = "\(here.count)/\(friend.to)"
    guard early[place] == nil else { return }
    early[place] = ShareBridge.putEarly(
      making.url, kind: making.kind, cut: making.cut, for: friend, of: owner, share: "\(sheet)/\(here.count)")
  }

  /// Nothing can be made of the one just tried, not by the app either.
  private func unmade() {
    making = nil
    for (place, one) in early where place.hasPrefix("\(here.count)/") {
      one.note.drop()
      early[place] = nil
    }
  }

  /// Ready: into the group's outbox at once for whoever is tapped already.
  private func came(_ media: Shared, _ pick: Pick) {
    making = nil
    here.append((media, pick.id))
    if case .original(let url, _, _) = media { originals.append(url) }
    wake()
  }

  /// Nothing of this share goes; what is in the group's outbox of it leaves that (`give`).
  private func dropAll() {
    for pick in picks { rest.forget(pick.id) }
    making = nil
    for one in early.values { one.note.drop() }
    early = [:]
    here.removeAll()
    removeOriginals()
    ended()
  }

  private func ended() {
    whole = true
    wake()
  }

  private func wake() {
    let all = waiting
    waiting.removeAll()
    for one in all { one.resume() }
  }

  /// The one at `place` once it is ready; nil: there is none.
  private func item(_ place: Int) async -> (media: Shared, pick: UUID)? {
    while place >= here.count, !whole { await withCheckedContinuation { waiting.append($0) } }
    return place < here.count ? here[place] : nil
  }

  /// Peaks: about 50 MB for a photo, 80 MB for a 720p HEVC video. 0 from the system: not limited.
  nonisolated private static func room(for kind: MediaFile.Kind) -> Bool {
    let left = os_proc_available_memory()
    measure("before \(kind.rawValue)")
    return left == 0 || left >= (kind == .photo ? 60 : 90) << 20
  }

  nonisolated private static func measure(_ step: String) {
    Logger(subsystem: "app.justyo", category: "share-memory").notice(
      "\(step, privacy: .public): \(os_proc_available_memory() >> 20, privacy: .public) MB left")
  }

  /// What the wait is for, or what did not come; a tap asks again for what does not move.
  private var waits: PickWords.Said? {
    if !missing.isEmpty { return .init(text: PickWords.notLoaded(videos: missing.map { $0.kind == .video }), mark: .warning) }
    return coming.flatMap { PickWords.of([(one: .coming($0, long: long), video: counts.photos == 0)]) }
  }

  var canAskAgain: Bool { waits?.again == true }

  func again() {
    guard canAskAgain else { return }
    askAgain = true
    asking?.cancel()
  }

  var subtitle: String {
    waits?.text ?? productShareSubtitle(photos: UInt32(counts.photos), videos: UInt32(counts.videos), lang: .english)
  }

  func title(_ friend: ShareBridge.Friend) -> String {
    switch feedback[friend.to] {
    case .next: return productText(text: .sending, lang: .english)
    case .sending: return productSendWords(mark: mark, sending: true, lang: .english)
    case .sent: return productSendWords(mark: mark, sending: false, lang: .english)
    case .queued: return productText(text: .shareQueued, lang: .english)
    case .waits(let words): return words
    case .failed: return productText(text: .notSent, lang: .english)
    case nil: return friend.name
    }
  }

  /// Each friend once, also while another one's is on its way.
  func canGive(to friend: ShareBridge.Friend) -> Bool {
    !closing && !cancelled && productShareCanSend(
      sending: false, tooLong: refused != nil, hasMedia: counts.photos + counts.videos > 0, hasFeedback: feedback[friend.to] != nil)
  }

  /// Into the group's outbox now, whoever is still being sent to; from there one friend after the other, as tapped.
  func give(to friend: ShareBridge.Friend) {
    guard canGive(to: friend), files != nil, let owner = list?.owner else { return }
    feedback[friend.to] = sending ? .next : .sending
    for pick in picks where !missing.contains(where: { $0.id == pick.id }) { rest.expect(pick.id, video: pick.kind == .video) }
    let keeping = Task { [sheet, rest] in
      var kept: [(item: Given, note: ShareNote)] = []
      while let (media, pick) = await item(kept.count) {
        let given = Given(media: media, share: "\(sheet)/\(kept.count)")
        let before = early.removeValue(forKey: "\(kept.count)/\(friend.to)")
        let note = await Task.detached(priority: .userInitiated) {
          let note = before.map { Self.finish($0, given) } ?? Self.keep(given, for: friend, of: owner)
          if !note.kept { rest.expect(given.id, video: given.isVideo) }
          rest.kept(pick)
          return note
        }.value
        kept.append((given, note))
      }
      guard refused != nil || here.isEmpty else { return kept }
      for (given, note) in kept {
        note.drop()
        rest.forget(given.id)
      }
      return []
    }
    taps.append(Tap(friend: friend, keeping: keeping))
    keepEarly(for: friend)
    guard !sending else { return }
    sending = true
    turns = Task {
      while !cancelled, let tap = taps.first(where: { under($0) }) { await send(tap, owner: owner) }
      sending = false
      if !cancelled { letGo() }
    }
  }

  private func under(_ tap: Tap) -> Bool { [.next, .sending].contains(feedback[tap.friend.to]) }

  /// However it ends for this friend, the next one's turn comes. The sheet ended: it is the app's, said at once.
  private func send(_ tap: Tap, owner: String) async {
    let friend = tap.friend
    feedback[friend.to] = .sending
    let items = await tap.keeping.value
    let stop = stop
    let lifetime = lifetime
    let began = Date.now
    let outcome = await CoreThreads.run { lifetime.run { Self.send(items, to: friend, owner: owner, stop: stop) } }
    if outcome.sent > 0 { IntentSent.note(to: friend.to, back: false, began: began) }
    if outcome.failed > 0 || items.isEmpty || !missing.isEmpty {
      feedback[friend.to] = .failed
    } else {
      feedback[friend.to] = outcome.waits.map { .waits($0) } ?? (outcome.queued > 0 ? .queued : .sent)
    }
    tell(outcome.failed, of: items)
  }

  /// Its turn did not come before the end: the app has it, or there was no room to keep it.
  private func leave(_ tap: Tap, _ items: [(item: Given, note: ShareNote)]) {
    let lost = items.count { !$0.note.kept }
    // One under way says itself how it ended.
    if feedback[tap.friend.to] == .next { tell(lost, of: items) }
    feedback[tap.friend.to] = !items.isEmpty && missing.isEmpty && lost == 0 ? .queued : .failed
  }

  /// How many of a friend's `items` are lost: on the bar, or once nobody sees that any more, the app says it at its next
  /// start.
  private func tell(_ lost: Int, of items: [(item: Given, note: ShareNote)]) {
    // First those that were never in the group's outbox: these may have their mark already.
    let all = items.filter { !$0.note.kept } + items.filter { $0.note.kept }
    for (place, (item, _)) in all.enumerated() {
      if cancelled, place < lost { rest.lost(item.id, video: item.isVideo) } else { rest.forget(item.id) }
    }
  }

  /// What is shared, and what names it.
  private struct Given: Sendable {
    let id = UUID()
    let media: Shared
    let share: String

    var isVideo: Bool {
      switch media {
      case .ready(let file): file.kind == .video
      case .original(_, let kind, _): kind == .video
      }
    }
  }

  /// Sealed, uploaded, then its Yo, as the app's outbox. Without the state (locked, another account, no lock within
  /// 5 s), once the hub cannot take one now or the sheet ended, that one and the rest are the app's.
  nonisolated private static func send(
    _ items: [(item: Given, note: ShareNote)], to friend: ShareBridge.Friend, owner: String, stop: Stop
  ) -> ShareOutcome {
    let client = stop.isSet ? nil : Guest.open(within: 5).flatMap { ownerOf($0) == owner ? $0 : nil }
    // Their push's notification service will find them read, so their notification is written here.
    var received: [YoEvent] = []
    defer { if let client { notify(received, client: client) } }
    let target = sendTarget(to: friend.to)
    return ShareSend.run(
      items, open: client != nil, stopped: { stop.isSet },
      send: { item, note in
        guard let client, case .ready(let file) = item.media else { return .left }
        let sealed = try sealMedia(
          plain: file.data, width: UInt16(clamping: file.width), height: UInt16(clamping: file.height))
        let uploaded = try client.uploadMediaShared(
          target: target, share: item.share, media: sealed.media, ciphertext: sealed.ciphertext)
        received += uploaded.events
        // Offline the Yo waits in the core's outbox, sent by the app later.
        let kind: MessageKind = switch file.kind {
        case .photo: .photo(media: uploaded.media)
        case .video: .video(media: uploaded.media, durationMs: file.durationMs)
        }
        guard let events = try client.sendOnce(target: target, kind: kind, once: note) else { return .waits }
        received += events
        // Still in the core's outbox, sent later: not "Sent".
        return client.sendWaits(target: target) == nil ? .sent : .waits
      }, failed: { Diagnostics.record($0) })
  }

  nonisolated private static func finish(_ early: (share: ShareBridge.Share, note: ShareNote), _ item: Given) -> ShareNote {
    if case .ready(let file) = item.media { ShareBridge.finish(early, with: file) } else { ShareBridge.finish(early, with: nil) }
    return early.note
  }

  nonisolated private static func keep(_ item: Given, for friend: ShareBridge.Friend, of owner: String) -> ShareNote {
    let share = switch item.media {
    case .ready(let file): ShareBridge.put(file, for: friend, of: owner, share: item.share)
    case .original(let url, let kind, let cut):
      ShareBridge.putOriginal(url, kind: kind, cut: cut, for: friend, of: owner, share: item.share)
    }
    guard let share, let dir = ShareBridge.outbox else {
      return ShareNote(note: URL(filePath: "/"), media: URL(filePath: "/"), kept: false)
    }
    return ShareNote(note: ShareBridge.note(share.id, in: dir), media: ShareBridge.media(share, in: dir))
  }

  nonisolated private static func notify(_ events: [YoEvent], client: YoClient) {
    let yos = ShareBridge.yos(
        in: events, name: { ShareBridge.name(of: $0, client: client) },
        group: { id in (try? client.groups())?.first { $0.id == id }?.name ?? "" }, requests: ShareBridge.requests(of: client, in: events))
    guard !yos.isEmpty else { return }
    ShareBridge.noteLast(yos, client: client)
    Task { await ShareBridge.post(yos) }
  }

  /// As the list names its owner.
  nonisolated private static func ownerOf(_ client: YoClient) -> String? {
    Hub.bytes(client.userId())?.base64EncodedString()
  }

  /// Done: what was tapped is sent first, for five seconds at most in all; what does not go by then the app sends, which
  /// its bar says for a second. A second tap closes at once.
  func close() {
    let left = taps.filter { under($0) }
    guard !closing, !left.isEmpty else { return cancel() }
    closing = true
    Task {
      let end = ContinuousClock.now + .seconds(5)
      while sending, closing, ContinuousClock.now < end { try? await Task.sleep(for: .milliseconds(50)) }
      guard closing else { return }
      let ended = { self.taps.map { self.feedback[$0.friend.to] } }
      if ended().allSatisfy({ $0 == .sent }) { return cancel() }
      if sending {
        halt()
        for tap in left {
          Task {
            let items = await tap.keeping.value
            if under(tap) { leave(tap, items) }
          }
        }
      }
      try? await Task.sleep(for: .seconds(1))
      // Not Sent stays to be read.
      if ended().contains(.failed) { closing = false } else if closing { cancel() }
    }
  }

  /// The sheet's end. What was tapped is in the group's outbox, or noted as lost, before the request ends: that tells
  /// iOS that the process is needed no more.
  func cancel() {
    guard !cancelled else { return }
    cancelled = true
    guard sending else {
      halt()
      removeOriginals()
      return done()
    }
    let before = held
    held = nil
    hold()
    before?.signal()
    halt()
    Task {
      for tap in taps {
        let items = await tap.keeping.value
        if feedback[tap.friend.to] == .next { leave(tap, items) }
      }
      // The one under way: its request is cut off (`halt`), and it says how it ended.
      await turns?.value
      removeOriginals()
      done()
      letGo()
    }
  }

  /// The other app is about to leave the screen, or something lies over it: the sheet stays, and what was tapped still
  /// comes and goes. Whether word of the background follows in time is not sure, so iOS is asked for time already now.
  func inactive() { if sending, !cancelled { hold() } }

  func active() { if !cancelled { letGo() } }

  /// The process goes on until `letGo`. Its time over (or none given), what is not in the group's outbox by then is noted
  /// for the app's next start before iOS stops the process; should it go on all the same, `rest` takes the note back.
  private func hold() {
    guard held == nil else { return }
    let over = DispatchSemaphore(value: 0)
    held = over
    ProcessInfo.processInfo.performExpiringActivity(withReason: "Yo share") { [rest] expired in
      guard expired else { return over.wait() }
      rest.timeOver()
      over.signal()
    }
  }

  private func letGo() {
    held?.signal()
    held = nil
  }

  /// Nothing more is sent from here: no lock on the shared state is held into a suspension, no video is made or asked
  /// for.
  private func halt() {
    stop.set()
    lifetime.stop()
    files?.cancel()
    trim?.finish(.cancelled)
  }

  private func removeOriginals() {
    for url in originals { try? FileManager.default.removeItem(at: url) }
    originals.removeAll()
  }

  /// The file is ours only while the handler runs. A picture handed over without one (a screenshot being edited) is
  /// written to one.
  private static func source(_ provider: NSItemProvider, _ type: UTType) -> PickFetch.Start {
    nonisolated(unsafe) let provider = provider
    return { done in
      provider.loadFileRepresentation(for: type, openInPlace: false) { url, _, _ in
        if let url {
          let copy = Self.place(url.pathExtension)
          return done((try? FileManager.default.copyItem(at: url, to: copy)) != nil ? copy : nil)
        }
        guard type == .image else { return done(nil) }
        _ = provider.loadDataRepresentation(for: .image) { data, _ in
          if let url = Self.written(data) { return done(url) }
          guard provider.canLoadObject(ofClass: UIImage.self) else { return done(nil) }
          _ = provider.loadObject(ofClass: UIImage.self) { image, _ in
            done(Self.written((image as? UIImage)?.jpegData(compressionQuality: 0.9)))
          }
        }
      }
    }
  }

  /// Copies a sheet left that iOS ended; one still open may be at its own.
  nonisolated private static func sweep() {
    Task.detached(priority: .utility) {
      let files = FileManager.default, dir = files.temporaryDirectory
      for name in (try? files.contentsOfDirectory(atPath: dir.path)) ?? [] where UUID(uuidString: String(name.prefix { $0 != "." })) != nil {
        let file = dir.appending(path: name)
        let at = (try? files.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date
        if let at, Date.now.timeIntervalSince(at) > 3600 { try? files.removeItem(at: file) }
      }
    }
  }

  nonisolated private static func place(_ ending: String) -> URL {
    FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).\(ending)")
  }

  nonisolated private static func written(_ data: Data?) -> URL? {
    let url = place("jpg")
    return data.flatMap { (try? $0.write(to: url)) != nil ? url : nil }
  }

  /// However long it takes, with a word on how far it is; cut off, at once nil.
  private func copyFile(_ provider: NSItemProvider, type: UTType) async -> URL? {
    let source = Self.source(provider, type)
    defer { (coming, long, asking) = (nil, false, nil) }
    let slow = Task {
      try? await Task.sleep(for: .seconds(2))
      if !Task.isCancelled { long = true }
    }
    defer { slow.cancel() }
    repeat {
      askAgain = false
      let ask = Task { [weak self] in
        try? await PickFetch.file(report: { progress in Task { @MainActor in if self?.asking != nil { self?.coming = progress } } }, source)
      }
      asking = ask
      let url = await withTaskCancellationHandler { await ask.value } onCancel: { ask.cancel() }
      if let url { return url }
    } while askAgain && !Task.isCancelled
    return nil
  }
}

final class Stop: @unchecked Sendable {
  private let lock = NSLock()
  private var value = false

  var isSet: Bool { lock.withLock { value } }
  func set() { lock.withLock { value = true } }
}

struct ShareView: View {
  let model: ShareModel

  var body: some View {
    NavigationStack {
      Group {
        if !model.ready {
          note(productText(text: .shareUnavailable, lang: .english))
        } else if let refused = model.refused {
          RefusedCard(refusal: refused)
            .transition(.scale(scale: 0.9).combined(with: .opacity))
        } else if let friends = model.friends {
          if friends.isEmpty {
            note(productText(text: .shareAddFriend, lang: .english))
          } else {
            ScrollView {
              LazyVStack(spacing: 0) {
                ForEach(friends, id: \.to) { friend in
                  Button {
                    model.give(to: friend)
                  } label: {
                    words(friend)
                      .font(.yo(Metrics.rowFont))
                      .foregroundStyle(model.feedback[friend.to] == .failed ? Color.alizarin : .white)
                      .lineLimit(1)
                      .minimumScaleFactor(0.6)
                      .accessibilityLabel(friend.name)
                      .accessibilityValue(model.feedback[friend.to] == nil ? "" : model.title(friend))
                      .padding(.horizontal, 16)
                      .frame(maxWidth: .infinity, minHeight: Metrics.rowHeight)
                      .background(Color.row(friend.color))
                      .contentShape(.rect)
                  }
                  .buttonStyle(BarPress())
                  .disabled(!model.canGive(to: friend))
                }
              }
            }
            .scrollBounceBehavior(.basedOnSize)
          }
        } else {
          note("Open Yo and sign in first.")
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .background { Color.amethyst.ignoresSafeArea() }
      .toolbarBackgroundVisibility(.hidden, for: .navigationBar)
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .principal) {
          VStack(spacing: 0) {
            Text("Yo").font(.yo(Metrics.titleFont, relativeTo: .largeTitle))
            if model.ready, model.friends?.isEmpty == false, model.refused == nil {
              Text(model.subtitle)
                .font(.system(size: 11, weight: .semibold).monospacedDigit())
                .opacity(0.85)
                .fixedSize()
                .contentTransition(.opacity)
            }
          }
          .foregroundStyle(.white)
          .contentShape(.rect)
          .onTapGesture { model.again() }
          .accessibilityAddTraits(model.canAskAgain ? [.isHeader, .isButton] : .isHeader)
        }
        ToolbarItem(placement: .confirmationAction) {
          // White with a black label on the purple, as the app's buttons there (not purple glass on purple).
          Button("Done") { model.close() }
            .buttonStyle(.glassProminent)
            .tint(.white)
            .foregroundStyle(.black)
        }
      }
      .animation(.smooth, value: model.feedback)
      .animation(.smooth, value: model.refused)
    }
    .preferredColorScheme(.dark)  // white on purple, as the app's list
  }

  /// In line behind another one: a clock before it, and the name for VoiceOver as on every bar.
  private func words(_ friend: ShareBridge.Friend) -> Text {
    model.feedback[friend.to] == .next
      ? Text("\(Image(systemName: "clock")) \(model.title(friend))") : Text(verbatim: model.title(friend))
  }

  private func note(_ text: String) -> some View {
    Text(text)
      .font(.yo(20, relativeTo: .title3))
      .foregroundStyle(.white)
      .multilineTextAlignment(.center)
      .padding(32)
  }
}

struct RefusedCard: View {
  let refusal: VideoRefusal

  var body: some View {
    HStack(spacing: 10) {
      switch refusal {
      case .tooLong:
        Text(verbatim: productText(text: .videoTooLong, lang: .english)).foregroundStyle(Color.alizarin).fixedSize()
        Text(verbatim: "·").foregroundStyle(.white.opacity(0.5)).fixedSize()
        Text(verbatim: productVideoLimitLabel()).foregroundStyle(.white).fixedSize()
      case .unreadable:
        Text(verbatim: productText(text: .videoUnreadable, lang: .english)).foregroundStyle(Color.alizarin).fixedSize()
      }
    }
    .font(.yo(22, relativeTo: .title2))
    .padding(.horizontal, 24)
    .frame(minHeight: 60)
    .background(.black, in: .capsule)
    .accessibilityElement(children: .combine)
    .padding(24)
  }
}

/// Mirrors the app's RowPress.
struct BarPress: ButtonStyle {
  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .overlay(.white.opacity(configuration.isPressed ? 0.18 : 0))
      .scaleEffect(configuration.isPressed ? 0.985 : 1)
      .animation(.smooth(duration: 0.15), value: configuration.isPressed)
  }
}

extension ShareBridge {
  /// Tapped before the extension made it small: as it was shared, for the app should the extension end first (`ShareNote.early`).
  /// Nil: no room.
  static func putEarly(
    _ url: URL, kind: MediaFile.Kind, cut: Bool, for friend: Friend, of owner: String, share: String
  ) -> (share: Share, note: ShareNote)? {
    guard let dir = outbox else { return nil }
    let made = Share(
      id: UUID(), owner: owner, to: friend.to, name: friend.name, kind: kind, width: 0, height: 0, durationMs: 0,
      created: .now, original: url.pathExtension.isEmpty ? (kind == .photo ? "jpg" : "mov") : url.pathExtension,
      cut: cut ? true : nil, share: share)
    do {
      try FileManager.default.copyItem(at: url, to: media(made, in: dir))
      return (made, try ShareNote.early(
        note: note(made.id, in: dir), media: media(made, in: dir), text: JSONEncoder().encode(made), options: kept))
    } catch {
      Diagnostics.record(error)
      try? FileManager.default.removeItem(at: media(made, in: dir))
      return nil
    }
  }

  /// What became of it: made small, or as it was.
  static func finish(_ early: (share: Share, note: ShareNote), with file: MediaFile?) {
    let was = early.share
    let now = file.flatMap {
      try? JSONEncoder().encode(Share(
        id: was.id, owner: was.owner, to: was.to, name: was.name, kind: $0.kind, width: $0.width, height: $0.height,
        durationMs: $0.durationMs, created: was.created, share: was.share))
    }
    early.note.made(file?.data, text: now, options: kept)
  }
  private static let kept: Data.WritingOptions = [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
}
