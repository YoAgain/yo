import AVFoundation
import ImageIO
import SwiftUI
import UIKit
import YoCore

/// The finger holding a bar's media sign while its photos show, in screen points (nil once lifted).
@MainActor @Observable final class HeldFinger {
  var point: CGPoint?
  var barBottom = 0.0
}

/// Photos and videos, as Stories: full screen, oldest first, a line for each at the top filling up; a photo
/// `photoSeconds`, a video as long as it runs. A finger held pauses; a tap on the left third goes back, elsewhere on;
/// swiped down it closes and the unseen rest goes as if viewed. The finger that opened them, drawn down out of its bar,
/// zooms in around itself (`productHoldZoom`); moved, it pans; back at the bar or lifted, the picture springs back.
struct HeldMedia: View {
  let queue: [Arrival]
  let photoSeconds: Double
  let finger: HeldFinger
  let shows: (Arrival) -> Void
  let finished: () -> Void
  @State private var index = 0
  /// Counts each start (also of the same one again): the showing one's tasks go by it.
  @State private var round = 0
  @State private var seconds: Double?
  /// How much ran before the current stretch, and when it began (nil while paused): the line fills from the clock.
  @State private var ran = 0.0
  @State private var since: Date?
  @GestureState private var held = false  // also let go when the system takes the touch
  /// Where and when the finger came down: a new place is a new touch (one the system took leaves nothing behind).
  @State private var touched: (at: CGPoint, time: Date)?
  @State private var pulled = 0.0
  @State private var width = 393.0
  @State private var player: AVPlayer?
  /// The showing video has a sound track.
  @State private var soundTrack = false
  /// The showing video has moved: only now its picture shows, it counts as seen and its time runs.
  @State private var played = false
  /// It has not for a moment: a spinner says so.
  @State private var slow = false
  /// The showing photo in full, read from its file (the list keeps only a small thumbnail).
  @State private var full: UIImage?
  /// The screen's frame (the picture fills it) and the zoom the held finger asks for.
  @State private var screen = CGRect.zero
  @State private var zoom = ProductHoldZoom(scale: 1, x: 0, y: 0)
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.scenePhase) private var scenePhase
  /// The app is in the background: a video waits, its sound given back to the other apps.
  @State private var away = false
  /// A call or another app holds the audio: a video it stopped waits for it.
  @State private var interrupted = false

  private struct Run: Equatable {
    let round: Int
    let held: Bool
    let away: Bool
    let ready: Bool
  }

  init(
    queue: [Arrival], photoSeconds: Double, finger: HeldFinger, shows: @escaping (Arrival) -> Void,
    finished: @escaping () -> Void
  ) {
    self.queue = queue
    self.photoSeconds = photoSeconds
    self.finger = finger
    self.shows = shows
    self.finished = finished
  }

  @AppStorage("viewerMuted") private var muted = false

  var body: some View {
    ZStack {
      Color.black.ignoresSafeArea()
      if index < queue.count {
        let current = queue[index]
        // Inside a secure field's layer: screenshots and screen recordings show black where the picture is.
        Color.clear
          .overlay {
            ScreenshotProof {
              Color.clear
                .overlay {
                  GeometryReader { box in
                    if current.video != nil {
                      // Never a still of it: one not seen yet would show for as long as a finger rests.
                      if let player { PlayerLayer(player: player, screen: box.size).opacity(played ? 1 : 0) }
                    } else if let photo = full ?? current.photo {
                      Image(uiImage: photo).resizable()
                        .aspectRatio(contentMode: ViewerFit.fills(photo.size, box.size) ? .fill : .fit)
                        .frame(width: box.size.width, height: box.size.height)
                    }
                  }
                }
                .clipped()
            }
            .scaleEffect(zoom.scale)
            .offset(x: zoom.x, y: zoom.y)
          }
          .clipped()
          .ignoresSafeArea()
          .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { screen = $0 }
          .allowsHitTesting(false)
        if current.video != nil, slow, !played { ProgressView().controlSize(.large).tint(.white) }
        VStack(alignment: .leading, spacing: 10) {
          TimelineView(.animation(minimumInterval: 1.0 / 120, paused: since == nil)) { timeline in
            let running = progress(at: timeline.date)
            HStack(spacing: 3) {
              ForEach(queue.indices, id: \.self) { i in
                Capsule()
                  .fill(.white.opacity(0.35))
                  .overlay {
                    Capsule()
                      .fill(.white)
                      .scaleEffect(x: i < index ? 1 : i == index ? running : 0, anchor: .leading)
                  }
                  .frame(height: 3)
              }
            }
          }
          HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(current.from)
              .font(.yo(17, relativeTo: .headline))
              .lineLimit(1)
            if let at = current.sentAt {
              Text(Arrival.age(at))
                .font(.subheadline.weight(.semibold))
                .opacity(0.7)
                .fixedSize()
            }
            Spacer(minLength: 0)
            if current.video != nil {
              Image(systemName: muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                .font(.body.weight(.semibold))
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 44, height: 32, alignment: .trailing)
                .contentShape(.rect)
                .highPriorityGesture(TapGesture().onEnded {
                  muted.toggle()
                  player?.isMuted = muted
                  // Muted while it runs, it keeps the audio until it ends: given back now, iOS would pause it.
                  if ViewerAudio.takes(video: true, soundTrack: soundTrack, muted: muted) { ViewerSound.take() }
                })
                .accessibilityLabel(muted ? "Sound Off" : "Sound On")
                .accessibilityAddTraits(.isButton)
            }
          }
          .foregroundStyle(.white)
          .shadow(color: .black.opacity(0.3), radius: 2)
          .padding(.horizontal, 4)
          .accessibilityElement(children: .combine)
          .accessibilityLabel(productNotificationLine(name: current.from, kind: .yo, request: false, lang: .english))
        }
        .padding(.horizontal, 8)
        .padding(.top, 4)
        .padding(.bottom, 40)
        .background {
          LinearGradient(colors: [.black.opacity(0.5), .clear], startPoint: .top, endPoint: .bottom)
            .ignoresSafeArea(edges: .top)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
      }
    }
    .offset(y: pulled)
    .statusBarHidden()
    .persistentSystemOverlays(.hidden)
    .contentShape(.rect)
    .onGeometryChange(for: Double.self) { $0.size.width } action: { width = $0 }
    // Any finger, also a second one while the first still holds the thumbnail underneath.
    .gesture(touches)
    // A touch the system took (no end): nothing of it stays.
    .onChange(of: held) { _, holding in
      if !holding && pulled != 0 { withAnimation(.snappy(duration: 0.25)) { pulled = 0 } }
    }
    .onChange(of: finger.point) { _, point in follow(point) }
    .task(id: round) { await load() }
    .task(id: Run(round: round, held: held, away: away, ready: seconds != nil)) { await run() }
    .onChange(of: scenePhase) { _, phase in
      away = ViewerAudio.away(away, active: phase == .active, background: phase == .background)
      guard away else { return }
      // Here, not in the task: iOS suspends the app soon after.
      player?.pause()
      ViewerSound.giveBack()
    }
    .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)
      .receive(on: DispatchQueue.main)) { note in
      interrupted = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
        == AVAudioSession.InterruptionType.began.rawValue
    }
    .onDisappear {
      player?.pause()
      ViewerSound.giveBack()
    }
    .accessibilityAction(named: "Previous") { leave(to: index - 1) }
    .accessibilityAction(named: "Next") { leave(to: index + 1) }
    .accessibilityAction(.escape) { finished() }
  }

  private var touches: some Gesture {
    DragGesture(minimumDistance: 0)
      .updating($held) { _, held, _ in held = true }
      .onChanged { drag in
        if touched?.at != drag.startLocation { touched = (drag.startLocation, drag.time) }
        pulled = max(0, drag.translation.height) * 0.5  // the picture follows a swipe down, a little
      }
      .onEnded { drag in
        let quick = (touched.map { drag.time.timeIntervalSince($0.time) } ?? .infinity) < 0.3
        touched = nil
        let moved = drag.translation
        if moved.height > 90 && moved.height > abs(moved.width) { return swipedAway() }
        withAnimation(.snappy(duration: 0.25)) { pulled = 0 }
        guard quick, abs(moved.width) < 20, abs(moved.height) < 20 else { return }
        leave(to: drag.startLocation.x < width / 3 ? index - 1 : index + 1)
      }
  }

  /// The zoom follows the finger as it moves, a little softly; lifted or back at the bar, it springs back. A light
  /// tick as it starts. Reduce Motion: no animation, the picture still zooms.
  private func follow(_ point: CGPoint?) {
    let next = point.map {
      productHoldZoom(
        fingerX: $0.x - screen.minX, fingerY: $0.y - screen.minY, barBottom: finger.barBottom - screen.minY,
        width: screen.width, height: screen.height)
    } ?? ProductHoldZoom(scale: 1, x: 0, y: 0)
    if zoom.scale == 1 && next.scale > 1 { Haptic.tap(.light) }
    let motion: Animation? = reduceMotion ? nil
      : next.scale == 1 ? .spring(duration: 0.35, bounce: 0.3) : .interactiveSpring(duration: 0.18)
    withAnimation(motion) { zoom = next }
  }

  /// Swiped away: the unseen rest goes too, as if viewed (view once). A light tap says they are gone.
  private func swipedAway() {
    player?.pause()
    let rest = queue.indices.contains(index) ? Array(queue[index...]) : []
    if rest.count > 1 || (rest.count == 1 && seconds == nil) { Haptic.tap(.light) }
    for arrival in rest { shows(arrival) }
    finished()
  }

  private func progress(at date: Date) -> Double {
    guard let seconds, seconds > 0 else { return 0 }
    return min(1, (ran + (since.map { date.timeIntervalSince($0) } ?? 0)) / seconds)
  }

  /// Tapped on or back: gone as if viewed, a video that has not moved too.
  private func leave(to next: Int) {
    if seconds != nil, queue.indices.contains(index) { shows(queue[index]) }
    go(to: next)
  }

  private func go(to next: Int) {
    index = max(0, next)
    seconds = nil
    played = false
    slow = false
    ran = 0
    since = nil
    round += 1
  }

  /// Reported as seen only once it shows (a video: once it moves, `run`): one closed before stays. Past the last: closed.
  private func load() async {
    guard index < queue.count else { return finished() }
    let current = queue[index]
    player?.pause()
    // Only downloaded ones are opened (`FriendList.see`); one still loading is passed by, never waited for.
    guard current.pending == nil else { return go(to: index + 1) }
    guard let video = current.video else {
      player = nil
      full = nil
      ViewerSound.giveBack()  // music goes on while a photo shows (#69)
      if let file = current.file {
        full = await Task.detached(priority: .userInitiated) { Perf.timed("media.viewer.decode") { Self.fitted(file) } }.value
      }
      guard !Task.isCancelled else { return }
      Perf.timed("media.viewer.publish") {
        shows(current)
        seconds = photoSeconds
      }
      return
    }
    let player = Perf.timed("media.viewer.player") { AVPlayer(url: video) }
    player.isMuted = muted
    self.player = player
    soundTrack = false
    let asset = AVURLAsset(url: video)
    let length = (try? await asset.load(.duration).seconds) ?? 0
    let sounds = (try? await asset.loadTracks(withMediaType: .audio))?.isEmpty == false
    guard !Task.isCancelled else { return }
    soundTrack = sounds
    if !ViewerAudio.takes(video: true, soundTrack: sounds, muted: muted) { ViewerSound.giveBack() }
    // A video is 10 s at most (spec 3.2): a longer one, from a sender that ignores it, is cut there. The bar runs over
    // its real length, not the sender's word.
    seconds = length > 0 ? min(length, Self.longestVideo) : photoSeconds
  }

  static let longestVideo = MediaFile.longestVideo + 0.5
  /// So long a video waits for the system to give it the audio, and so long for it to move, in seconds.
  static let audioWait = 1.0, playWait = 4.0

  /// At most 2048 px on the longer side, whatever the sender said (spec 3.2: the receiver checks the bytes).
  nonisolated static func fitted(_ file: URL) -> UIImage? {
    guard let source = CGImageSourceCreateWithURL(file as CFURL, nil) else { return nil }
    let options: [CFString: Any] = [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceThumbnailMaxPixelSize: 2048,
      kCGImageSourceShouldCacheImmediately: true,
    ]
    return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary).map { UIImage(cgImage: $0) }
  }

  private func run() async {
    guard let seconds else { return }
    if held || (away && player != nil) {
      player?.pause()
      if let since { ran += Date.now.timeIntervalSince(since) }
      since = nil
      return
    }
    if ViewerAudio.takes(video: player != nil, soundTrack: soundTrack, muted: muted) {
      // Before it plays, so its first moment is heard with the ringer switch on silent; again after the background.
      // The system can take long (a call, headphones that connect): then it plays without waiting on.
      let (waiting, taken) = AsyncStream.makeStream(of: Never.self)
      ViewerSound.take { taken.finish() }
      let limit = Task { try? await Task.sleep(for: .seconds(Self.audioWait)); taken.finish() }
      for await _ in waiting {}
      limit.cancel()
      guard !Task.isCancelled else { return }
    }
    if let player, !played {
      let moves = await moves(player)
      guard !Task.isCancelled else { return }
      // Not seen: it stays on its bar for another try, and those after it still show.
      guard moves else { return go(to: index + 1) }
      played = true
      shows(queue[index])
    }
    since = .now
    player?.play()
    if let player {
      await runsOut(player, seconds)
    } else {
      try? await Task.sleep(for: .seconds(max(0, seconds - ran)))
    }
    guard !Task.isCancelled else { return }
    go(to: index + 1)
  }

  /// Until its time is over. iOS stops it for a call or as the headphones go: its time stops too, and it goes on by itself
  /// as soon as iOS lets it. One that stands still for no such reason is broken: not waited for.
  private func runsOut(_ player: AVPlayer, _ seconds: Double) async {
    var at = player.currentTime().seconds
    var moved = Date.now
    while !Task.isCancelled {
      let left = seconds - ran - (since.map { Date.now.timeIntervalSince($0) } ?? 0)
      if left <= 0 { return }
      try? await Task.sleep(for: .seconds(min(left, 0.1)))
      guard !Task.isCancelled else { return }
      let now = player.currentTime().seconds
      if now != at {
        at = now
        moved = .now
        if since == nil { since = .now }
      } else if now < seconds - 0.3, Date.now.timeIntervalSince(moved) > 0.3 {
        if let since { ran += max(0, moved.timeIntervalSince(since)) }
        since = nil
        if !interrupted && Date.now.timeIntervalSince(moved) > Self.playWait { return }
        player.play()
      }
    }
  }

  /// Plays it: whether it does, by its own clock.
  private func moves(_ player: AVPlayer) async -> Bool {
    let from = player.currentTime().seconds
    let began = Date.now
    player.play()
    while !Task.isCancelled {
      if player.currentTime().seconds > from { return true }
      let waited = Date.now.timeIntervalSince(began)
      if waited > Self.playWait { return false }
      if waited > 0.4 && !slow { slow = true }
      try? await Task.sleep(for: .milliseconds(20))
    }
    return false
  }
}

