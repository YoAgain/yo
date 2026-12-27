// A photo or video picked in the library, there from the moment it was chosen: it loads by itself while the bars can
// already be tapped, and what was tapped goes once it is here (FriendList+Sending).
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import YoCore
import os

/// Where a pick comes from.
struct PickSource: Sendable {
  let isVideo: Bool
  /// A small picture of it before the file is here, where Photos has one to give.
  let preview: @Sendable () async -> UIImage?
  let file: PickFetch.Start

  init(isVideo: Bool, preview: @escaping @Sendable () async -> UIImage?, file: @escaping PickFetch.Start) {
    self.isVideo = isVideo
    self.preview = preview
    self.file = file
  }

  /// The item as it is stored, never transcoded first (`LibraryPicker`), in a copy of its own.
  init(_ provider: NSItemProvider) {
    nonisolated(unsafe) let provider = provider
    let isVideo = provider.hasItemConformingToTypeIdentifier(UTType.movie.identifier)
    self.init(
      isVideo: isVideo,
      preview: {
        await withCheckedContinuation { (done: CheckedContinuation<UIImage?, Never>) in
          let options = [NSItemProviderPreferredImageSizeKey: NSValue(cgSize: CGSize(width: 1200, height: 1200))]
          provider.loadPreviewImage(options: options) { item, _ in
            let image = switch item {
            case let image as UIImage: image
            case let data as Data: UIImage(data: data)
            case let url as URL: UIImage(contentsOfFile: url.path)
            default: UIImage?.none
            }
            done.resume(returning: image)
          }
        }
      },
      file: { done in
        provider.loadFileRepresentation(for: isVideo ? .movie : .image, openInPlace: false) { url, _, error in
          if let error { Diagnostics.recordUnreported(error) }
          done(url.flatMap(Self.copy))
        }
      })
    #if YO_DEV
    if let slowed = Self.slowed(self) { self = slowed }
    #endif
  }

  /// Photos removes its file once it was handed over. A clone: no second copy on the disk.
  private static func copy(_ url: URL) -> URL? {
    let ending = url.pathExtension.isEmpty ? "" : ".\(url.pathExtension)"
    let copy = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString)\(ending)")
    return (try? FileManager.default.copyItem(at: url, to: copy)) == nil ? nil : copy
  }

  #if YO_DEV
  /// The Simulator has no iCloud Photos: YO_PICK holds the items back, one word each in the order picked (the last one
  /// for all others): "0" as it is, "12" here after 12 s, "stop" stands still at 30 %, "never" says nothing at all,
  /// "fail" fails at first and comes at the second try.
  private static func slowed(_ source: Self) -> Self? {
    guard let words = ProcessInfo.processInfo.environment["YO_PICK"]?.split(separator: ",").map(String.init), !words.isEmpty
    else { return nil }
    let turn = turns.withLock { turn in defer { turn += 1 }; return turn }
    let word = words[min(turn, words.count - 1)]
    guard word != "0" else { return nil }
    let tries = OSAllocatedUnfairLock(initialState: 0)
    return Self(isVideo: source.isVideo, preview: source.preview) { done in
      let mine = tries.withLock { tries in tries += 1; return tries }
      if word == "fail", mine > 1 { return source.file(done) }
      let progress = Progress(totalUnitCount: 100)
      Task.detached {
        switch word {
        case "never": return
        case "fail":
          try? await Task.sleep(for: .seconds(1))
          done(nil)
        case "stop":
          for step in 1...30 { try? await Task.sleep(for: .milliseconds(100)); progress.completedUnitCount = Int64(step) }
          if mine > 1 { _ = source.file(done) }
        default:
          let seconds = Double(word) ?? 5
          for step in 1...99 where !progress.isCancelled {
            try? await Task.sleep(for: .seconds(seconds / 100))
            progress.completedUnitCount = Int64(step)
          }
          if !progress.isCancelled { _ = source.file(done) }
        }
      }
      return progress
    }
  }
  private static let turns = OSAllocatedUnfairLock(initialState: 0)
  #endif
}

