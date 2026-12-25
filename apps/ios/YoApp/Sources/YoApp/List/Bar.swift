import SwiftUI
import UIKit
import YoCore

enum ListMotion {
  static let expansion = Animation.spring(duration: 0.35, bounce: 0)
  static let flight = Animation.spring(duration: 0.35, bounce: 0.16)
}

/// A finger on a bar's photos: down (they show at once), then a short tap (they run on) or let go after holding.
/// `moved`: where the held finger is (screen points) and the bar's lower edge; drawn below it, the picture zooms.
enum ThumbnailTouch {
  case down, tapped, released
  case moved(CGPoint, barBottom: Double)
}

/// A friend's bar, reading its own `Bars.Bar`, so a tap redraws this bar alone.
struct LiveBar: View, @MainActor Equatable {
  // Closures reach live State; the observable row object redraws its own bar, so parent updates reuse unchanged bars.
  static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.friend.key == rhs.friend.key
      && lhs.friend.name == rhs.friend.name && lhs.friend.color == rhs.friend.color
      && lhs.friend.user == rhs.friend.user && lhs.friend.group == rhs.friend.group
      && lhs.friend.blocked == rhs.friend.blocked && lhs.friend.gone == rhs.friend.gone
      && lhs.friend.keyChanged == rhs.friend.keyChanged && lhs.friend.request == rhs.friend.request
      && lhs.friend.bot == rhs.friend.bot
      && lhs.friend.undoFirst == rhs.friend.undoFirst && lhs.friend.undoSeconds == rhs.friend.undoSeconds
      && lhs.bar === rhs.bar
      && lhs.landing === rhs.landing && lhs.color == rhs.color && lhs.recording == rhs.recording
      && lhs.cameraOn == rhs.cameraOn
      && lhs.media == rhs.media && lhs.hint == rhs.hint && (lhs.hold == nil) == (rhs.hold == nil)
  }

  let friend: Friend
  let bar: FriendList.Bars.Bar
  let color: Color
  let cameraOn: Bool
  let recording: Bool
  let stop: () -> Void
  let media: [Arrival]
  let landing: FriendList.LandingSlot
  private var yo: FriendList.Landing? { landing.value }
  let hint: String?
  let hold: ((Bool, CGPoint?) -> Void)?
  let cancelHold: () -> Void
  var holdDrag: (CGFloat, CGRect, CGFloat) -> Void = { _, _, _ in }
  let press: (Bool) -> Void
  let touched: (CGFloat) -> Void
  let flyBegan: (UUID) -> Void
  let view: (ThumbnailTouch) -> Void
  let action: (CGPoint?) -> Void

  var body: some View {
    let coming = bar.coming.map(\.pick)
    // Tapped before Photos delivered it: it says "Sending" as an upload does, unless there is something else to say.
    let sends = !coming.isEmpty && bar.outgoing.isEmpty && bar.sendingBatch == nil && !bar.hasNotice
    let title = sends
      ? productSendWords(mark: productMediaSign(kind: coming.contains { $0.isVideo } ? .video : .photo), sending: true, lang: .english)
      : title
    let isName = isName && !sends
    RowButton(
      // A request shows only "Yo Request from X": no count, no photo, not even its 📷 (what spam aims at).
      title, count: friend.request ? 0 : count, color: color, cameraOn: cameraOn, recording: recording,
      outgoing: bar.outgoing.isEmpty ? (bar.sendingBatch?.items ?? bar.sentStack).last?.started
        : (bar.countdownStarted ?? .distantFuture),
      outgoingItems: bar.outgoing.isEmpty ? (bar.sendingBatch?.items ?? bar.sentStack) : bar.outgoing,
      undoAvailable: !bar.outgoing.isEmpty, sending: bar.sendingBatch != nil, sendSeconds: bar.seconds, coming: coming, stop: stop,
      media: friend.request ? [] : media, mediaMarkCount: bar.modelMarkCount, mediaSign: bar.modelMediaSign, yo: friend.request ? nil : yo, hint: hint, hold: hold, cancelHold: cancelHold, holdDrag: holdDrag, press: press, touched: touched, flyBegan: flyBegan, view: view, faded: friend.gone && !bar.hasNotice,
      // A request's line brings its own "#" ("Yo Request: #FAMILIE") and is shown whole, smaller where it must be.
      icon: friend.group != nil && isName ? "person.3.fill" : nil,
      bot: friend.bot && isName, line: friend.request ? .title : bar.modelLine,
      action: action)
      // Gone: still their name (whose bar it is), faded; a tap says "Not on Yo".
      .accessibilityValue(friend.gone ? productText(text: .notOnYo, lang: .english) : "")
  }

  private var title: String { bar.modelTitle.isEmpty ? friend.name : bar.modelTitle }
  /// It says their name, not a request or "Not Sent", "Group Is Empty": only that gets the "#" or "/" (as Android's
  /// `rowTitle`).
  private var isName: Bool { !friend.request && title == friend.name }
  private var count: Int { bar.modelCount }
}