/// Content left out of screenshots and screen recordings: hosted in the layer a secure text field draws its text in,
/// which iOS blanks in captures. Where that layer is not found (a later iOS), the content shows as usual.
struct ScreenshotProof<Content: View>: UIViewRepresentable {
  @ViewBuilder var content: () -> Content

  func makeUIView(context: Context) -> UIView {
    let container = UIView()
    container.backgroundColor = .clear
    let host = context.coordinator.host
    host.view.backgroundColor = .clear
    host.view.translatesAutoresizingMaskIntoConstraints = false
    host.safeAreaRegions = []

    let field = UITextField()
    field.isSecureTextEntry = true
    field.isUserInteractionEnabled = false
    field.translatesAutoresizingMaskIntoConstraints = false
    container.addSubview(field)
    pin(field, to: container)
    field.layoutIfNeeded()
    let canvas = field.subviews.first { String(describing: type(of: $0)).contains("Canvas") }
      ?? field.subviews.first
    if let canvas {
      canvas.translatesAutoresizingMaskIntoConstraints = false
      pin(canvas, to: field)
      canvas.addSubview(host.view)
      pin(host.view, to: canvas)
    } else {
      field.removeFromSuperview()
      container.addSubview(host.view)
      pin(host.view, to: container)
    }
    return container
  }

