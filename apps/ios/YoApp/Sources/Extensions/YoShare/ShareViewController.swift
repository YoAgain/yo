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

  @objc private func hostInBackground() { model.cancel() }

  override func viewDidLoad() {
    super.viewDidLoad()
    overrideUserInterfaceStyle = .dark
    NotificationCenter.default.addObserver(
      self, selector: #selector(hostInBackground), name: .NSExtensionHostDidEnterBackground, object: nil)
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
  /// What did not come at all: nothing says "Sent" then.
  private var missing: [MediaFile.Kind] = []
  private var files: Task<[Shared], Never>?
  private var originals: [URL] = []
  private var cancelled = false
  private let stop = Stop()
  /// With an item's place, what names it for every friend it goes to: uploaded once for all of them.
  private let sheet = UUID().uuidString
  private struct Tap {
    let friend: ShareBridge.Friend
    /// Over once all of it is in the group's outbox, for the app should this end.
    let keeping: Task<[(item: Given, note: ShareNote)], Never>
  }
  /// Who was tapped, in that order.
  private var taps: [Tap] = []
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
    var picked: [(NSItemProvider, MediaFile.Kind)] = []
    let limits = productShareLimits()
    for provider in providers {
      if provider.hasItemConformingToTypeIdentifier(UTType.movie.identifier), counts.videos < Int(limits.videos) {
        counts.videos += 1
        picked.append((provider, .video))
      } else if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier), counts.photos < Int(limits.photos) {
        counts.photos += 1
        picked.append((provider, .photo))
      }
    }
    files = Task {
      var made: [Shared] = []
      var at = 0
      while at < picked.count, !Task.isCancelled {
        let (provider, kind) = picked[at]
        at += 1
        switch kind {
        case .photo:
          if let url = await copyFile(provider, type: .image) {
            guard !Task.isCancelled, Self.room(for: .photo) else { made.append(.original(url, .photo)); continue }
            let file = await Task.detached(priority: .userInitiated) {
              // Mapped, not read in: a large original costs no memory of its own.
              (try? Data(contentsOf: url, options: .alwaysMapped)).flatMap(MediaFile.photo)
            }.value
            try? FileManager.default.removeItem(at: url)
            Self.measure("photo made")
            if let file { made.append(.ready(file)) } else { missing.append(.photo) }
          } else if Task.isCancelled {
            at -= 1  // asked for once more, with the rest
          } else {
            missing.append(.photo)
          }
        case .video:
          guard var url = await copyFile(provider, type: .movie) else {
            if Task.isCancelled { at -= 1 } else { missing.append(.video) }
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
            for url in Self.originals(of: made) + [url] { try? FileManager.default.removeItem(at: url) }
            refused = why
            return []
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
              continue  // ended with the cut open: never a part they did not choose; what else was tapped still goes
            } else {
              for other in Self.originals(of: made) { try? FileManager.default.removeItem(at: other) }
              if case .failed(let why) = result { refused = why } else { cancel() }
              return []
            }
          }
          // MediaFile deletes what it reads: a clone, so the original stays for the app should it fail.
          let work = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).\(url.pathExtension)")
          guard !Task.isCancelled, Self.room(for: .video), (try? FileManager.default.copyItem(at: url, to: work)) != nil else {
            made.append(.original(url, .video, cut: chosen))
            continue
          }
          // Cut off, it is not waited for: the original goes to the app.
          let (making, end) = AsyncStream.makeStream(of: MediaFile?.self)
          let encoding = Task {
            end.yield(await MediaFile.video(work))
            end.finish()
          }
          end.onTermination = { _ in encoding.cancel() }
          var file: MediaFile?
          for await video in making { file = video }
          Self.measure("video made")
          if let file {
            try? FileManager.default.removeItem(at: url)
            made.append(.ready(file))
          } else {
            made.append(.original(url, .video, cut: chosen))
          }
        }
      }
      // Cut off: with a name tapped the app gets the rest as shared, whatever of it comes within a moment.
      if Task.isCancelled, sending, at < picked.count {
        let rest = picked[at...]
        let files = await PickFetch.last(rest.map { Self.source($0.0, $0.1 == .photo ? .image : .movie) })
        for ((_, kind), url) in zip(rest, files) {
          if let url { made.append(.original(url, kind)) } else { missing.append(kind) }
        }
      }
      originals = Self.originals(of: made)
      if cancelled, !sending { removeOriginals() }
      // Tapped, and the sheet is gone: the app says it when it is open.
      if cancelled, sending, let container = ShareBridge.container {
        for kind in missing { PickNotes.lost(in: container).add(UUID(), video: kind == .video) }
      }
      return made
    }
  }

  private static func originals(of made: [Shared]) -> [URL] {
    made.compactMap { if case .original(let url, _, _) = $0 { url } else { nil } }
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
    if !missing.isEmpty { return .init(text: PickWords.notLoaded(videos: missing.map { $0 == .video }), mark: .warning) }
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
    guard canGive(to: friend), let files, let owner = list?.owner else { return }
    feedback[friend.to] = sending ? .next : .sending
    let before = taps.last?.keeping
    let keeping = Task { [sheet] in
      let made = await files.value.enumerated().map { Given(media: $1, share: "\(sheet)/\($0)") }
      _ = await before?.value  // the app sends them in the order they were written
      return await Task.detached(priority: .userInitiated) {
        made.map { (item: $0, note: Self.keep($0, for: friend, of: owner)) }
      }.value
    }
    taps.append(Tap(friend: friend, keeping: keeping))
    guard !sending else { return }
    sending = true
    Task {
      while let tap = taps.first(where: { under($0) }) { await send(tap, owner: owner) }
      sending = false
      if cancelled { removeOriginals() }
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
    if cancelled { tell(outcome.failed) }
  }

  /// Its turn did not come before the end: the app has it, or there was no room to keep it.
  private func leave(_ tap: Tap, _ items: [(item: Given, note: ShareNote)]) {
    let lost = items.count { !$0.note.kept }
    // One under way says itself how it ended.
    if cancelled, feedback[tap.friend.to] == .next { tell(lost) }
    feedback[tap.friend.to] = !items.isEmpty && missing.isEmpty && lost == 0 ? .queued : .failed
  }

  /// Not sent, and nobody sees the bar any more: the app says it at its next start.
  private func tell(_ lost: Int) {
    guard let container = ShareBridge.container else { return }
    for _ in 0..<lost { PickNotes.lost(in: container).add(UUID(), video: counts.photos == 0) }
  }

  /// What is shared, and what names it.
  private struct Given: Sendable {
    let media: Shared
    let share: String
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

  /// The sheet's end. What was tapped is in the group's outbox before the request ends; it is not waited for longer.
  func cancel() {
    guard !cancelled else { return }
    cancelled = true
    halt()
    guard sending else {
      removeOriginals()
      return done()
    }
    // Swiped away or the host gone, iOS would suspend the process before that. Its time over (or none given), the wait
    // ends at once; signalled twice, or before the wait, is fine: what is not noted yet goes on if the process does.
    let over = DispatchSemaphore(value: 0)
    ProcessInfo.processInfo.performExpiringActivity(withReason: "Yo share") { expired in
      if expired { over.signal() } else { over.wait() }
    }
    Task {
      for tap in taps {
        let items = await tap.keeping.value
        if feedback[tap.friend.to] == .next { leave(tap, items) }
      }
      removeOriginals()
      done()
      over.signal()
    }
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
