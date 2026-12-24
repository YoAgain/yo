// The list, as in 2014: one coloured bar per friend from edge to edge, the name large in the middle; a tap sends a
// Yo. Whoever you last sent a Yo to or got one from is on top; each friend keeps their colour as they move. Camera
// mode (an edge swipe or the button) turns the bars see-through over the live picture: a tap sends a photo, a hold
// records a video, both waiting `sendDelay` under an undo ring.
import PhotosUI
import SwiftUI
import UIKit
import UserNotifications
import YoCore
import _PhotosUI_SwiftUI
import os

struct FriendList: View {
  static let photoSeconds = 3.0  // Snapchat's first default
  static let listTiming = listTimings()
  static let sendDelay = Double(listTiming.undoMs) / 1000
  static let yoSeconds = Double(listTiming.yoSolidMs + listTiming.yoFadeMs) / 1000
  static let yoSolidSeconds = Double(listTiming.yoSolidMs) / 1000

  @Environment(\.scenePhase) var scenePhase
  @Environment(Inbox.self) var inbox
  @Environment(AccountStore.self) var accounts
  @Environment(Friends.self) var friends
  @Environment(MediaOutbox.self) var outbox

  final class MediaInputCache {
    var each: [String: [Bool]] = [:]
    /// The bars last told "Not Sent · Tap to Retry" (`syncUnsent`).
    var unsent: Set<String> = []
    /// The bars last told "Not Delivered" (`syncUndelivered`).
    var undelivered: Set<String> = []
  }
  @State var listMedia = MediaInputCache()
  @State var listModel = DeleteNotice.shared.model
  @State var listOrder: [String] = []
  @State var listDeadline: UInt64?
  @State var lockedRow: String?
  var listNow: UInt64 { DeleteNotice.now }
  /// Caches render data only; the core makes every ordering decision.
  final class RenderedRows {
    var source: [Friend] = []
    var order: [String] = []
    var result: [Friend] = []
    func resolve(_ all: [Friend], ids: [String]) -> [Friend] {
      if order != ids || !source.elementsEqual(all, by: { $0.contentMatches($1) }) {
        source = all; order = ids
        let values = Dictionary(all.map { ($0.key.uuidString, $0) }, uniquingKeysWith: { a, _ in a })
        result = ids.compactMap { values[$0] }
      }
      return result
    }
  }
  @State var renderedRows = RenderedRows()
  var orderedFriends: [Friend] { renderedRows.resolve(friends.all, ids: listOrder) }
  var listFriends: [ListFriend] {
    friends.shown.map { ListFriend(id: $0.key.uuidString, name: $0.name, request: $0.request, group: $0.group != nil) }
  }

  @State private var listViewport = CGSize.zero
  /// The bars' column, left and right edge in the window (global x): the colour plane clips to it on a wide window
  /// and carries bars on to the window's edges where they meet a side safe area.
  @State private var columnEdges = ColumnEdges()
  /// The list's height above the floating controls (`listViewport` runs on behind them).
  @State private var heightAboveControls: CGFloat = 0
  @State private var notificationsDenied = false
  @State var adding = false
  @State var newGroup = false
  @State var invite = false
  /// The own code opened by Yodentity's Add Friends (the name field gets the keyboard once it closes), not Invite.
  @State var codeFromAdd = false
  @State var newName = ""
  /// Shown in the empty field for a moment instead of "Name": the lookup, "No Such User", "That’s You".
  @State var hint: String?
  /// Only the newest submitted name's answer and hint touch the field.
  @State var submitted = 0
  @FocusState var typing: Bool
  @State var settings = false
  @State var settingsAction: SettingsView.ListAction?
  @State var position = ScrollPosition(idType: String.self)
  static let addBlockBottomID = "add-block-bottom"
  @State var keyboardDuration = 0.25
  @State var scrolled = false
  /// The bar swiped open (Block and Remove showing): one at a time.
  @State var swiped: UUID?

  /// A reference, so capture and upload tasks update the live row after another tap.
  @State var bars = Bars()

  @State var blocking: (friend: Friend, reported: Bool)?
  @State var leaving: Friend?
  /// The friend "Remove NAME?" asks about (`removingNow`).
  @State var removing: Friend?
  @State var emptyGroup = EmptyGroup()
  @State var undelivered: Undelivered?
  @State var hintShown = false
  /// Contacts whose new key waits for a confirmation (verified before): only they get "Confirm New Key".
  @State var unconfirmed: Set<String> = []
  @State var hintEpoch = 0
  /// A photo or video went out since the camera opened: its hint is not needed again until the next opening.
  @State var hintNeeded = true
  @State var renaming: Friend?
  @State var newGroupName = ""
  @State var membersOf: Friend?
  @State var problem: (title: String, message: String)?
  /// The camera button tapped with camera access turned off in Settings.
  @State var cameraRefused = false
  /// A scanned or tapped invite, verified by the hub, waiting for "Add & Yo" (`invited`).
  @State var inviting: Invitation?
  /// A device link code seen in live camera mode, waiting for confirmation (`LinkConfirmSheet`).
  @State var linking: YoLinkOffer?
  /// The Yo codes the camera saw (`codesSighted`).
  @State var sightings = CodeSightings()
  @State var firstYo: Notifications?
  enum Notifications { case allowed, notAsked, denied }
  static let firstYoKey = "firstYo.shown"

