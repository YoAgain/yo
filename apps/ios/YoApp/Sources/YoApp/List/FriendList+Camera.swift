import PhotosUI
import SwiftUI
import UIKit
import YoCore

extension FriendList {
  var cameraLook: Double {
    let progress = Double(edgeOffset)
    return cameraOn ? 1 - progress : progress
  }

  var navigation: some View {
    GeometryReader { geometry in
      ZStack {
        Color.amethyst.ignoresSafeArea()
        listNavigation
          .environment(\.sharedListColors, true)
          .allowsHitTesting(!edgeActive && !edgeSettling)
      }
      .gesture(CameraEdgePan(
        left: cameraOn != leftHanded,
        enabled: cameraEdgeEnabled,
        touched: {
          if !cameraOn && cameraAuthorized && !cameraCovered { edgePrimed = true }
        },
        released: {
          if edgePrimed { edgePrimed = false }
        },
        changed: { x in
          if !edgeActive {
            #if YO_DEV
            HitchMonitor.shared.scene = "edge wipe"
            #endif
            edgeActive = true
            swiped = nil
          }
          let direction: CGFloat = cameraOn != leftHanded ? 1 : -1
          var transaction = Transaction()
          transaction.disablesAnimations = true
          withTransaction(transaction) {
            edgeOffset = min(1, max(0, x * direction / geometry.size.width))
          }
        }, ended: { x, velocity, cancelled in
          guard edgeActive else { return }
          let direction: CGFloat = cameraOn != leftHanded ? 1 : -1
          let complete = !cancelled && (x * direction > geometry.size.width * 0.4
            || velocity * direction >= 500)
          if complete { Haptic.tap() }
          edgeSettling = true
          withAnimation(reduceMotion ? nil : .easeOut(duration: 0.25), completionCriteria: .removed) {
            edgeOffset = complete ? 1 : 0
          } completion: {
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
              if complete { cameraSwitched(!cameraOn) }
              edgeOffset = 0
              edgeActive = false
              edgeSettling = false
              edgePrimed = false
            }
            HitchScene.event("edge wipe", then: cameraOn ? "camera" : "list")
          }
        }))
    }
    .ignoresSafeArea(.container)
  }

  /// In camera mode what to do, in a glass capsule over the controls.
  var title: some View {
    let said = pickSays
    return HStack(spacing: 8) {
      switch said?.mark {
      case .ring(let part): PickRing(part: part, width: 2.5).controlSize(.small).frame(width: 16, height: 16).accessibilityHidden(true)
      case .warning: Image(systemName: "exclamationmark.triangle.fill").accessibilityHidden(true)
      case nil: EmptyView()
      }
      Text(said?.text ?? (picked.isEmpty ? "Tap or hold a name" : "Tap a name to send selected media"))
        .monospacedDigit()
    }
      .font(.system(size: 15, weight: .semibold))
      .foregroundStyle(.white)
      .lineLimit(1)
      .fixedSize()
      .padding(.horizontal, 18)
      .frame(height: Metrics.titleHeight)
      .glassEffect(.regular, in: .capsule)
      .contentShape(.capsule)
      .onTapGesture { for one in picked where one.step == .failed || one.isQuiet { one.again() } }
      .allowsHitTesting(said?.again == true)  // else the bars under it still take photos
      .accessibilityAddTraits(said?.again == true ? .isButton : [])
      .transition(.opacity.combined(with: .scale(scale: 0.9)))
  }

  @ViewBuilder var cameraBackdrop: some View {
    if cameraOn, picked.count > 1 {
      GeometryReader { geometry in
        let columns = picked.count <= 4 ? 2 : 3
        let rows = (picked.count + columns - 1) / columns
        let side = max(0, min((geometry.size.width - CGFloat(columns - 1)) / CGFloat(columns),
          (geometry.size.height - CGFloat(rows - 1)) / CGFloat(rows)))
        VStack(spacing: 1) {
          ForEach(0..<rows, id: \.self) { row in
            HStack(spacing: 1) {
              ForEach(0..<columns, id: \.self) { column in
                let index = row * columns + column
                if index < picked.count {
                  tile(picked[index], ofSeveral: true)
                    .frame(width: side, height: side)
                    .clipped()
                } else {
                  Color.black.frame(width: side, height: side)
                }
              }
            }
          }
        }
        .frame(width: geometry.size.width, height: geometry.size.height)
      }
      .background(.black)
    } else if cameraOn, let item = picked.first {
      tile(item)
    } else {
      CameraPreview(camera: camera)
    }
  }

  /// Its picture as soon as there is one. Names lie over it, so no sign on it: the hint has that. Of several, one that
  /// still comes fills with light from below, one that did not come is red.
  private func tile(_ pick: Pick, ofSeveral: Bool = false) -> some View {
    Color.black
      .overlay { if let image = pick.image { Image(uiImage: image).resizable().scaledToFill() } }
      .overlay {
        if ofSeveral {
          switch pick.step {
          case .coming(let progress):
            ZStack(alignment: .bottom) {
              Color.white.opacity(0.15)
              Color.white.opacity(0.3).scaleEffect(y: progress.fraction ?? 0, anchor: .bottom)
                .animation(.linear(duration: 0.2), value: progress.fraction)
            }
          case .failed: Color.red.opacity(0.55)
          case .ready, .dropped: EmptyView()
          }
        }
      }
  }

  @ViewBuilder var leadingControl: some View {
    ZStack {
      settingsButton.opacity(cameraOn ? 0 : 1).allowsHitTesting(!cameraOn).accessibilityHidden(cameraOn)
      if cameraOn || cameraPrepared {
        Button {
          if recordingFor == nil { libraryOpen = true }
        } label: {
          Label("Photo Library", systemImage: "photo.on.rectangle")
        }
        .opacity(cameraOn ? 1 : 0).allowsHitTesting(cameraOn).accessibilityHidden(!cameraOn)
      }
    }
    .frame(width: Self.barButton, height: Self.barButton)
  }

  /// The bar gives a button more room beside its label than above it, the more the larger the text: the Yo button came out
  /// oval (52 × 48), at the largest text the camera button too. Of a fixed size both are round (dev/sim/round_buttons.py).
  private static let barButton: CGFloat = 38

  /// A symbol as the bar draws it at the usual text size. By its name alone the bar enlarges it with the text, past any
  /// frame around it.
  private static func barSymbol(_ name: String) -> UIImage {
    UIImage(systemName: name, withConfiguration: UIImage.SymbolConfiguration(pointSize: 17, weight: .medium, scale: .large))
      ?? UIImage()
  }

  /// Media from the library chosen (loading or here): the taps send it, the camera's own controls are gone.
  var selecting: Bool { !picked.isEmpty }

  /// A sheet over the list (Settings and what opens from it, New Group, members): the camera does not open under it.
  var sheetUp: Bool { settings || newGroup || invite || membersOf != nil }

  /// Anything covering the live camera or replacing its preview: the capture session pauses while any of these is active.
  var cameraCovered: Bool {
    libraryOpen
      || selecting
      || videoTrim != nil
      || viewing != nil
      || sheetUp
      || AccountAlert.content(accounts) != nil
  }

  /// Returning from the background after more than 30 s closes camera mode; do not flash the session on first.
  var cameraTimedOut: Bool {
    if let away = leftAt, Date.now.timeIntervalSince(away) > 30 { return true }
    return false
  }

  /// Whether the edge swipe gesture can start a camera transition right now.
  var cameraEdgeEnabled: Bool {
    !edgeSettling
      && viewing == nil
      && recordingFor == nil
      && !sheetUp
      && linking == nil
      && !libraryOpen
      && videoTrim == nil
      && scenePhase == .active
      && AccountAlert.content(accounts) == nil
  }

  /// The single source of truth for whether `Camera`'s capture session should be running.
  var cameraShouldRun: Bool {
    listVisible
      && scenePhase == .active
      && cameraAuthorized
      && !cameraAuthorizing
      && !cameraTimedOut
      && !cameraCovered
      && (cameraOn || edgeActive || edgePrimed)
  }

  func syncCamera() {
    camera.setRunning(cameraShouldRun)
  }

  var flipButton: some View {
    Button {
      Haptic.tap(.light)
      camera.flip()
      Task { await readZooms() }
    } label: { Label("Switch Camera", systemImage: "arrow.triangle.2.circlepath") }
  }

  var cameraButton: some View {
    Button {
      // At once, no wipe from the side.
      var transaction = Transaction()
      transaction.disablesAnimations = true
      withTransaction(transaction) {
        // Closed in one press, with media picked or not; the selection goes with it.
        if cameraOn && selecting {
          let before = picked
          picked = []
          for one in before { one.shown = false }
          cameraSwitched(false)
        } else if cameraOn || (!sheetUp && viewing == nil && videoTrim == nil) { cameraSwitched(!cameraOn) }
      }
    } label: {
      Label {
        Text(cameraOn ? "Close Camera" : "Camera")
      } icon: {
        Image(uiImage: Self.barSymbol(cameraOn ? "xmark" : "camera.fill"))
      }
    }
    .font(.system(size: 30))
    .background {
      if cameraPrepared { Image(systemName: "xmark").font(.system(size: 30)).hidden() }
    }
    .frame(width: Self.barButton, height: Self.barButton)
  }

  func openCamera(generation: Int) async {
    let refusedBefore = Camera.refused
    _ = Self.outgoingThumbnailQueue  // enqueue decode warm-up before camera startup/capture
    // The microphone is asked too where the camera was allowed before videos had sound.
    if Camera.authorized, !Camera.microphoneUndecided {
      cameraAuthorized = true
      cameraAuthorizing = false
      syncCamera()
    } else {
      let allowed = await Camera.allowed()
      guard !Task.isCancelled, cameraSwitchGeneration == generation else { return }
      cameraAuthorized = Camera.authorized
      cameraAuthorizing = false
      if allowed {
        syncCamera()
      } else {
        if cameraOn {
          cameraSwitched(false)
          // Turned off in Settings before: say so (it closed without a word). A "Don't Allow" just given is respected.
          cameraRefused = refusedBefore
        }
        return
      }
    }
    guard !Task.isCancelled, cameraSwitchGeneration == generation, cameraOn else { return }
    await readZooms()
  }

  func readZooms() async {
    zooms = await camera.zoomChoices()
    zoomMost = await camera.zoomMost()
    zoom = 1
  }

  /// The picker closed with `results`, in the order they were chosen. Each is there at once and loads by itself; one
  /// chosen before and still checked stays as it is.
  func chosen(_ results: [PHPickerResult]) {
    libraryOpen = false
    // Closed without a change: Photos names what was checked, without its files.
    if results.isEmpty && picked.isEmpty { return }
    Perf.mark("pick.start \(results.count)")
    let before = picked
    let now = results.map { result in
      before.first { $0.asset != nil && $0.asset == result.assetIdentifier }
        ?? pick(PickSource(result.itemProvider), result.assetIdentifier)
    }
    picked = now
    for one in before where !now.contains(where: { $0 === one }) { one.shown = false }
  }

  private func pick(_ source: PickSource, _ asset: String?) -> Pick {
    let one = Pick(source, asset: asset, free: { trimmerFits }, trim: { url in
      await VideoTrim.run(url) { videoTrim = $0 }
    }, refuse: { problem = ($0.text, "") })
    one.changed = { pickChanged($0) }
    Task {
      // Left out: gone from the screen; the last one, and the live camera resumes.
      if await one.ended() == .dropped { picked.removeAll { $0 === one } }
      if !picked.isEmpty, picked.allSatisfy({ $0.step == .ready }) { Perf.mark("pick.ready \(picked.count)") }
    }
    return one
  }

  /// The picker is closed for good, and nothing else is open.
  private var trimmerFits: Bool {
    let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
      .filter { $0.activationState == .foregroundActive }
    return !scenes.isEmpty
      && scenes.flatMap(\.windows).allSatisfy { $0.rootViewController?.presentedViewController == nil }
  }

  /// What the hint cannot say with the camera closed: one that a bar waits for stopped moving.
  private func pickChanged(_ pick: Pick) {
    if pick.isQuiet, pick.wanted > 0, !cameraOn || !pick.shown {
      Problems.shared.say(PickWords.stillLoading, stays: true) {
        Problems.shared.unsay(PickWords.stillLoading)
        pick.again()
      }
    } else if !pick.isQuiet {
      Problems.shared.unsay(PickWords.stillLoading)
    }
  }

  var pickSays: PickWords.Said? { PickWords.of(picked.map { (one: $0.word, video: $0.isVideo) }) }

  func cameraSwitched(_ on: Bool) {
    cameraSwitchGeneration += 1
    let generation = cameraSwitchGeneration
    cameraSwitchTask?.cancel()
    cameraSwitchTask = nil
    cameraOn = on
    // A list at its top stays there: the first bar never moves on the switch.
    if !scrolled {
      var instant = Transaction(); instant.disablesAnimations = true
      withTransaction(instant) { position.scrollTo(edge: .top) }
    }
    if on { hintNeeded = true }
    HitchScene.event("edge wipe", then: on ? "camera" : "list")
    publish(listModel.camera(now: listNow, on: on))
    if !on {
      cameraAuthorizing = false
      libraryOpen = false
      sightings.reset()  // a code still held up asks again at the next opening
      // Only the session closes: selection and pending batches stay until Clear Selection or Undo.
      if recordingFor != nil {  // a hold the camera closed under: no video waits
        recordingChanged(nil)
        Task {
          if case .file(let file) = await camera.stopVideo() { Task.detached(priority: .utility) { try? FileManager.default.removeItem(at: file) } }
          flushRise()
        }
      }
      syncCamera()
    } else {
      if !Camera.authorized || Camera.microphoneUndecided { cameraAuthorizing = true }
      cameraSwitchTask = Task { await openCamera(generation: generation) }
    }
  }
}