/// The slot keeps its identity even while empty; the resting stack survives each new flight.
private struct OutgoingThumbnailSlot: View {
  let item: FriendList.Outgoing?
  let destination: CGPoint
  let fallbackOrigin: CGPoint
  var coordinateOrigin: CGPoint = .zero
  var side: CGFloat = 28
  let began: (UUID) -> Void
  @State private var restingImage: UIImage?
  @State private var restingVideo = false

  var body: some View {
    let top = destination
    ZStack {
      Group {
        if let restingImage { Image(uiImage: restingImage).resizable().scaledToFill() }
        else { Color.clear }
      }
        .frame(width: side, height: side).clipped()
        .overlay { VideoPlayGlyph(visible: restingVideo, side: side) }
        .position(top)
        .opacity(item == nil || restingImage == nil ? 0 : 1)
      if let item, let image = item.thumbnail {
        OutgoingThumbnail(image: image, video: item.text.contains(productMediaSign(kind: .video)), destination: top,
          origin: item.origin.map { CGPoint(x: $0.x - coordinateOrigin.x, y: $0.y - coordinateOrigin.y) } ?? fallbackOrigin, side: side, began: {
            Perf.mark("thumb.fly.start")
            began(item.id)
          })
          .id(item.id)
          .transition(.identity)
      }
    }
    .onChange(of: item, initial: true) { old, new in
      if old?.id != new?.id {
        if new == nil { restingImage = nil }
        else if let thumbnail = old?.thumbnail { restingImage = thumbnail; restingVideo = old?.text.contains(productMediaSign(kind: .video)) == true }
      }
    }
  }
}

/// A captured item flies once from the finger, then rests on top of the stack.
private struct OutgoingThumbnail: View {
  @Environment(\.rowMetrics) private var rowMetrics
  let image: UIImage
  var video = false
  let destination: CGPoint
  let origin: CGPoint
  var side: CGFloat = 28
  let began: () -> Void
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var landed = false

  var body: some View {
    let resting = landed || reduceMotion
    Image(uiImage: image)
      .resizable()
      .scaledToFill()
      .frame(width: side, height: side)
      .clipped()
      .overlay { VideoPlayGlyph(visible: video, side: side) }
      .scaleEffect(resting ? 1 : rowMetrics.height * 0.6 / side)
      .position(resting ? destination : origin)
      .opacity(reduceMotion && !landed ? 0 : 1)
      .task {
        withAnimation(reduceMotion ? .easeOut(duration: 0.18) : ListMotion.flight) {
          landed = true
        }
        began()
      }
  }
}