  @Environment(\.accessibilityReduceMotion) var reduceMotion
  @State var edgeActive = false
  @State var edgeSettling = false
  @State var edgePrimed = false
  @State var edgeOffset: CGFloat = 0
  @State var listVisible = false
  @State var cameraOn = false
  @State var cameraAuthorized = Camera.authorized
  @State var cameraAuthorizing = false
  @State var cameraSwitchTask: Task<Void, Never>?
  @State var cameraSwitchGeneration = 0
  @State var leftAt: Date?
  @State var cameraPrepared = false
  @State var listScrolling = false
  /// Who stood where before the bars changed place: a tap on another person than that goes nowhere for a moment.
  @State var tapPlaces = TapPlaces()
  /// While bars are tapped the order stays: the newest waits here until `tapQuiet` passed and no finger is down.
  @State var tapQuiet = Date.distantPast
  @State var fingersDown: Set<UUID> = []
  @State var heldOrder: [String]?
  @State var heldSince: Date?
  @State var heldFlush: Task<Void, Never>?
  static let tapQuietSeconds = 1.5
  static let heldOrderCap = 8.0
  @AppStorage(SettingKey.leftHanded) var leftHanded = false
  @State var camera = Camera()
  @State var zooms: [Double] = []
  @State var zoom = 1.0
  @State var pinchStart: Double?
  /// The most the camera zooms, as the choices count.
  @State var zoomMost = 1.0
  /// While filming: the zoom it started at; the finger drawn down zooms from there (`recordZoom`).
  @State var recordZoomStart: Double?
  @State var recordZoomTicked = false
  @State var recordingFor: Friend?
  /// Each hold's own mark: the 10 s limit sends only the video it was started for.
  @State var recordingRound: UUID?
  @State var libraryOpen = false
  /// Photos of the last send that could not be made (#16), counted for the banner.
  @State var unsentPhotos = UnsentPhotos()
  @State var libraryItems: [_PhotosUI_SwiftUI.PhotosPickerItem] = []
  /// Picked in the library and still loading (a video takes seconds): a tap then neither takes a photo nor records.
  @State var libraryLoading = false
  @State var picked: [Picked] = []
  /// The trimmer, open for a picked video longer than a Yo's.
  @State var videoTrim: VideoTrim?

  @State var cheers = 0
  @State var landings = Landings()

  @Observable final class LandingSlot { var value: Landing? }
  final class Landings {
    var slots: [String: LandingSlot] = [:]
    func slot(_ name: String) -> LandingSlot {
      if let slot = slots[name] { return slot }
      let slot = LandingSlot()
      slots[name] = slot
      return slot
    }
    subscript(_ name: String) -> Landing? {
      get { slot(name).value }
      set { slot(name).value = newValue }
    }
  }
  @State var clocks = Clocks()
  var keyChanged: Friend? {
    friends.keyAlerts.lazy.compactMap { key in friends.all.first { $0.key == key } }.first
  }

  @State var viewing: [Arrival]?
  /// The finger still holding the sign that opened `viewing`: read by the viewer alone, so the list is not redrawn.
  @State var heldFinger = HeldFinger()
  @State var shown: [Arrival] = []

  /// Wakes the core at `listDeadline`; every deadline and lifetime belongs to the core.
  @MainActor final class Clocks: NSObject {
    var displayLink: CADisplayLink?
    var update: (() -> Void)?
    func start(_ update: @escaping () -> Void) {
      guard displayLink == nil else { return }
      self.update = update
      let link = CADisplayLink(target: self, selector: #selector(tick))
      link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
      link.add(to: .main, forMode: .common)
      displayLink = link
    }
    func stop() {
      displayLink?.invalidate()
      displayLink = nil
      update = nil
    }
    @objc func tick() { update?() }
  }

  /// A bar's run of Yos: each new one adds a "!" and restarts its time; after `yoSolidSeconds` on screen the last
  /// fades out.
  struct Landing: Equatable {
    var first: String
    /// The "!"s shown now: all of the run's Yos, fewer while its time counts them down.
    var count: Int
    /// All Yos of this run: a Yo coming while the "!"s go down shows them all again, and one more.
    var total: Int
    var fading: Date?
    var paused = false
    var fadeElapsed = 0.0
  }

  /// Split from `body`: one chain of modifiers less to type-check.
  var asking: some View {
    navigation
      .alert(
      leaving.map { leaveWords($0).title } ?? "",
      isPresented: $leaving.isPresent, presenting: leaving
    ) { bar in
      Button(leaveWords(bar).action, role: .destructive) { leave(bar) }
      Button("Cancel", role: .cancel) {}
    } message: { bar in
      Text(leaveWords(bar).message)
    }
    .alert(
      tr("Remove %@?", removingNow.map { listBarTitle(name: $0.name, group: false, bot: $0.bot) } ?? ""),
      isPresented: Binding(get: { removingNow != nil }, set: { if !$0 { removing = nil } }), presenting: removingNow
    ) { friend in
      Button(tr("Remove"), role: .destructive) { remove(friend) }
      Button(tr("Cancel"), role: .cancel) {}
    }
    // Gone from the list meanwhile (removed or blocked on another device): the question goes with them, for good.
    .onChange(of: removing != nil && removingNow == nil) { _, gone in if gone { removing = nil } }
    .alert(
      inviting?.name ?? "", isPresented: $inviting.isPresent, presenting: inviting
    ) { invitation in
      if invitation.problem != nil {
        Button("OK", role: .cancel) {}
      } else {
        Button(productText(text: invitation.known ? .yo : .addAndYo, lang: .english)) { acceptInvite(invitation) }
          .keyboardShortcut(.defaultAction)
        Button(productText(text: .cancel, lang: .english), role: .cancel) {}
      }
    } message: { invitation in
      Text(invitation.problem ?? productText(text: invitation.known ? .inviteYo : .inviteAddYo, lang: .english))
    }
    .alert(
      "Connect \(Connect.shared.pending?.service ?? "")?",
      isPresented: Binding(get: { Connect.shared.pending != nil }, set: { if !$0 { Connect.shared.pending = nil } }),
      presenting: Connect.shared.pending
    ) { request in
      Button("Allow") { allow(request) }.keyboardShortcut(.defaultAction)
      Button("Cancel", role: .cancel) {}
    } message: { request in
      Text("\(request.service) can Yo you, and sees the Yos you send it.")
    }
    .alert(
      productText(text: .groupEmpty, lang: .english),
      isPresented: $emptyGroup.asked.isPresent, presenting: emptyGroup.asked
    ) { bar in
      Button("Delete Group", role: .destructive) { leave(bar) }
      Button("Cancel", role: .cancel) {}
    } message: { bar in
      Text("Nobody else is in \(bar.name) any more. Delete it?")
    }
    .alert(
      undelivered?.words.title ?? "", isPresented: $undelivered.isPresent, presenting: undelivered
    ) { asked in
      Button(asked.words.asRequest) { sendAgain(asked, asRequest: true) }.accessibilityIdentifier("undelivered.request")
      Button(asked.words.again) { sendAgain(asked, asRequest: false) }.accessibilityIdentifier("undelivered.again")
      Button(asked.words.cancel, role: .cancel) {}.accessibilityIdentifier("undelivered.cancel")
    } message: { asked in
      Text(asked.words.text)
    }
    .alert(
      productText(text: .yosMissing, lang: .english),
      isPresented: Binding(get: { inbox.yosMissing }, set: { if !$0 { inbox.yosMissing = false } })
    ) {
      Button("OK", role: .cancel) {}.accessibilityIdentifier("yos.missing.ok")
    }
  }