/// One item of the pick, on screen and in the hands of whoever it goes to.
@MainActor @Observable final class Pick: Identifiable {
  enum Step: Equatable {
    case coming(PickProgress)
    case ready
    /// Photos did not deliver it; `again` asks once more.
    case failed
    /// Left out: its trimmer was closed, or it cannot be opened (said by then).
    case dropped
  }

  /// Names this pick: sent to several friends, it is uploaded once.
  nonisolated let id = UUID()
  /// Photos' name for it, where it gave one.
  nonisolated let asset: String?
  nonisolated let isVideo: Bool
  private(set) var step = Step.coming(.loading(nil))
  /// It takes more than a moment.
  private(set) var long = false
  /// Nil until Photos gave a preview, or it is here.
  private(set) var image: UIImage?
  private(set) var thumbnail: UIImage?
  /// The bytes it goes as, made once it is here. Nil before `ready`.
  @ObservationIgnored private(set) var file: Task<MediaFile?, Never>?
  /// As it was picked, for the note of each bar it goes to (`Makings`); gone with this.
  @ObservationIgnored private(set) var original: TemporaryFile?
  /// On the camera's screen; that closed, it loads on only for the bars that wait for it.
  @ObservationIgnored var shown = true {
    didSet {
      settle()
      if isQuiet { changed(self) }
    }
  }
  @ObservationIgnored var wanted = 0 { didSet { settle() } }
  /// It stopped moving, or moves again.
  @ObservationIgnored var changed: (Pick) -> Void = { _ in }

  @ObservationIgnored private let source: PickSource
  @ObservationIgnored private let free: @MainActor () -> Bool
  @ObservationIgnored private let trim: @MainActor (URL) async -> VideoTrim.Result
  @ObservationIgnored private let refuse: @MainActor (VideoRefusal) -> Void
  @ObservationIgnored private var work: Task<Void, Never>?
  @ObservationIgnored private var round = 0
  @ObservationIgnored private var waiting: [CheckedContinuation<Void, Never>] = []

  /// Decoded a few at a time (a 48 MP photo takes a lot of memory), and one trimmer after the other.
  private static let decodes = WorkLimit(3)
  private static let trims = WorkLimit(1)
  /// Two videos made at once: ten side by side starve the encoder.
  private static let exports = WorkLimit(2)

  /// `free`: nothing is open that the trimmer would come up over.
  init(
    _ source: PickSource, asset: String? = nil, free: @escaping @MainActor () -> Bool,
    trim: @escaping @MainActor (URL) async -> VideoTrim.Result, refuse: @escaping @MainActor (VideoRefusal) -> Void
  ) {
    self.source = source
    self.asset = asset
    self.free = free
    self.trim = trim
    self.refuse = refuse
    isVideo = source.isVideo
    begin()
    Task { [weak self] in
      guard let small = await source.preview(), let self, image == nil, step != .dropped else { return }
      Perf.mark("pick.preview")
      (image, thumbnail) = (small, small)
    }
  }

  var word: PickWords.One {
    switch step {
    case .coming(let progress): .coming(progress, long: long)
    case .ready, .dropped: .here
    case .failed: .failed
    }
  }

  var isComing: Bool { if case .coming = step { true } else { false } }
  var isQuiet: Bool { if case .coming(.quiet) = step { true } else { false } }

  /// Asked of Photos again: it failed, or nothing moves.
  func again() {
    guard step == .failed || isComing else { return }
    begin()
  }

  /// Nobody wants it any more: what still comes is not waited for.
  private func settle() {
    guard !shown, wanted == 0, isComing else { return }
    round += 1
    work?.cancel()
    end(.dropped)
  }

  /// `ready`, `failed` or `dropped`.
  func ended() async -> Step {
    while isComing { await withCheckedContinuation { waiting.append($0) } }
    return step
  }

  private func begin() {
    round += 1
    work?.cancel()
    (step, long) = (.coming(.loading(nil)), false)
    let mine = round
    work = Task { await make(mine) }
    Task { [weak self] in
      try? await Task.sleep(for: .seconds(1))
      if let self, round == mine, isComing { long = true }
    }
  }

  private func end(_ last: Step) {
    step = last
    changed(self)
    for one in waiting { one.resume() }
    waiting = []
  }