/// One friend's bar: tap to send. With `hold`, holding is reported as well (true when held long enough, false when let
/// go): camera mode records a video with it. A finger on the photos' thumbnail is reported through `view`.
struct RowButton: View {
  @Environment(\.rowMetrics) private var rowMetrics
  let title: String
  /// How many sends the words count ("Sent 3× Yo!").
  var count = 1
  let color: Color
  var cameraOn = false
  var recording = false
  /// When the newest photo or video on its way out started; its ring closes in `sendSeconds`, a tap on it undoes.
  var outgoing: Date?
  var outgoingItems: [FriendList.Outgoing] = []
  var undoAvailable = true
  /// What is on its way out is not at the hub yet, its undo time over or not.
  var sending = false
  var sendSeconds = FriendList.sendDelay
  /// Tapped, and still on its way out of Photos; the same tap undoes it.
  var coming: [Pick] = []
  var stop: () -> Void = {}
  var mediaMarkCount = 0
  var mediaSign = ""
  var media: [Arrival] = []
  var yo: FriendList.Landing?
  private static let fade = FriendList.yoSeconds - FriendList.yoSolidSeconds
  var hint: String?
  var hold: ((Bool, CGPoint?) -> Void)?
  var cancelHold: () -> Void = {}
  /// Filming: the held finger drawn out of the bar (where it is, the bar, the window's height) zooms the camera.
  var holdDrag: (CGFloat, CGRect, CGFloat) -> Void = { _, _, _ in }
  var press: (Bool) -> Void = { _ in }
  /// Where on the screen a finger came down on the bar.
  var touched: (CGFloat) -> Void = { _ in }
  var flyBegan: (UUID) -> Void = { _ in }
  var view: (ThumbnailTouch) -> Void = { _ in }
  var faded = false
  /// A group's bar: its sign beside the name.
  var icon: String?
  /// A bot's bar: one "/" before its name ("/PING").
  var bot = false
  /// What the bar's one line tells (the core's `ListLine`): the title, or the Yos that came after it. A bar never
  /// grows; a group's senders share it in two small lines.
  var line: ListLine = .title
  let action: (CGPoint?) -> Void
  @State private var stationaryTouch = BarTouchGate()
  @State private var touchOrigin: CGPoint?
  @State private var holdOrigin: CGPoint?
  @State private var touchSpace = UUID()
  @State private var shutterDown = false
  @State private var holding = false
  @State private var viewing = false
  @State private var touchedAt = Date.distantPast
  /// The sign's middle on the screen: the bar's lower edge is half a row below it.
  @State private var signMiddle = 0.0
  @State private var recordingByAction = false
  @AppStorage(SettingKey.leftHanded) private var leftHanded = false

  init(
    _ title: String, count: Int = 1, color: Color, cameraOn: Bool = false, recording: Bool = false, outgoing: Date? = nil,
    outgoingItems: [FriendList.Outgoing] = [], undoAvailable: Bool = true, sending: Bool = false,
    sendSeconds: Double = FriendList.sendDelay, coming: [Pick] = [], stop: @escaping () -> Void = {},
    media: [Arrival] = [], mediaMarkCount: Int = 0, mediaSign: String = "", yo: FriendList.Landing? = nil, hint: String? = nil, hold: ((Bool, CGPoint?) -> Void)? = nil, cancelHold: @escaping () -> Void = {}, holdDrag: @escaping (CGFloat, CGRect, CGFloat) -> Void = { _, _, _ in }, press: @escaping (Bool) -> Void = { _ in }, touched: @escaping (CGFloat) -> Void = { _ in }, flyBegan: @escaping (UUID) -> Void = { _ in },
    view: @escaping (ThumbnailTouch) -> Void = { _ in }, faded: Bool = false, icon: String? = nil,
    bot: Bool = false, line: ListLine = .title, action: @escaping (CGPoint?) -> Void
  ) {
    self.icon = icon
    self.bot = bot
    self.line = line
    self.title = title
    self.count = count
    self.color = color
    self.cameraOn = cameraOn
    self.recording = recording
    self.outgoing = outgoing
    self.outgoingItems = outgoingItems
    self.undoAvailable = undoAvailable
    self.sending = sending
    self.sendSeconds = sendSeconds
    self.coming = coming
    self.stop = stop
    self.media = media
    self.mediaMarkCount = mediaMarkCount
    self.mediaSign = mediaSign
    self.yo = yo
    self.hint = hint
    self.hold = hold
    self.cancelHold = cancelHold
    self.holdDrag = holdDrag
    self.press = press
    self.touched = touched
    self.flyBegan = flyBegan
    self.view = view
    self.faded = faded
    self.action = action
  }