  func allow(_ request: Connect.Request) {
    guard let client = accounts.client else { return }
    Task {
      do {
        try await Hub.run { try client.connectService(service: request.service, code: request.code) }
        Haptic.tap()
        await accounts.takeStorage(into: friends)  // on the list at once, and kept with its name
      } catch {
        Problems.shared.report(error)
      }
    }
  }

  func chooseRequest(_ friend: Friend, yes: Bool) {
    Haptic.tap()
    answer(friend, yes: yes)
  }

  /// A request answered: yes makes a contact (or joins the group); no takes the bar off the list.
  func answer(_ bar: Friend, yes: Bool) {
    guard let client = accounts.client else { return Problems.shared.report(.failed) }
    Task {
      if yes {
        let events: [YoEvent]?
        do {
          events = try await Hub.run {
            if let group = bar.group { return try client.acceptGroup(group: group) }
            return try client.accept(who: bar.target)
          }
        } catch {
          events = nil
          Problems.shared.report(error)
          Logger(subsystem: "app.justyo", category: "requests").error(
            "accept \(bar.group == nil ? "contact" : "group", privacy: .public): \(String(describing: error), privacy: .public)")
        }
        guard let events else { showSent(to: bar, "Not Accepted"); return }
        await inbox.absorb(events, client: client, accounts: accounts, friends: friends)
        let acceptedUser = bar.user
        if let (requests, contact) = try? await Hub.run({
          (Set(try client.requestUsers()), try acceptedUser.flatMap { try client.contact(user: $0) })
        }), client === accounts.client {
          if let contact { inbox.noteContact(contact, client: client) }
          friends.markRequests(requests)
        }
        await inbox.readGroups(client: client, accounts: accounts, friends: friends)
        guard client === accounts.client else { return }
        await yoNow(bar)  // accepting sends a Yo
      } else if let group = bar.group {
        do {
          try await leaveGroup(group, client: client)
        } catch {
          if client === accounts.client { Problems.shared.report(error) }
        }
        await readGroups(client)
      } else {
        do {
          try await Hub.run { try client.decline(who: bar.target) }
        } catch {
          Problems.shared.report(error)
          return  // still asking: the request stays, to answer again
        }
        withAnimation(.snappy) { friends.remove(bar) }
      }
    }
  }