  private func make(_ mine: Int) async {
    let url: URL
    do {
      url = try await PickFetch.file(report: { [weak self] progress in
        Task { @MainActor in
          guard let self, self.round == mine, self.isComing else { return }
          let before = self.isQuiet
          self.step = .coming(progress)
          if self.isQuiet != before { self.changed(self) }
        }
      }, source.file)
    } catch {
      if round == mine { end(.failed) }
      return
    }
    guard round == mine else { return Self.removeLater(url) }
    Perf.mark("pick.fetched \((try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)")
    if isVideo { await film(url, mine) } else { await photo(url, mine) }
  }

  /// One decode serves the screen, the bar's thumbnail and the HEIC that goes.
  private func photo(_ url: URL, _ mine: Int) async {
    let kept = TemporaryFile.linked(url)
    let made = await Self.decodes.run { () -> (UIImage, UIImage?, Task<MediaFile?, Never>)? in
      defer { try? FileManager.default.removeItem(at: url) }
      // Mapped, not read in: a large original costs no memory of its own.
      guard let data = try? Data(contentsOf: url, options: .alwaysMapped) else { return nil }
      guard let sized = MediaFile.sized(data) else { return nil }
      Perf.mark("pick.decoded")
      // The screen's own decoded copy: drawing never waits on the encoder reading `sized` (it held the main
      // thread for the encode's length).
      let shown = UIImage(cgImage: sized).preparingForDisplay() ?? UIImage(cgImage: sized)
      // A few at a time, a failed one tried once more (PhotoEncoding, #16).
      let file = Task.detached(priority: .userInitiated) { () -> MediaFile? in
        let file = await PhotoEncoding.encode { MediaFile.photo(sized) }
        Perf.mark("pick.encoded")
        return file
      }
      return (shown, Self.scaled(sized, to: 360), file)
    }
    guard round == mine else { return }
    guard let made else { return end(.failed) }
    (image, thumbnail, file, original) = (made.0, made.1, made.2, kept)
    end(.ready)
  }

  /// Trimmed first where it is longer than a Yo's (closed, left out; where it cannot cut, refused), shown with its first
  /// frame, and exported to a Yo's limits in the background (which removes the source). One that cannot be opened (no
  /// first frame, or the trimmer could not open it) says so, never "too long".
  private func film(_ url: URL, _ mine: Int) async {
    var source = url
    if let seconds = await MediaFile.length(of: url), !MediaFile.fits(seconds) {
      // Something to look at behind the trimmer, and while another one is open.
      if image == nil, let first = await FriendList.outgoingVideoThumbnail(url) { (image, thumbnail) = (first, first) }
      let trim = trim
      let result = await Self.trims.run { await self.mayTrim(mine) ? await trim(url) : .cancelled }
      Self.removeLater(url)
      switch result {
      case .cut(let cut): source = cut
      case .cancelled:
        if round == mine { end(.dropped) }
        return
      case .failed(let why):
        if round == mine { refuse(why); end(.dropped) }
        return
      }
    }
    let first = await FriendList.outgoingVideoThumbnail(source)
    guard round == mine else { return Self.removeLater(source) }
    guard let first else {
      Self.removeLater(source)
      refuse(.unreadable)
      return end(.dropped)
    }
    let export = source
    (image, thumbnail, original) = (first, first, TemporaryFile.linked(source))
    file = Task(priority: .userInitiated) {
      let file = await Self.exports.run { await MediaFile.video(export) }
      Perf.mark("pick.exported")
      return file
    }
    end(.ready)
  }

  /// Once nothing is in the trimmer's way; false where the pick is not wanted any more by then.
  private func mayTrim(_ mine: Int) async -> Bool {
    while round == mine, !free() { try? await Task.sleep(for: .milliseconds(100)) }
    return round == mine
  }

  nonisolated static func removeLater(_ url: URL) {
    Task.detached(priority: .utility) { try? FileManager.default.removeItem(at: url) }
  }

  /// `image` at most `side` pixels long, for the bar's thumbnail.
  nonisolated static func scaled(_ image: CGImage, to side: Int) -> UIImage? {
    let scale = min(1, CGFloat(side) / CGFloat(max(image.width, image.height)))
    let size = CGSize(width: max(1, (CGFloat(image.width) * scale).rounded()),
                      height: max(1, (CGFloat(image.height) * scale).rounded()))
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    return UIGraphicsImageRenderer(size: size, format: format).image { _ in
      UIImage(cgImage: image).draw(in: CGRect(origin: .zero, size: size))
    }
  }
}