  var body: some View {
    ZStack(alignment: leftHanded ? .trailing : .leading) {
      // One button and label subtree across camera changes: stacks and flights keep their state.
      Button {
        guard stationaryTouch.isStationary, !cameraOn || !holding else { return }
        action(touchOrigin)
        touchOrigin = nil
      } label: { label }
      .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { stationaryTouch.frame = $0 }
      .buttonStyle(BarPress(cameraOn: cameraOn, touchDown: shutterDown, press: press))
      .disabled(!cameraOn && viewing)
      .accessibilityHint(hint ?? "")
      .accessibilityActions {
        if cameraOn && hold != nil {
          Button(recordingByAction ? "Stop and Send Video" : "Record Video") {
            recordingByAction.toggle()
            hold?(recordingByAction, nil)
          }
        }
      }
      .gesture(BarTouchObserver(gate: stationaryTouch, held: { down in
        guard let hold else { return }
        if down {
          guard stationaryTouch.isStationary else { return }
          holding = true
          holdOrigin = touchOrigin
          hold(true, holdOrigin)
        } else if holding {
          hold(false, holdOrigin)  // the finger lifted: moving while recording never cancels the video
          touchOrigin = nil
          Task {
            try? await Task.sleep(for: .milliseconds(300))
            holding = false
          }
        }
      }, observesHold: hold != nil, spareControls: cameraOn, pressed: { down in
        if down { touched(stationaryTouch.origin.y) }
        if cameraOn { shutterDown = down }
      }, dragged: { y, bar, height in
        if holding { holdDrag(y, bar, height) }
      }) {
        touchOrigin = nil
        press(false)
        if holding {
          cancelHold()
          holding = false
        }
      })
      // Where the finger touched, for the photo's flight: a tap gesture, never a drag (a zero-distance drag on every bar
      // took the list's pan, and the list no longer scrolled).
      .simultaneousGesture(
        SpatialTapGesture(coordinateSpace: .named(touchSpace))
          .onEnded { value in touchOrigin = value.location }
      )
      .coordinateSpace(name: touchSpace)
      // What takes its own touches (the photo sign) lies over the bar: Buttons in a Button do not work.
      .overlay {
        line(touchable: true)
          // Received media stays visible; camera taps and holds reach the shutter underneath.
          .allowsHitTesting(!cameraOn)
          .accessibilityHidden(cameraOn)
      }
      // The undo ring, away from where the bar is tapped (a tap more is another photo, never an undo). A sibling of
      // the button, so its gestures and style cannot replace the stack's flight or countdown.
      if !coming.isEmpty, outgoing == nil || !undoAvailable {
        comingRing
          .padding(leftHanded ? .trailing : .leading, BarRow.margin)
          .frame(height: rowMetrics.height)
      } else if let outgoing {
        undoRing(since: outgoing)
          .padding(leftHanded ? .trailing : .leading, BarRow.margin)
          .frame(height: rowMetrics.height)
      }
    }
  }

  /// The friend's colour from edge to edge, the name large in the middle, red while recording.
  private var label: some View {
    line(touchable: false)
      .frame(maxWidth: .infinity, minHeight: rowMetrics.height)
      .background {
        ZStack(alignment: .leading) {
          // Pressed in camera mode: more see-through (the shutter's flash), also while recording.
          Color.clear.modifier(ListColor(color: color, pressed: cameraOn && (shutterDown || recording)))
          if recording { RecordingFill(seconds: MediaFile.longestVideo, fromRight: leftHanded) }
        }
      }
      .contentShape(.rect)
  }

  /// The bar's words, each line in the middle (BarRow). Drawn twice: the words in the bar, over it the photo sign.
  private func line(touchable: Bool) -> some View {
    Group {
      if touchable { signLayer } else { words }
    }
    .font(.yo(rowMetrics.font))  // counts held still by SteadyText
    .foregroundStyle(.white)
    .animation(nil, value: title)  // other words stand in their place at once
    // A new count ("10×" to "11×") swaps in one frame, no crossfade of the old digits under the new.
    .contentTransition(.identity)
    .animation(nil, value: count)
    .animation(nil, value: receivedCount)
  }

  private var hasSign: Bool { !media.isEmpty && !mediaSign.isEmpty }
  /// The Yos that came after the last send, until they are over (then the name again, never the older send).
  private var received: Bool { line != .title }
  /// Who the line names: the friend, in a group its one sender.
  private var from: String {
    if case .arrival(_, let name) = line { return name }
    return ""
  }
  /// The core counts them (photos waiting count as Yos).
  private var receivedCount: Int {
    if case .arrival(let count, _) = line { return max(1, Int(count), media.count) }
    return 1
  }

  /// Room kept at the bar's sides: the outgoing thumbnail on its side (every line), the photo sign on its.
  private func room(sign: Bool) -> (lead: CGFloat, trail: CGFloat) {
    let thumb = outgoing == nil && coming.isEmpty ? BarRow.margin : BarRow.margin + Self.ring + 12
    let end = sign ? BarRow.margin + signSide + 8 : BarRow.margin
    return leftHanded ? (end, thumb) : (thumb, end)
  }