  func updateUIView(_ view: UIView, context: Context) {
    context.coordinator.host.rootView = AnyView(content())
  }

  func makeCoordinator() -> Coordinator { Coordinator(host: UIHostingController(rootView: AnyView(content()))) }

  final class Coordinator {
    let host: UIHostingController<AnyView>
    init(host: UIHostingController<AnyView>) { self.host = host }
  }

  private func pin(_ view: UIView, to parent: UIView) {
    NSLayoutConstraint.activate([
      view.leadingAnchor.constraint(equalTo: parent.leadingAnchor),
      view.trailingAnchor.constraint(equalTo: parent.trailingAnchor),
      view.topAnchor.constraint(equalTo: parent.topAnchor),
      view.bottomAnchor.constraint(equalTo: parent.bottomAnchor),
    ])
  }
}

/// Videos play their sound as Stories do, the ringer switch on silent too: `.playback` while one is heard
/// (`ViewerAudio`), which stops other apps' audio, `.ambient` again after, and theirs goes on. The camera's own session
/// is left as it is.
enum ViewerSound {
  private static let queue = DispatchQueue(label: "yo.viewer-sound", qos: .userInitiated)
  nonisolated(unsafe) private static var switched = false  // only on `queue`

  static func take(_ done: @escaping @Sendable () -> Void = {}) {
    queue.async {
      defer { done() }
      let session = AVAudioSession.sharedInstance()
      guard [.ambient, .soloAmbient].contains(session.category) else { return }
      do {
        try session.setCategory(.playback, mode: .moviePlayback)
        switched = true
        try session.setActive(true)
      } catch { Diagnostics.record(error) }
    }
  }