/// The camera's zoom: a glass circle with the factor ("1×"); each tap the next choice. Hidden with one choice.
struct CameraZoom: View {
  let choices: [Double]
  @Binding var chosen: Double
  /// Under a pinch the number follows the fingers at once (no rolling digits).
  var pinching = false
  /// Under a pinch at most twenty updates a second, as the Camera app; the last one always lands.
  @State private var shown: Double?
  @State private var shownAt = Date.distantPast

  var body: some View {
    if choices.count > 1 {
      Button {
        Haptic.tap(.light)
        let next = choices.first { $0 > chosen + 0.001 } ?? choices[0]
        withAnimation(.snappy(duration: 0.2)) { chosen = next }
      } label: {
        Text(Self.label(pinching ? (shown ?? chosen) : chosen) + "×")
          .font(.system(size: 13, weight: .bold).monospacedDigit())
          .foregroundStyle(.white)
          .contentTransition(pinching ? .identity : .numericText())
          .transaction { if pinching { $0.animation = nil } }
          // A fixed square, so the glass stays a circle whatever the number ("1.7×" shrinks to fit).
          .lineLimit(1)
          .minimumScaleFactor(0.8)
          .padding(6)
          .frame(width: 44, height: 44)
          .glassEffect(.regular.interactive(), in: .circle)
          .contentShape(.circle)
      }
      .onChange(of: chosen) {
        guard pinching else { shown = nil; return }
        if Date.now.timeIntervalSince(shownAt) >= 0.05 { shown = chosen; shownAt = .now }
      }
      .onChange(of: pinching) { if !pinching { shown = nil } }
      .accessibilityLabel("Zoom \(Self.label(chosen))×")
      .accessibilityHint("Changes the zoom")
      .buttonStyle(.plain)
      .transition(.opacity)
    }
  }

  /// "0.5", "1", "2", "2.5": no ".0".
  static func label(_ choice: Double) -> String {
    choice == choice.rounded() ? String(Int(choice)) : String(format: "%.1f", choice)
  }
}