  private var words: some View {
    Group {
      if received {
        receivedRow
      } else {
        let room = room(sign: hasSign)
        // A group's sign only beside its name: "Sent 5× Yo!" has the room to itself.
        let groupSign = title == BarSendText.sentYo ? nil : icon
        // A group: one "#" as part of its name ("#Hey"), in the name's own font (usernames can't hold "#" or "@").
        TitleWords(text: title == BarSendText.sentYo
          ? productSendWords(mark: productCounted(count: Int64(count)), sending: sending, lang: .english)
          : listBarTitle(name: title, group: groupSign != nil, bot: bot), lead: room.lead, trail: room.trail)
      }
    }
    .opacity(faded ? 0.55 : 1)
  }

  private var receivedRow: some View {
    let room = room(sign: hasSign)
    return Group {
      if case .senders(let senders) = line {
        SenderFlow(senders: senders, lead: room.lead, trail: room.trail)
      } else {
        ArrivalWords(count: receivedCount, name: from, lead: room.lead, trail: room.trail)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(media.isEmpty
          ? "\(receivedCount == 1 ? "Yo" : "\(receivedCount) Yos") from \(from)"
          : (media.count == 1 ? "Yo with a photo or video from \(from)"
            : "\(media.count) Yos with photos or videos from \(from)"))
      }
    }
    // A plain Yo fades out; photos and videos stay until seen.
    .modifier(ClockFade(since: media.isEmpty ? yo?.fading : nil, seconds: Self.fade,
      paused: media.isEmpty && (yo?.paused ?? false), elapsed: media.isEmpty ? (yo?.fadeElapsed ?? 0) : 0))
  }

  private var signLayer: some View {
    VStack(spacing: 0) {
      HStack(spacing: 0) {
        if !leftHanded { Spacer(minLength: 0) }
        if hasSign { sign }
        if leftHanded { Spacer(minLength: 0) }
      }
      .padding(.horizontal, BarRow.margin)
      .frame(height: rowMetrics.height)
      Spacer(minLength: 0)
    }
    .frame(maxHeight: .infinity, alignment: .top)
    .animation(nil, value: media.isEmpty)
  }

  private static let ring = 56.0
  private var signSide: CGFloat { 40 * rowMetrics.fontScale }  // the sign at the words' own size

  /// Nothing downloaded yet: the sign shows it loading, and a finger on it opens nothing (`FriendList.see`).
  private var loading: Bool { !media.isEmpty && media.allSatisfy { $0.pending != nil } }

  /// "📷" or "🎥" while media waits unseen: a finger on it shows them; only the sign takes the touch.
  @ViewBuilder private var sign: some View {
    if !mediaSign.isEmpty {
      Text(mediaSign)
        .font(.system(size: rowMetrics.font))  // as tall as the words
        .opacity(loading ? 0.35 : 1)
        .overlay { if loading { ProgressView().controlSize(.small).tint(.white) } }
        .frame(width: signSide, height: signSide)
        .scaleEffect(viewing ? 0.88 : 1)
        .contentShape(.rect.inset(by: -10))  // easy to hit
        .onGeometryChange(for: Double.self) { $0.frame(in: .global).midY } action: { signMiddle = $0 }
        .highPriorityGesture(
          DragGesture(minimumDistance: 0, coordinateSpace: .global)
            .onChanged { drag in
              if !viewing {
                viewing = true
                touchedAt = .now
                view(.down)
              } else {
                view(.moved(drag.location, barBottom: signMiddle + rowMetrics.height / 2))
              }
            }
            .onEnded { _ in
              viewing = false
              view(Date.now.timeIntervalSince(touchedAt) < 0.35 ? .tapped : .released)
            }
        )
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel(media.count == 1 ? "1 photo or video" : "\(media.count) photos or videos")
        .accessibilityValue(loading ? "Loading" : "")
        .accessibilityAction { view(.down); view(.tapped) }  // opens them, running to the end
        .transition(.scale.combined(with: .opacity))
    }
  }