  var body: some View {
    let _ = Perf.mark("list.body")
    return reacting(
      asking
        // The list is always dark; the sheets follow the iPhone's own appearance.
        .sheet(isPresented: $settings, onDismiss: {
          let action = settingsAction
          settingsAction = nil
          switch action {
          case .addContact:
            beginAdding(showCode: true)
          case nil:
            break
          }
        }) {
          SettingsView { action in
            settingsAction = action
            settings = false
          }
          .systemAppearance()
          .appObjects()
        }
        .sheet(isPresented: $newGroup) { NewGroupSheet().systemAppearance().appObjects() }
        .sheet(isPresented: $invite, onDismiss: inviteClosed) {
          if let account = accounts.account {
            // Invite and Yodentity's Add Friends alike: the share sheet on top (from Add Friends the name field waits
            // under the code).
            YourCodeSheet(name: account.username, shareOnAppear: true).systemAppearance().appObjects()
          }
        }
        .videoTrimming($videoTrim)
        // `.current`: the item as it is stored, never transcoded first (`.automatic` took seconds for a large photo).
        .photosPicker(
          isPresented: $libraryOpen,
          selection: $libraryItems,
          maxSelectionCount: 10,
          selectionBehavior: .ordered,
          matching: .any(of: [.images, .videos]),
          preferredItemEncoding: .current)
        .confirmDestructive(
          $blocking,
          title: { $0.reported ? "Thanks for Reporting" : "Block \($0.friend.name)?" },
          message: {
            $0.reported
              ? "Block \($0.friend.name) too? You won’t get their Yos."
              : "You won’t get their Yos. Unblock them under Yodentity › \(accounts.account?.username ?? "your name") › Blocked."
          },
          action: { "Block \($0.friend.name)" },
          cancel: blocking?.reported == true ? "Not Now" : "Cancel",
          run: { block($0.friend) })
        .alert(
          "Rename \(renaming.map { listBarTitle(name: $0.name, group: true, bot: false) } ?? "")",
          isPresented: $renaming.isPresent, presenting: renaming
        ) { bar in
          TextField("Group Name", text: $newGroupName)
          Button("Rename") { renameGroup(bar, to: newGroupName) }
            .disabled(newGroupName.trimmingCharacters(in: .whitespaces).isEmpty)  // an empty name was dropped unsaid
          Button("Cancel", role: .cancel) {}
        }
        .sheet(item: $membersOf) { bar in
          GroupMembersSheet(bar: bar).systemAppearance().appObjects()
        }
        .sheet(item: Binding(get: { linking.map(OfferBox.init) }, set: { linking = $0?.offer })) { box in
          LinkConfirmSheet(offer: box.offer) {
            linking = nil
            if cameraOn { cameraSwitched(false) }
          } cancel: {
            linking = nil
          }
          .systemAppearance().appObjects()
        }
        .alert(
          problem?.title ?? "", isPresented: $problem.isPresent
        ) {
          Button("OK", role: .cancel) {}
        } message: {
          Text(problem?.message ?? "")
        }
        .alert("Camera Access Is Off", isPresented: $cameraRefused) {
          Button("Open Settings") {
            if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
          }
          Button("Not Now", role: .cancel) {}
        } message: {
          Text("To send photos and videos, allow Yo to use the camera in Settings.")
        }
        .alert(
          "First Yo Sent!", isPresented: $firstYo.isPresent,
          presenting: firstYo
        ) { notifications in
          if notifications == .allowed {
            Button("Awesome", role: .cancel) {}
          } else {
            Button(productText(text: .turnOnNotifications, lang: .english)) { Task { await turnOnNotifications(notifications) } }
            Button("Not Now", role: .cancel) {}
          }
        } message: { notifications in
          let me = accounts.account?.username ?? "you"
          Text(
            "They’ll get “Yo from \(me)” with a sound that says Yo."
              + (notifications == .allowed ? "" : " To get a Yo back, turn on notifications."))
        }
        // Whether the contact whose key changed waits for a confirmation (was verified): asked as the alert comes.
        .task(id: keyChanged?.key) {
          guard let client = accounts.client, let user = keyChanged?.user else { return }
          do {
            let contact = try await Hub.run { try client.contact(user: user) }
            guard client === accounts.client else { return }
            if contact?.unconfirmed == true { unconfirmed.insert(user) } else { unconfirmed.remove(user) }
          } catch {}
        }
        // A contact's account key changed (spec 2.1): said once; Contacts shows it until their details are opened.
        .alert(
          "\(keyChanged?.name ?? "") Has a New Key",
          isPresented: Binding(
            get: { keyChanged != nil }, set: { if !$0, let friend = keyChanged { friends.keyAlertShown(friend) } }),
          presenting: keyChanged
        ) { friend in
          Button("OK", role: .cancel) {}
          // Only for a contact that was verified: its Yos wait for this (spec 2.3).
          if let user = friend.user, unconfirmed.contains(user) {
            Button("Confirm New Key") {
              Task { try? await Verification.confirm(user, accounts: accounts, inbox: inbox, friends: friends, outbox: outbox) }
            }
          }
        } message: { friend in
          Text(
            "\(friend.name) may have a new iPhone. If you didn’t expect this, compare safety numbers under Yodentity › "
              + "\(accounts.account?.username ?? "your name") › Contacts.")
        }
        .overlay {
          ZStack {
          if let viewing {
            HeldMedia(queue: viewing, photoSeconds: Self.photoSeconds, finger: heldFinger) { arrival in
              guard !shown.contains(where: { $0.id == arrival.id }) else { return }  // stepped back to: once
              shown.append(arrival)
              inbox.viewed(arrival)
            } finished: {
              closeViewer()
            }
            .transition(.opacity)
          }
          }
          .animation(.easeOut(duration: 0.15), value: viewing != nil)
        }
    )
  }

  /// The bars' widest: on a wide window (iPad, the open iPhone Duo) one readable column in the middle, Amethyst to its
  /// sides, as the system's readable content width (UIKit's readableContentGuide at the default text size). Phones and
  /// narrow windows keep the bars from edge to edge.
  static let readableWidth: CGFloat = 672

  struct ColumnEdges: Equatable {
    var minX: CGFloat = 0
    var maxX: CGFloat = 0
  }

  /// A bar's colour as drawn in the plane (`origin`: the plane's global x, `width`: its width). On a wide window
  /// clipped to the column (a swiped bar never draws into the Amethyst beside it). Otherwise the column is the safe
  /// area's width: what meets its edge goes on to the window's edge, under a side status bar (the closed iPhone Duo's
  /// clock column), as the system's backgrounds do; names and buttons stay inside.
  func planeRect(_ rect: CGRect, origin: CGFloat, width: CGFloat, wide: Bool) -> CGRect {
    guard !rect.isNull, columnEdges.maxX > columnEdges.minX else { return rect }
    let left = columnEdges.minX - origin
    let right = columnEdges.maxX - origin
    let minX = rect.minX <= left + 0.5 ? (wide ? left : 0) : max(rect.minX, left)
    let maxX = rect.maxX >= right - 0.5 ? (wide ? right : width) : min(rect.maxX, right)
    return CGRect(x: minX, y: rect.minY, width: max(0, maxX - minX), height: rect.height)
  }