/// A file in the temporary folder, gone with the last who holds it.
final class TemporaryFile: Sendable {
  let url: URL
  private let kept: Bool
  /// `linked`'s own; one made from elsewhere is not this one's to delete.
  init(_ url: URL, kept: Bool = true) { (self.url, self.kept) = (url, kept) }
  deinit { if !kept { try? FileManager.default.removeItem(at: url) } }

  static func linked(_ url: URL) -> TemporaryFile? { TemporaryFile(url).link().map { TemporaryFile($0, kept: false) } }

  /// The same bytes under another name: no room, no time. Whoever asked deletes it.
  func link() -> URL? {
    let ending = url.pathExtension.isEmpty ? "" : ".\(url.pathExtension)"
    let other = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString)\(ending)")
    return (try? FileManager.default.linkItem(at: url, to: other)) == nil ? nil : other
  }
}

/// Picks that were tapped and are not here yet: Yo asks for time while it is left, and each has its note for the next
/// start should that not be enough (`PickNotes`).
@MainActor enum PickWaits {
  static let notes = PickNotes(dir: .applicationSupportDirectory.appending(path: "Kept/picks"))
  private static var open: Set<UUID> = []
  private static var time = UIBackgroundTaskIdentifier.invalid

  /// What the last start of Yo left, asked once and before anything new waits.
  static let left: [Bool] = notes.take()

  static func begin(_ id: UUID, video: Bool) {
    _ = left
    notes.add(id, video: video)
    open.insert(id)
    guard time == .invalid else { return }
    time = UIApplication.shared.beginBackgroundTask(withName: "yo.pick") { Task { @MainActor in rest() } }
  }

  static func end(_ id: UUID) {
    notes.done(id)
    open.remove(id)
    if open.isEmpty { rest() }
  }

  /// Suspended from here on, a pick goes on when Yo is back; ended meanwhile, its note tells.
  private static func rest() {
    guard time != .invalid else { return }
    UIApplication.shared.endBackgroundTask(time)
    time = .invalid
  }
}

/// Photos' own picker, no permission needed. UIKit's: it hands over item providers, which SwiftUI's `PhotosPickerItem`
/// hides, and with them the preview and how far a download is.
struct LibraryPicker: UIViewControllerRepresentable {
  /// Chosen before, checked again.
  let chosen: [String]
  let done: ([PHPickerResult]) -> Void

  func makeUIViewController(context: Context) -> PHPickerViewController {
    var configuration = PHPickerConfiguration(photoLibrary: .shared())
    configuration.selectionLimit = 10
    configuration.selection = .ordered
    configuration.filter = .any(of: [.images, .videos])
    // As it is stored, never transcoded first (`.automatic` took seconds for a large photo).
    configuration.preferredAssetRepresentationMode = .current
    configuration.preselectedAssetIdentifiers = chosen
    let picker = PHPickerViewController(configuration: configuration)
    picker.delegate = context.coordinator
    return picker
  }

  func updateUIViewController(_ picker: PHPickerViewController, context: Context) {}
  func makeCoordinator() -> Coordinator { Coordinator(done: done) }

  final class Coordinator: NSObject, PHPickerViewControllerDelegate {
    let done: ([PHPickerResult]) -> Void
    init(done: @escaping ([PHPickerResult]) -> Void) { self.done = done }
    func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) { done(results) }
  }
}

/// A pick that is still coming: how far, or only that.
struct PickRing: View {
  let part: Double?
  var width = 3.0

  var body: some View {
    if let part {
      ZStack {
        Circle().stroke(.white.opacity(0.35), lineWidth: width)
        Circle().trim(from: 0, to: part)
          .stroke(.white, style: StrokeStyle(lineWidth: width, lineCap: .round))
          .rotationEffect(.degrees(-90))
          .animation(.linear(duration: 0.2), value: part)
      }
    } else {
      ProgressView().tint(.white)
    }
  }
}