  static func giveBack() {
    queue.async {
      guard switched else { return }
      switched = false
      let session = AVAudioSession.sharedInstance()
      guard session.category == .playback else { return }  // the camera's meanwhile
      try? session.setActive(false, options: .notifyOthersOnDeactivation)  // music stopped for the video goes on
      try? session.setCategory(.ambient)
    }
  }
}

/// Whether a picture fills the screen or shows whole: one of about the screen's own shape (a phone's portrait photo
/// or video) fills it, losing only its rounded corners; any other shows whole, black above and below or beside.
enum ViewerFit {
  static func fills(_ picture: CGSize, _ screen: CGSize) -> Bool {
    guard picture.width > 0, picture.height > 0, screen.width > 0, screen.height > 0 else { return false }
    let ratio = (picture.width / picture.height) / (screen.width / screen.height)
    return ratio > 0.85 && ratio < 1.18
  }
}

/// A video without controls: filling the screen when its shape is about the screen's, else whole (ViewerFit).
struct PlayerLayer: UIViewRepresentable {
  let player: AVPlayer
  var screen: CGSize = .zero

  func makeUIView(context: Context) -> PlayerView {
    let view = PlayerView()
    view.playerLayer.player = player
    view.playerLayer.videoGravity = .resizeAspect
    return view
  }

  func updateUIView(_ view: PlayerView, context: Context) {
    view.playerLayer.player = player
    let size = player.currentItem?.presentationSize ?? .zero
    view.playerLayer.videoGravity = ViewerFit.fills(size, screen) ? .resizeAspectFill : .resizeAspect
  }

  final class PlayerView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
  }
}