  var listNavigation: some View {
    let rows = shadedFriends
    let column = min(listViewport.width, Self.readableWidth)
    // Wider than the column: the column centred in the window (not in its safe area, which a side status bar shifts).
    let wide = listViewport.width > Self.readableWidth
    let scale = RowMetrics.scale(width: column)
    let base = RowMetrics.base.height * scale
    // Each request has a choice bar. Before the first friend, Group and Invite always show below “+”.
    let count = rows.reduce(1) { $0 + ($1.friend.request ? 2 : 1) }
    // Measured below the status bar (the top safe area) down to the window's bottom edge.
    // Before the first friend it ends above the controls, which would cover Group and Invite.
    let room = noFriendYet ? heightAboveControls - base : listViewport.height
    // Bars keep their own height as on Android; with few friends the Amethyst below stays empty. Sharing the room
    // out stretched YoGPT and "+" to half a screen each on a new account.
    let height = base
    // A short list keeps its place as the camera replaces the notifications button.
    let cameraSpace = cameraOn && notificationsDenied ? min(base, max(0, room - CGFloat(count) * height)) : 0
    let fontScale = RowMetrics.fontScale(width: column, height: height)
    let rowMetrics = RowMetrics(height: height, font: RowMetrics.base.font * fontScale, smallFont: RowMetrics.base.smallFont * fontScale,
      baseHeight: base)
    return NavigationStack {
      ScrollView {
        LazyVStack(spacing: 0) {
          // Always in the stack, empty in camera mode: taking the stack's first child out on the switch lost the
          // scroll view's anchor, and the first bar slid up out of sight.
          // The notice bars as one first child: a second child of no height above the rows lost them (an empty list).
          VStack(spacing: 0) {
            NotificationsBar(hidden: cameraOn, denied: $notificationsDenied)
            DeviceLinkedBar(hidden: cameraOn)
          }
          .frame(minHeight: cameraSpace)
          // The shade in the data: `Friend`'s == is its key alone, so after a reorder the ForEach kept old shades.
          ForEach(rows, id: \.friend.key) { shaded in
            let friend = shaded.friend
            row(friend, shade: shaded.shade, metrics: rowMetrics)
              .modifier(FlightRowLayer(bar: bars.of(friend)))
              .onGeometryChange(for: Bars.Place?.self) { proxy in
                proxy.bounds(of: .scrollView).map {
                  Bars.Place(frame: proxy.frame(in: .scrollView), viewport: $0.height, top: proxy.frame(in: .global).minY)
                }
              } action: { bars.of(friend).place = $0 }
              .id(friend.key.uuidString)
              .transaction {
                if inbox.busy {
                  $0.animation = nil
                  $0.disablesAnimations = true
                }
              }
              .transition(.opacity)
          }
          addRow(rowMetrics).id(Self.addBlockBottomID)
        }
        .scrollTargetLayout()
        .environment(\.rowMetrics, rowMetrics)
        .onGeometryChange(for: ColumnEdges.self) {
          let frame = $0.frame(in: .global)
          return ColumnEdges(minX: frame.minX, maxX: frame.maxX)
        } action: { columnEdges = $0 }
      }
      // The column is laid out here: none of the margins iPadOS gives a scroll view's content on its own (a readable
      // width, centred in portrait but at the leading edge in landscape, Amethyst on the right).
      .contentMargins(.horizontal, 0, for: .scrollContent)
      // On a wide window the scroll view itself is the column, centred in the whole window (not in its safe area,
      // which a side status bar shifts); it clips a swiped bar to the column. Its content's width left to the scroll
      // view put the column at the leading edge after a turn or camera mode. Everything after this (the colour plane,
      // the camera, the controls) spans the window.
      .frame(maxWidth: wide ? Self.readableWidth : .infinity)
      .frame(maxWidth: .infinity)
      .ignoresSafeArea(.container, edges: wide ? .horizontal : [])
      // Measure down to the window edge, behind the floating toolbar and the keyboard.
      .background {
        Color.clear
          .onGeometryChange(for: CGSize.self) { $0.size } action: { listViewport = $0 }
          .ignoresSafeArea(.all, edges: [.horizontal, .bottom])
      }
      .background {
        Color.clear
          .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { heightAboveControls = $0 }
          .ignoresSafeArea(.keyboard)
      }
      // In camera mode the last bar scrolls up out from under the controls (their row and its margin).
      .contentMargins(.bottom, cameraOn && hintShown ? 54 : 0, for: .scrollContent)
      // Pinch to zoom in camera mode, as the Camera app: from its widest choice up to 10x.
      .simultaneousGesture(
        MagnifyGesture()
          .onChanged { value in
            guard cameraOn, let lowest = zooms.min() else { return }
            let start = pinchStart ?? zoom
            pinchStart = start
            zoom = min(max(start * value.magnification, lowest), 10)
          }
          .onEnded { _ in pinchStart = nil },
        isEnabled: cameraOn)
      // A finger recording a video, or holding photos open, may wander: the list stays put until it lifts.
      .scrollDisabled(recordingFor != nil || viewing != nil)
      .scrollIndicators(.hidden)
      .scrollBounceBehavior(.basedOnSize)
      .scrollDismissesKeyboard(.interactively)
      .scrollPosition($position)
      .defaultScrollAnchor(.top, for: .sizeChanges)
      .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillChangeFrameNotification)) { note in
        keyboardDuration = (note.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? Double) ?? 0.25
      }
      .onScrollGeometryChange(for: CGFloat.self) { $0.containerSize.height } action: { old, height in
        // Keyboard avoidance laid out the new viewport: align the whole add block's bottom.
        if typing && adding && height < old { revealAddBlock() }
      }
      .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidChangeFrameNotification)) { _ in
        if typing && adding { revealAddBlock() }
      }
      .onScrollTargetVisibilityChange(idType: String.self, threshold: 0.01) { ids in
        publish(listModel.rowsVisible(now: listNow, ids: ids))
      }
      // No bar behind the controls: Amethyst exactly at the top; the status bar keeps the system's soft edge.
      .toolbarBackgroundVisibility(.hidden, for: .navigationBar)
      .scrollEdgeEffectStyle(.soft, for: .top)
      // The glass controls float over the bars: no dimmed band behind them at the bottom.
      .scrollEdgeEffectHidden(true, for: .bottom)
      .onScrollGeometryChange(for: Bool.self) { $0.contentOffset.y + $0.contentInsets.top > 4 } action: { _, now in
        withAnimation(.smooth(duration: 0.3)) { scrolled = now }
      }
      .onScrollPhaseChange { _, phase in
        listScrolling = phase != .idle
        if phase != .idle && swiped != nil { withAnimation(.snappy) { swiped = nil } }  // scrolling closes it
      }
      // Amethyst behind everything; in camera mode the live picture or the picked photo.
      .backgroundPreferenceValue(ListColorKey.self) { colors in
        GeometryReader { geometry in
          ZStack(alignment: .topLeading) {
            Color.amethyst
            ForEach(colors, id: \.id) { entry in
              let bounds = planeRect(
                entry.clips.reduce(geometry[entry.bounds]) { $0.intersection(geometry[$1]) },
                origin: geometry.frame(in: .global).minX, width: geometry.size.width, wide: wide)
              entry.color.opacity(entry.opacity)
                .animation(nil, value: entry.opacity)  // at once, in one frame
                .frame(width: max(0, bounds.width), height: max(0, bounds.height))
                .offset(x: bounds.isNull ? 0 : bounds.minX, y: bounds.isNull ? 0 : bounds.minY)
                .transition(.opacity)
            }
            cameraBackdrop
              .frame(width: geometry.size.width, height: geometry.size.height)
              .clipped()
              // See-through bars over the colours; a pressed bar clearer still (its flash), never coloured.
              .mask {
                ZStack(alignment: .topLeading) {
                  Color.black.opacity(0.55)
                  ForEach(colors, id: \.id) { entry in
                    let bounds = planeRect(
                      entry.clips.reduce(geometry[entry.bounds]) { $0.intersection(geometry[$1]) },
                      origin: geometry.frame(in: .global).minX, width: geometry.size.width, wide: wide)
                    Color.black.opacity(entry.pressed ? 0.85 : 0)
                      .animation(nil, value: entry.pressed)  // see-through at once and back at once, no fade
                      .frame(width: max(0, bounds.width), height: max(0, bounds.height))
                      .offset(x: bounds.isNull ? 0 : bounds.minX, y: bounds.isNull ? 0 : bounds.minY)
                  }
                }
              }
              .clipShape(CameraWipeShape(progress: cameraLook, left: leftHanded))
          }
          .allowsHitTesting(false)
        }
        .ignoresSafeArea()
      }
      // In camera mode what to do, in glass just over the controls (at the top it would cover a bar's name).
      .overlay(alignment: .bottom) {
        VStack(spacing: 10) {
          NoticeBar()
          if cameraOn && hintShown { title }
        }
        // Only after 3 s idle in camera mode, and not again once a photo or video went out.
        .task(id: cameraOn ? hintEpoch : -1) {
          withAnimation(.smooth(duration: 0.2)) { hintShown = false }
          guard cameraOn, hintNeeded else { return }
          try? await Task.sleep(for: .seconds(3))
          guard !Task.isCancelled else { return }
          withAnimation(.smooth(duration: 0.4)) { hintShown = true }
        }
      }
      .toolbar {
        ToolbarItemGroup(placement: .bottomBar) {
          if leftHanded {
            cameraButton
            // Only while the camera is open: the bar draws its glass even for a see-through item.
            if cameraOn && !selecting { flipButton }
          } else { leadingControl }
        }
        ToolbarSpacer(.flexible, placement: .bottomBar)
        // The zoom as its own glass circle (a text item in the bar's shared glass turns into a capsule).
        ToolbarItem(placement: .bottomBar) {
          if (cameraOn || cameraPrepared) && picked.isEmpty {
            CameraZoom(choices: zooms, chosen: $zoom, pinching: pinchStart != nil || recordZoomStart != nil)
              .opacity(cameraOn ? 1 : 0).allowsHitTesting(cameraOn).accessibilityHidden(!cameraOn)
              .onChange(of: zoom) {
                camera.zoom(to: zoom, immediate: pinchStart != nil || recordZoomStart != nil || reduceMotion)
              }
          }
        }
        .sharedBackgroundVisibility(.hidden)
        ToolbarSpacer(.flexible, placement: .bottomBar)
        ToolbarItemGroup(placement: .bottomBar) {
          if !leftHanded && cameraOn && !selecting { flipButton }
          if leftHanded { leadingControl } else { cameraButton }
        }
      }
      .navigationBarTitleDisplayMode(.inline)
      .toolbarVisibility(.hidden, for: .navigationBar)  // the list from the top, no heading
    }
  }

  struct ShadedFriend: Equatable {
    let friend: Friend
    let depth: Int
    var shade: Color {
      depth == 0 ? .row(friend.color) : Color.row(friend.color).mix(with: .black, by: min(0.12 * Double(depth), 0.36))
    }
  }

  /// The same colour right under itself gets a step darker each time, so equal bars never melt into one block.
  var shadedFriends: [ShadedFriend] {
    var depth = 0
    var previous: Int?
    return orderedFriends.map { friend in
      let own = friend.color % Color.rows.count
      depth = previous == own ? depth + 1 : 0
      previous = own
      return ShadedFriend(friend: friend, depth: depth)
    }
  }

  @ViewBuilder func row(_ friend: Friend, shade: Color, metrics rowMetrics: RowMetrics) -> some View {
    let waiting = inbox.media(for: friend) ?? []
    let bar = LiveBar(
      friend: friend,
      bar: bars.of(friend),
      color: shade,
      cameraOn: cameraOn,
      recording: recordingFor == friend,
      stop: { cancelSending(friend) },
      media: waiting,
      landing: landings.slot(friend.name),
      hint: cameraOn ? "Takes and sends a photo. Use Record Video to record a video." : nil,
      hold: cameraOn && picked.isEmpty && !libraryLoading && !friend.request ? { hold(friend, $0, origin: $1) } : nil,
      cancelHold: {
        guard recordingFor == friend else { return }
        recordingChanged(nil)
        Task {
          if case .file(let file) = await camera.stopVideo() { Task.detached(priority: .utility) { try? FileManager.default.removeItem(at: file) } }
        }
      },
      holdDrag: { recordZoom(friend, y: $0, bar: $1, height: $2) },
      press: { pressed(friend.key, $0) },
      touched: { bars.of(friend).finger = $0 },
      flyBegan: { id in
        HitchScene.event("photo stack fly", then: cameraOn ? "camera" : "list")
        bars.awaitingThumbnail.remove(id)
        flushRise()
      },
      view: { see(friend, $0) }
    ) { origin in
      send(to: friend, origin: origin)
    }
    SwipeActions(
      open: Binding(
        get: { swiped == friend.key },
        set: { open in swiped = open ? friend.key : swiped == friend.key ? nil : swiped }),
      enabled: !cameraOn,
      request: friend.request ? { yes in chooseRequest(friend, yes: yes) } : nil,
      mirrored: leftHanded,
      activity: lastActivity(for: friend),
      began: { if swiped != friend.key { withAnimation(.snappy) { swiped = nil } } },
      // A group swipes open to Leave alone (Delete with nobody else in it); Yo has no group blocking. Both ask first,
      // as the menu does.
      block: friend.group == nil ? { blocking = (friend, false) } : nil,
      removeTitle: friend.group == nil ? "Trash" : leaveWords(friend).action,
      remove: {
        withAnimation(.snappy) { swiped = nil }
        if friend.group == nil { removing = friend } else { leaving = friend }
      }
    ) {
      VStack(spacing: 0) {
        // The bar itself lifts on a long press (a separate preview got the menu's inset platter), with its own colour
        // under it; in camera mode and during the edge wipe it stays see-through.
        bar.equatable()
          .background(cameraOn || edgeActive || edgeSettling ? Color.clear : shade)
          .contentShape(.contextMenuPreview, Rectangle())
          .contextMenu {
            // A request's long press is its own menu, never a yes (a held finger lifting would be the bar's tap,
            // and that accepts and sends a Yo to the stranger one meant to report).
            if !cameraOn {
              if friend.request { requestMenu(for: friend) } else { menu(for: friend) }
            }
          }
        if friend.request {
          requestChoices(friend, shade: shade, metrics: rowMetrics)
            .frame(height: rowMetrics.height)
        }
      }
        .accessibilityActions {
          if friend.request {
            Button("Accept and Yo") { chooseRequest(friend, yes: true) }
            Button("Decline") { chooseRequest(friend, yes: false) }
          }
        }
    }
  }

  func requestChoices(_ friend: Friend, shade: Color, metrics rowMetrics: RowMetrics) -> some View {
    GeometryReader { geometry in
      HStack(spacing: 0) {
        if leftHanded { requestChoice(friend, shade: shade, yes: true, width: geometry.size.width * 2 / 3, font: rowMetrics.font) }
        requestChoice(friend, shade: shade, yes: false, width: geometry.size.width / 3, font: rowMetrics.font)
        if !leftHanded { requestChoice(friend, shade: shade, yes: true, width: geometry.size.width * 2 / 3, font: rowMetrics.font) }
      }
    }
  }

  func requestChoice(_ friend: Friend, shade: Color, yes: Bool, width: CGFloat, font: CGFloat) -> some View {
    Button { chooseRequest(friend, yes: yes) } label: {
      Text(yes ? "Yo" : "No")
        .font(.yo(font))
        .foregroundStyle(.white)
        .frame(width: width)
        .frame(maxHeight: .infinity)
        .background { addBackground(yes ? shade : Color(hex: 0xE74C3C)) }
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityLabel(yes ? "Accept and Yo" : "Decline")
  }

  func lastActivity(for friend: Friend) -> BarActivity {
    let out = Stats.lastSent(to: friend.name), back = Stats.lastReceived(from: friend.name)
    let mine = (out ?? .distantPast) >= (back ?? .distantPast)
    let date = mine ? out : back
    let text = date.map { let age = Arrival.age($0); return age == "now" ? "Yo now" : "Yo \(age) ago" } ?? "No Yo yet"
    return BarActivity(text: text, icon: date == nil ? "clock" : mine ? "arrow.up" : "arrow.down",
      accessibility: date == nil ? text : "Last Yo \(mine ? "sent" : "received"), \(text)")
  }

  /// A bar's menu: a friend's Report, Block and Remove; a group's Members, Rename and Leave.
  @ViewBuilder func menu(for friend: Friend) -> some View {
    // The last Yo, either way, greyed at the menu's top: "↑ Yo 7m ago" sent, "↓ Yo 1d ago" received.
    let activity = lastActivity(for: friend)
    let run = bars.of(friend)
    let stacked = (run.outgoing.isEmpty ? run.sendingBatch?.items ?? [] : run.outgoing)
      .filter { productMediaKind(label: $0.text) != .yo }.count
    if stacked > 0 {
      Button(stacked == 1 ? "1 photo waiting to send" : "\(stacked) photos waiting to send", systemImage: "photo.stack") {}
        .disabled(true)
    }
    Button(activity.text, systemImage: activity.icon) {}.disabled(true)
      .accessibilityLabel(activity.accessibility)
    if friend.group != nil {
      Button("Members", systemImage: "person.3") { membersOf = friend }
      Button("Rename", systemImage: "pencil") {
        newGroupName = friend.name
        renaming = friend
      }
      Button(
        leaveWords(friend).menu, systemImage: friend.alone ? "trash" : "rectangle.portrait.and.arrow.right", role: .destructive
      ) {
        leaving = friend
      }
    } else {
      blockMenu(for: friend)
      Button("Remove", systemImage: "trash", role: .destructive) { removing = friend }
    }
  }

  /// A request's menu: a person's Block and Report, and Decline (the No) for a person or a group.
  @ViewBuilder func requestMenu(for friend: Friend) -> some View {
    if friend.group == nil { blockMenu(for: friend) }
    Button("Decline", systemImage: "xmark", role: .destructive) { chooseRequest(friend, yes: false) }
  }

  func blockMenu(for friend: Friend) -> some View {
    Menu("Block", systemImage: "hand.raised") {
      Button("Block", systemImage: "hand.raised") { blocking = (friend, false) }
      Section("Report") {
        Button("Spam") { report(friend, .spam) }
        Button("Abuse") { report(friend, .abuse) }
        Button("Something Else") { report(friend, .other) }
      }
    }
  }

  func renameGroup(_ bar: Friend, to name: String) {
    let name = name.trimmingCharacters(in: .whitespaces)
    guard let id = bar.group, let client = accounts.client, !name.isEmpty else { return }
    Task {
      let events: [YoEvent]
      do {
        events = try await Hub.run { try client.renameGroup(group: id, name: Self.groupName(name)) }
      } catch {
        Problems.shared.report(error)
        return
      }
      await inbox.absorb(events, client: client, accounts: accounts, friends: friends)
      await inbox.readGroups(client: client, accounts: accounts, friends: friends)
      let renamed = friends.all.first { $0.group == id } ?? bar
      await GroupNotice.send(
        [.user(GroupNotice.me(accounts)), " renamed the group to ", .group(renamed.name)], to: renamed, from: client,
        accounts: accounts, outbox: outbox)
    }
  }

  /// A group's name as the core takes it: at most 32 bytes of UTF-8, cut at a whole character.
  nonisolated static func groupName(_ name: String) -> String {
    var cut = ""
    for character in name where cut.utf8.count + String(character).utf8.count <= 32 { cut.append(character) }
    return cut
  }

  /// Signed out meanwhile: it still goes to the hub as far as that account's client is open (asked for and confirmed),
  /// and nothing of it comes to the account in now.
  func leave(_ bar: Friend) {
    guard let id = bar.group, let client = accounts.client else { return }
    emptyGroup.leave(bar.target)
    Task {
      defer { emptyGroup.ended(bar.target) }
      do {
        try await LeaveGroup.run {
          let asked = try await Hub.run { try client.leavingGroup(group: id) }
          await inbox.absorb(asked.events, client: client, accounts: accounts, friends: friends)
          return asked.how
        } tell: {
          // "LEO left" first, and out only once it went (at most half a minute): a member who left sends nothing.
          if let notice = await GroupNotice.send(
            [.user(GroupNotice.me(accounts)), " left ", .group(bar.name)], to: bar, from: client, accounts: accounts,
            outbox: outbox) {
            for _ in 0..<60 where outbox.isWaiting(notice) { try? await Task.sleep(for: .milliseconds(500)) }
          }
        } leave: {
          try await leaveGroup(id, client: client)
        }
      } catch {
        if client === accounts.client { Problems.shared.report(error) }  // the group stays
      }
      await readGroups(client)
    }
  }

  func leaveWords(_ bar: Friend) -> LeaveGroup.Words {
    LeaveGroup.Words(bar: listBarTitle(name: bar.name, group: true, bot: false), alone: bar.alone)
  }

  /// Out of a group at the hub.
  func leaveGroup(_ id: String, client: YoClient) async throws {
    let events = try await Hub.run { try client.leaveGroup(group: id) }
    await inbox.absorb(events, client: client, accounts: accounts, friends: friends)
  }

  /// The list's groups as the core has them, a bar gone from it animated.
  func readGroups(_ client: YoClient) async {
    await inbox.readGroups(client: client, accounts: accounts, friends: friends) { take in withAnimation(.snappy, take) }
  }

  /// The friend asked about as the list has them now; nil once they are gone from it.
  var removingNow: Friend? {
    removing.flatMap { asked in friends.shown.first { $0.key == asked.key } }
  }

  /// Said yes to "Remove NAME?": gone at once, here and from the account's storage.
  func remove(_ friend: Friend) {
    if let user = friend.user { inbox.undelivered.forget(user) }
    withAnimation(.snappy) { friends.remove(friend) }
  }

  func report(_ friend: Friend, _ reason: ReportReason) {
    Task {
      do {
        try await accounts.report(friend.user ?? friend.name, reason: reason)
        blocking = (friend, true)
      } catch {
        Problems.shared.report(error)
      }
    }
  }

  func block(_ friend: Friend) {
    Task {
      do {
        try await accounts.setBlocked(friend.user ?? friend.name, true)
        withAnimation(.snappy) { friends.setBlocked(friend, true) }
      } catch {
        Problems.shared.report(error)
      }
    }
  }

  var settingsButton: some View {
    Button { settings = true } label: {
      // Y and o drawn apart, the o tucked under the Y's right arm, so the glass button stays round.
      HStack(alignment: .lastTextBaseline, spacing: -5) {
        Text("Y").font(.yo(29))
        Text("o").font(.yo(23))
      }
      .fixedSize()
      .frame(width: 32, height: 32)
    }
      .overlay(alignment: .topTrailing) { SupportBadge().offset(x: 4, y: -2) }
      .accessibilityLabel("Settings")
  }
}

#Preview {
  FriendList()
    .environment(Inbox())
    .environment(Friends())
}

/// An invite's friend, as the hub spells it: `known` when already on the list.
struct Invitation {
  let name: String
  let user: String?
  let known: Bool
  /// What is wrong instead ("No Such User", "That’s You"): the alert says so, with only OK.
  var problem: String? = nil
  /// The account key their code said and the hub names too: noted once they are on the list.
  var key: Data? = nil
}