  /// What still comes out of Photos: its picture where there is one, over it how far it is. A tap calls it off.
  private var comingRing: some View {
    Button(action: stop) {
      ZStack {
        if let image = coming.last(where: { $0.thumbnail != nil })?.thumbnail {
          Image(uiImage: image).resizable().scaledToFill().frame(width: Self.ring, height: Self.ring).clipped()
          Color.black.opacity(0.35)
        }
        if case .coming(let progress)? = coming.first(where: \.isComing)?.step {
          PickRing(part: progress.fraction).padding(6)
        }
      }
      .foregroundStyle(.white)
      .frame(width: Self.ring, height: Self.ring)
    }
    .buttonStyle(.plain)
    .contentShape(.rect.inset(by: -12))
    .accessibilityLabel("Undo Send")
    .accessibilityValue("Loading from Photos")
    .transition(.scale.combined(with: .opacity))
  }

  /// A ring closing like an upload (a photo stack with a line under it instead); a tap undoes the send.
  private func undoRing(since start: Date) -> some View {
    Button(action: stop) {
      TimelineView(.animation(minimumInterval: 1.0 / 120)) { timeline in
        let done = min(1, max(0, timeline.date.timeIntervalSince(start) / max(0.001, sendSeconds)))
        ZStack {
          if outgoingItems.contains(where: { productMediaKind(label: $0.text) != .yo }) {
            GeometryReader { geometry in
              OutgoingThumbnailSlot(
                item: outgoingItems.last(where: { $0.thumbnail != nil }),
                destination: CGPoint(x: Self.ring / 2, y: Self.ring / 2),
                fallbackOrigin: CGPoint(x: Self.ring / 2, y: Self.ring / 2),
                coordinateOrigin: geometry.frame(in: .named(touchSpace)).origin,
                side: Self.ring, began: flyBegan)
            }
            .clipShape(Rectangle())  // square, like the bars: no rounded corners in the list
            Rectangle().fill(.white)
              .frame(width: Self.ring * (1 - done), height: 3)
              .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
              .offset(y: 3)  // right under the photo, touching it
          } else {
          Circle().stroke(.white.opacity(0.35), lineWidth: 3)
          Circle()
            .trim(from: 0, to: 1 - done)
            .stroke(.white, style: StrokeStyle(lineWidth: 3, lineCap: .round))
            .rotationEffect(.degrees(-90))
          Image(systemName: "arrow.uturn.backward").font(.system(size: 18, weight: .heavy))
          }
        }
        .foregroundStyle(.white)
        .frame(width: Self.ring, height: Self.ring)
      }
      .transaction { $0.animation = nil }
    }
    .buttonStyle(.plain)
    .contentShape(.rect.inset(by: -12))
    .disabled(!undoAvailable)
    .accessibilityLabel(undoAvailable ? "Undo Send" : productText(text: .sending, lang: .english))
    .transition(.scale.combined(with: .opacity))
  }
}

/// Recording: red grows from the bar's leading edge, reaching the other edge at the longest video.
struct RecordingFill: View {
  let seconds: Double
  var fromRight = false
  @State private var start = Date.now

  var body: some View {
    TimelineView(.animation(minimumInterval: 1.0 / 120)) { context in
      let elapsed = context.date.timeIntervalSince(start)
      Canvas { context, size in
        let width = size.width * min(1, elapsed / seconds)
        let x = fromRight ? size.width - width : 0
        context.fill(Path(CGRect(x: x, y: 0, width: width, height: size.height)), with: .color(.alizarin.opacity(0.85)))
      }
    }
    .allowsHitTesting(false)
    .accessibilityHidden(true)
  }
}

/// One style in both modes keeps the label alive across camera changes.
private struct BarPress: ButtonStyle {
  let cameraOn: Bool
  let touchDown: Bool
  let press: (Bool) -> Void

  func makeBody(configuration: Configuration) -> some View {
    let pressed = cameraOn ? touchDown : configuration.isPressed
    // In camera mode no press look: the colour plane goes see-through under the finger (ListColor's `pressed`).
    configuration.label
      // In the list a quick, light flash.
      .overlay(.white.opacity(!cameraOn && configuration.isPressed ? 0.18 : 0))
      .animation(.easeOut(duration: 0.15), value: configuration.isPressed)
      .onChange(of: pressed) { _, pressed in
        if pressed { Haptic.prepare() }
        press(pressed)
      }
  }
}

/// Row-local observation keeps flight layering from invalidating the whole list on every send.
struct FlightRowLayer: ViewModifier {
  let bar: FriendList.Bars.Bar
  func body(content: Content) -> some View {
    content.zIndex(bar.hasNotice || !bar.outgoing.isEmpty ? 10 : 0)
  }
}
