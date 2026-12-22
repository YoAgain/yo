// Multi-device (spec 2.5): Settings › Devices lists the account's devices; one scanner reads a friend's code or a new
// device's link code; a new device shows its link code under "Got Yo? Sign In". Everything about linking shows only on
// a hub that adds devices (`DeviceLinking.check`).
import SwiftUI
import UIKit
import YoCore

/// Whether the hub adds devices (`YO_ADD_DEVICES`): `/.well-known/yo-hub` says `"link": true`. Asked once per run;
/// a failed ask (no connection) keeps the last answer and asks again next time.
@MainActor enum DeviceLinking {
  private static let key = "devices.linking"
  private static let vaultKey = "devices.vault"
  private static let enforceKey = "devices.vault-enforce"
  /// The last answer, kept for when no answer comes (no connection).
  private(set) static var on: Bool? = UserDefaults.standard.object(forKey: key) as? Bool
  /// Whether the hub keeps vaults (`"vault": true`, Oy spec 2.6), from the same answer.
  private(set) static var vault: Bool? = UserDefaults.standard.object(forKey: vaultKey) as? Bool
  /// Whether the hub has the old path off (`"vault_enforce": true`, issue #20); else the vault is a dry run.
  private(set) static var enforce: Bool? = UserDefaults.standard.object(forKey: enforceKey) as? Bool
  private static var asked = false

  /// Whether the hub offers the vault: only then does the app take the vault's steps at start.
  static func vaultOffered() async -> Bool {
    _ = await check()
    return vault ?? false
  }

  /// The hub's vault mode for this build: not shown (an older build, a pause, a hub without it), the dry run (the
  /// iCloud Keychain item of before stays the account's), or the old path off.
  static func vaultMode() async -> YoVaultMode {
    _ = await check()
    if enforce == true { return .enforced }
    return vault == true ? .dryRun : .notShown
  }

  static func check() async -> Bool {
    if asked, let on { return on }
    var request = URLRequest(url: Hub.url.appending(path: ".well-known/yo-hub"), timeoutInterval: 8)
    request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
    // The build: the hub shows the vault only from its first one (`vault_min_build`).
    request.setValue(AppUpdate.wire, forHTTPHeaderField: "Yo-App")
    if let (data, response) = try? await HubTransport.publicData(for: request),
       let status = (response as? HTTPURLResponse)?.statusCode {
      if status == 200, let features = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
        remember(
          features["link"] as? Bool == true, vault: features["vault"] as? Bool == true,
          enforce: features["vault_enforce"] as? Bool == true)
      } else if status == 404 {
        remember(false, vault: false, enforce: false)  // a hub from before the flag
      }
    }
    return on ?? false
  }

  /// Reads a v1 (`yo-link:`) or v2 (`yo-link2:`) link code via the core.
  nonisolated static func offer(in text: String) -> YoLinkOffer? {
    try? linkOffer(text: text)
  }

  private static func remember(_ value: Bool, vault offered: Bool, enforce enforced: Bool) {
    asked = true
    on = value
    vault = offered
    enforce = enforced
    UserDefaults.standard.set(value, forKey: key)
    UserDefaults.standard.set(offered, forKey: vaultKey)
    UserDefaults.standard.set(enforced, forKey: enforceKey)
  }
}

/// One of the account's devices as the pages show it.
struct OwnDevice: Sendable, Identifiable, Equatable {
  let number: UInt8
  let lastSeen: Date
  let app: String
  /// The name the account's vault keeps for it (Oy spec 2.6), if any.
  let given: String?
  var id: UInt8 { number }

  init(_ device: YoDevice) {
    number = device.number
    lastSeen = Date(timeIntervalSince1970: Double(device.lastSeenMs) / 1000)
    app = device.app
    given = device.name.flatMap { $0.isEmpty ? nil : $0 }
  }

  private var platform: DevicePlatform { DevicePlatform(app: app) }

  var name: String { given ?? platform.name ?? "Device \(number)" }  // l10n: core (the linking page)

  var symbol: String { platform.symbol }

  var color: Color {
    switch platform.id {
    case "ios", "watchos", "watch": .blue
    case "android", "wearos": .green
    default: .gray
    }
  }

  /// The hub keeps last seen to the hour and writes it once a day (spec 1), so only the day is told (as Signal's
  /// "Last active"): "55 minutes ago" for a device linked a minute ago was the hour's rounding.
  var lastSeenText: String {
    let calendar = Calendar.current
    if calendar.isDateInToday(lastSeen) { return "active today" }  // l10n: core
    if calendar.isDateInYesterday(lastSeen) { return "active yesterday" }  // l10n: core
    return "active " + lastSeen.formatted(date: .abbreviated, time: .omitted)
  }

  /// `name` in Settings' language (the linking page keeps the English).
  @MainActor var settingsName: String {
    given ?? platform.name.map { $0 == "Computer" ? tr("Computer") : $0 } ?? tr("Device %lld", Int(number))
  }

  /// `lastSeenText` in Settings' language.
  @MainActor var settingsLastSeen: String {
    let calendar = Calendar.current
    if calendar.isDateInToday(lastSeen) { return tr("active today") }
    if calendar.isDateInYesterday(lastSeen) { return tr("active yesterday") }
    return tr("active %@", lastSeen.formatted(Date.FormatStyle(date: .abbreviated, time: .omitted).locale(SettingsLanguage.shared.locale)))
  }
}

extension AccountStore {
  func ownDevices() async throws -> [OwnDevice] {
    try await ownDevicesAndMine().devices
  }

  /// The account's devices and this one's number, off the main actor (the client may be busy receiving).
  func ownDevicesAndMine() async throws -> (devices: [OwnDevice], mine: UInt8) {
    guard let client else { throw AccountError.hub(.State) }
    return try await Hub.run { (try client.ownDevices().map(OwnDevice.init), client.deviceNumber()) }
  }

  func removeDevice(_ number: UInt8) async throws {
    guard let client else { throw AccountError.hub(.State) }
    try await Hub.run { try client.removeDevice(number: number) }
  }

  /// Names this device for the account's devices (kept in the vault, Oy spec 2.6).
  func nameThisDevice(_ name: String) async throws {
    guard let client else { throw AccountError.hub(.State) }
    try await Hub.run { try client.setDeviceName(name: name) }
  }

  /// The ways back into the account (Oy spec 2.6): the vault's doors and the nudge; none without a vault.
  func waysBack() async -> WaysBack? {
    guard let client else { return nil }
    let cloud = FileManager.default.ubiquityIdentityToken != nil
    let own = await keychainOpens()
    let door = ownDoor
    let aside = account.flatMap { SyncedAccount.doorAside($0.userID) }
    return try? await Hub.run { () -> WaysBack? in
      guard client.hasVault() else { return nil }
      return WaysBack(client.vaultDoors(), client.backupStatus(cloudSignedIn: cloud && own), own: own,
        ownDoor: [door, aside].contains { $0.map { client.keychainDoorCurrent(secret: $0) } ?? false })
    }
  }

  /// The keychain door's secret in this iPhone's iCloud Keychain item.
  private var ownDoor: Data? {
    account.flatMap { SyncedAccount.load($0.userID) }.flatMap { syncedItemDoor(item: $0) }
  }

  /// This iPhone's own iCloud Keychain has the account and opens it: "On" in Security and in Ways Back alike. A door
  /// another device renewed since opens nothing any more, nor does the account key alone once the vault holds.
  func keychainOpens() async -> Bool {
    guard let client, keychainRecoveryActive else { return false }
    let door = ownDoor
    return (try? await Hub.run { door.map { client.keychainDoorCurrent(secret: $0) } ?? !client.vaultEnforced() }) ?? false
  }

  func approveLink(_ offer: YoLinkOffer) async throws {
    guard let client else { throw AccountError.hub(.State) }
    try await Hub.run { try client.linkApprove(offer: offer) }
  }
}

/// Settings › Devices: every device of the account, this one marked; the others can be removed.
@MainActor
struct DevicesPage: View {
  @Environment(AccountStore.self) private var accounts
  @State private var devices: [OwnDevice] = []
  @State private var mine: UInt8?
  @State private var removing: OwnDevice?
  @State private var scanning = false
  @State private var problem: String?
  @State private var ways: WaysBack?
  @State private var naming = false
  @State private var newName = ""

  var body: some View {
    Form {
      if let ways { WaysBackSection(ways: ways) }
      Section {
        Button { scanning = true } label: {
          ChevronRow {
            DisclosureChevron()
          } label: {
            Label(tr("Add Device"), systemImage: "qrcode").labelStyle(Tile(.amethyst))
          }
        }
        .tint(Color(.label))
        .accessibilityIdentifier("devices.add")
      }
      Section {
        ForEach(devices) { device in
          HStack {
            Label {
              VStack(alignment: .leading, spacing: 2) {
                Text(device.settingsName)
                Text(device.number == mine ? tr("This Device") : device.settingsLastSeen)
                  .font(.footnote)
                  .foregroundStyle(.secondary)
              }
            } icon: {
              Image(systemName: device.symbol)
            }
            .labelStyle(Tile(device.color))
            Spacer(minLength: 0)
            if device.number != mine {
              Button(tr("Remove"), role: .destructive) { removing = device }
                .buttonStyle(.borderless)
            } else if ways != nil {
              Button(tr("Rename")) {
                newName = device.given ?? ""
                naming = true
              }
              .buttonStyle(.borderless)
            }
          }
        }
      } header: {
        Text(tr("%lld of 16 Devices", devices.count))
      }
      ServicesSection()
    }
    .navigationTitle(tr("Devices"))
    .accessibilityIdentifier("devices.page")
    .refreshable { await load() }
    .task { await load() }
    .sheet(isPresented: $scanning, onDismiss: { Task { await load() } }) {
      // Half height: the camera in a card.
      NavigationStack { ScanPage(close: { scanning = false }, done: { scanning = false }) }
        .sheetDetents([.medium])
        .presentationBackground(Color(.systemGroupedBackground))  // opaque, as Settings: no see-through glass
        .systemAppearance().appObjects()
    }
    .alert(tr("Remove %@?", removing?.settingsName ?? ""), isPresented: $removing.isPresent) {
      Button(tr("Remove"), role: .destructive) {
        if let device = removing { Task { await remove(device) } }
      }
      Button(tr("Cancel"), role: .cancel) { removing = nil }
    } message: {
      Text(tr("It gets signed out and can’t send or get Yos until it’s linked again."))
    }
    .alert(tr("Name This Device"), isPresented: $naming) {
      TextField(tr("Name"), text: $newName)
      Button(tr("Save")) { Task { await rename() } }
      Button(tr("Cancel"), role: .cancel) {}
    } message: {
      Text(tr("Only your devices can read it."))
    }
    .settingsProblemAlert($problem)
  }

  private func load() async {
    do { (devices, mine) = try await accounts.ownDevicesAndMine() } catch { problem = Problems.words(for: error) }
    ways = await accounts.waysBack()
  }

  private func rename() async {
    do {
      try await accounts.nameThisDevice(String(newName.prefix(32)))
      await load()
    } catch {
      problem = Problems.words(for: error)
    }
  }

  private func remove(_ device: OwnDevice) async {
    do {
      try await accounts.removeDevice(device.number)
      withAnimation { devices.removeAll { $0.number == device.number } }
    } catch {
      problem = Problems.words(for: error)
    }
  }
}

/// The one scanner: a friend's code adds the friend, a new device's link code links it (after one confirming tap).
@MainActor
struct ScanPage: View {
  /// Closes the scanner with nothing done (nil: the sheet around it has its own close button).
  var close: (() -> Void)?
  /// Closes it and what opened it: a friend is added on the list, or a device linked.
  var done: () -> Void
  @Environment(AccountStore.self) private var accounts
  @State private var linking = DeviceLinking.on == true
  @State private var pasting = false
  @State private var pasted = ""
  @State private var problem: String?
  @State private var friend: String?
  @State private var offer: YoLinkOffer?
  @State private var scannerKey = 0

  var body: some View {
    Form {
      // While a code is pasted the camera steps aside, so the field and Link stay above the keyboard.
      if !pasting {
      Section {
        Group {
          if QRScanner.isAvailable {
            QRScanner { read($0) }.id(scannerKey)
          } else {
            ContentUnavailableView(tr("No Camera"), systemImage: "camera")
          }
        }
        .frame(height: 300)
        .listRowInsets(EdgeInsets())
      }
      }
      if let problem {
        Section { Text(problem).foregroundStyle(.red) }
      }
      // The camera alone; a code is pasted only in a debug build (the simulator has no camera).
      #if DEBUG
      Section {
        Button { withAnimation { pasting.toggle() } } label: {
          Label(tr("Paste Code Instead"), systemImage: "doc.on.clipboard").labelStyle(Tile(.blue))
        }
        .tint(Color(.label))
        .accessibilityIdentifier("scan.paste")
        if pasting {
          TextField(tr("Code"), text: $pasted)
            .font(.footnote.monospaced())
            .submitLabel(.go)
            .onSubmit { read(pasted) }
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .accessibilityIdentifier("scan.code")
          Button(tr("Link")) { read(pasted) }
            .disabled(pasted.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            .accessibilityIdentifier("scan.link")
        }
      }
      #endif
    }
    .navigationTitle(tr("Scan"))
    .navigationBarTitleDisplayMode(.inline)
    .toolbar {
      if let close { ToolbarItem(placement: .topBarLeading) { Button(role: .close) { close() } } }
    }
    .task { linking = await DeviceLinking.check() }
    .alert(tr("Add %@?", friend ?? ""), isPresented: $friend.isPresent) {
      Button(tr("Add")) {
        Invite.shared.pending = friend
        friend = nil
        done()
      }
      Button(tr("Cancel"), role: .cancel) { friend = nil; scannerKey += 1 }
    } message: {
      Text(tr("%1$@ can Yo you and you can Yo %1$@.", friend ?? ""))
    }
    .sheet(item: Binding(get: { offer.map(OfferBox.init) }, set: { offer = $0?.offer; if $0 == nil { scannerKey += 1 } })) { box in
      LinkConfirmSheet(offer: box.offer) {
        offer = nil
        done()
      } cancel: {
        offer = nil
        scannerKey += 1
      }
      .systemAppearance().appObjects()
    }
  }

  private func read(_ raw: String) {
    let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    problem = nil
    if let found = DeviceLinking.offer(in: text) {
      // Asked of the hub once per run: a code scanned before its answer came waits for it.
      Task {
        if await DeviceLinking.check() {
          offer = found
        } else {
          problem = tr("That isn’t a current Yo link code.")
          scannerKey += 1
        }
      }
    } else if isLinkCode(text: text) {
      problem = tr("That isn’t a current Yo link code.")
      scannerKey += 1
    } else if let url = URL(string: text), let name = Invite.name(in: url) {
      friend = name
    } else {
      problem = linking ? tr("That isn’t a Yo code.") : tr("That isn’t a friend’s code.")
      scannerKey += 1
    }
  }
}

struct OfferBox: Identifiable {
  let offer: YoLinkOffer
  var id: String { offer.id }
}

/// One confirming tap before this account goes to the device that showed the code.
@MainActor
struct LinkConfirmSheet: View {
  let offer: YoLinkOffer
  var linked: () -> Void
  var cancel: () -> Void
  @Environment(AccountStore.self) private var accounts
  @Environment(Inbox.self) private var inbox
  @State private var busy = false
  @State private var problem: String?
  @State private var dead = false

  var body: some View {
    VStack(spacing: 16) {
      Image(systemName: "iphone")
        .font(.system(size: 44))
        .foregroundStyle(Color.amethyst)
        .padding(.top, 28)
      Text(tr("Link this device?")).font(.title2.bold())
      Text(
        tr("This device gets access to your account: your name, friends and Yos. Only continue if the code is on a device in front of you.")
      )
      .multilineTextAlignment(.center)
      .foregroundStyle(.secondary)
      if let problem { Text(problem).font(.footnote).foregroundStyle(.red).multilineTextAlignment(.center) }
      Spacer(minLength: 0)
      HStack(spacing: 12) {
        if dead {
          Button { cancel() } label: { Text(tr("Scan Again")).frame(maxWidth: .infinity, minHeight: 40) }
            .buttonStyle(.glassProminent)
            .tint(.amethyst)
        } else {
          Button { cancel() } label: { Text(tr("Cancel")).frame(maxWidth: .infinity, minHeight: 40) }
            .buttonStyle(.glass)
          Button { Task { await approve() } } label: {
            Group { if busy { ProgressView() } else { Text(tr("Link")) } }.frame(maxWidth: .infinity, minHeight: 40)
          }
          .buttonStyle(.glassProminent)
          .tint(.amethyst)
          .disabled(busy)
          .accessibilityIdentifier("link.confirm")
        }
      }
    }
    .padding(.horizontal, 24)
    .padding(.bottom, 16)
    .sheetDetents([.medium])
    .presentationDragIndicator(.visible)
    .interactiveDismissDisabled(busy)
  }

  private func approve() async {
    busy = true
    problem = nil
    defer { busy = false }
    do {
      try await accounts.approveLink(offer)
      // The bar on the list says so at once (the core tells of the new device only at its next roster).
      withAnimation(.smooth) { inbox.deviceLinked = true }
      linked()
    } catch YoError.Refused(let status) where status == 404 || status == 409 {
      // The hub forgets a used code once the new device took its answer: a 404 from then on, as an expired one.
      problem = tr("This code expired or was already used. Make a new one on the new device.")
      dead = true
    } catch {
      problem = Problems.words(for: error)
    }
  }
}

// settings-l10n: off (the list's bar and the new device's linking page are the core: English)
/// A bar on top of the list after another device joined the account, the Yo way (as the notifications bar): a
/// tap opens Settings › Devices; × or a swipe sideways lets it go.
struct DeviceLinkedBar: View {
  /// Camera mode: no bar.
  var hidden = false
  @Environment(Inbox.self) private var inbox
  @Environment(\.rowMetrics) private var rowMetrics
  @State private var showingDevices = false
  @State private var drag: CGFloat = 0

  var body: some View {
    VStack(spacing: 0) {
      if inbox.deviceLinked && !hidden {
        ZStack(alignment: .trailing) {
          Button { showingDevices = true } label: {
            Text("New Device Linked")
              .font(.yo(rowMetrics.font))
              .foregroundStyle(.white)
              .lineLimit(1)
              .minimumScaleFactor(0.5)
              .padding(.horizontal, 56)
              .frame(maxWidth: .infinity)
              .frame(height: rowMetrics.baseHeight)
              .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          .accessibilityHint("Opens your devices")
          Button("Close", systemImage: "xmark") { dismiss() }
            .labelStyle(.iconOnly)
            .font(.title3.weight(.bold))
            .foregroundStyle(.white)
            .frame(width: 44, height: 44)
            .padding(.trailing, 8)
            .accessibilityIdentifier("devices.bar.close")
        }
        .background(Color(hex: 0x2980B9))  // belize hole, one of the bars' own colours
        .offset(x: drag)
        .gesture(
          DragGesture(minimumDistance: 20)
            .onChanged { drag = $0.translation.width }
            .onEnded { value in
              if abs(value.translation.width) > 80 { dismiss() } else { withAnimation(.snappy) { drag = 0 } }
            }
        )
        .transition(.move(edge: .top).combined(with: .opacity))
        .accessibilityIdentifier("devices.bar")
        .sheet(isPresented: $showingDevices, onDismiss: dismiss) {
          NavigationStack {
            DevicesPage().toolbar {
              ToolbarItem(placement: .topBarLeading) { Button(role: .close) { showingDevices = false } }
            }
          }
          .sheetDetents([.medium, .large])
          .systemAppearance().appObjects()
        }
      }
    }
  }

  private func dismiss() {
    withAnimation(.smooth) { inbox.deviceLinked = false }
    drag = 0
  }
}

/// A new device: its link code for the other device to scan, then the account it hands over.
@MainActor
struct LinkThisDevicePage: View {
  var close: () -> Void
  @Environment(AccountStore.self) private var accounts
  private enum Phase: Equatable { case starting, showing, linking, replace([OwnDevice]), failed(String) }
  @State private var phase = Phase.starting
  @State private var request: YoLinkRequest?
  @State private var linked: YoLinked?
  @State private var until = Date.now.addingTimeInterval(600)
  @State private var showCode = false
  @State private var pick: UInt8?
  @State private var busy = false
  @State private var problem: String?
  /// Counted by Try Again: the page's one task, so closing it ends the try under way whichever it is.
  @State private var attempt = 0

  var body: some View {
    NavigationStack {
      ScrollView {
        VStack(spacing: 16) {
          content
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 16)
        .frame(maxWidth: .infinity)
      }
      .scrollBounceBehavior(.basedOnSize)
      .background(Color.amethyst.ignoresSafeArea())
      .toolbar {
        // Not while it registers (as Android): what is under way at the hub cannot be taken back.
        if phase != .linking, !busy {
          ToolbarItem(placement: .topBarLeading) { Button(role: .close) { cancel() } }
        }
      }
    }
    .foregroundStyle(.white)
    .preferredColorScheme(.dark)
    .task(id: attempt) { await run() }
  }

  @ViewBuilder private var content: some View {
    switch phase {
    case .starting:
      ProgressView().padding(.top, 80)
    case .showing:
      Text("Link This Device").font(.yo(28)).multilineTextAlignment(.center)
      Text("On your other device, open Yo and scan this code with Yo’s camera.")
        .font(.subheadline)
        .multilineTextAlignment(.center)
        .opacity(0.85)
      if let request {
        RecoveryQRView(key: request.text, size: 220)
          .accessibilityLabel("QR code to link this device")
        HStack(spacing: 8) {
          ProgressView()
          Text("Waiting for your other device… · expires in ") + Text(until, style: .timer)
        }
        .font(.footnote.weight(.semibold))
        .opacity(0.85)
        if showCode {
          Text(request.text)
            .font(.caption.monospaced())
            .textSelection(.enabled)
            .padding(10)
            .background(.white.opacity(0.2), in: .rect(cornerRadius: 14))
            .accessibilityIdentifier("link.code")
        }
        PrimaryButton(showCode ? "Copy Code" : "Can’t Scan? Show Code") {
          if showCode { UIPasteboard.general.string = request.text } else { showCode = true }
        }
        .accessibilityIdentifier("link.showCode")
      }
    case .linking:
      ProgressView().padding(.top, 80)
      Text("Linking…").font(.yo(28))
      Text("Getting your account from your other device.").font(.subheadline).opacity(0.85)
    case .replace(let devices):
      Text("16 Devices").font(.yo(28))
      Text("Your account has the most devices it can have. Choose one to remove; it gets signed out.")
        .font(.subheadline)
        .multilineTextAlignment(.center)
        .opacity(0.85)
      VStack(spacing: 8) {
        ForEach(devices) { device in
          Button { pick = device.number } label: {
            HStack(spacing: 12) {
              Label {
                VStack(alignment: .leading, spacing: 2) {
                  Text(device.name).foregroundStyle(.black)
                  // Not `.secondary`: on this page that is a white one.
                  Text(device.lastSeenText).font(.footnote).foregroundStyle(.black.opacity(0.6))
                }
              } icon: {
                Image(systemName: device.symbol)
              }
              .labelStyle(Tile(device.color))
              Spacer(minLength: 0)
              if pick == device.number { Image(systemName: "checkmark").foregroundStyle(Color.amethyst) }
            }
            .padding(.horizontal, 16)
            .frame(minHeight: 52)
            .background(.white, in: .capsule)
          }
          .buttonStyle(.plain)
        }
      }
      Note(problem)
      PrimaryButton("Remove and Link", busy: busy) { Task { await replace() } }
        .disabled(pick == nil || busy)
    case .failed(let text):
      Text("Link This Device").font(.yo(28))
      Note(text)
      PrimaryButton("Try Again") { attempt += 1 }
    }
  }

  private func run() async {
    // Try Again after a lost answer: the same registration goes on (as Android), no second device.
    if let linked {
      phase = .linking
      return await register(linked, replace: nil)
    }
    phase = .starting
    showCode = false
    let transport = Hub.transport
    let opened: YoLinkRequest
    do {
      opened = try await Hub.run(reportErrors: false) { try linkStart(transport: transport) }
    } catch {
      phase = .failed((error as? YoError).map { AccountError.hub($0).errorDescription ?? "" } ?? "No connection. Try again when connected.")
      return
    }
    request = opened
    until = .now.addingTimeInterval(600)
    phase = .showing
    while !Task.isCancelled, Date.now < until {
      do {
        if let got = try await Hub.run(reportErrors: false, { try linkWait(transport: transport, request: opened, waitS: 25) }) {
          guard !Task.isCancelled else { return }  // closed meanwhile
          linked = got
          phase = .linking
          await register(got, replace: nil)
          return
        }
      } catch YoError.Refused(let status) where status == 404 {
        break
      } catch {
        try? await Task.sleep(for: .seconds(2))
      }
    }
    if !Task.isCancelled { phase = .failed("The code expired. Make a new one.") }
  }

  /// Its registration, saved if its answer was lost, goes too, and its device at the hub if it got there.
  private func cancel() {
    if linked != nil { accounts.cancelRegistration() }
    close()
  }

  // settings-l10n: on
  /// Full with fewer than 16 devices: the hub gives the place of a removed one again only after ten minutes.
  private func limitText(_ devices: Int) -> String {
    devices < 16
      ? tr("The place of a device you removed is free after 10 minutes. Try again then.")
      : tr("Your account has 16 devices. Remove one on your other device in Yodentity › Devices, then try again.")
  }
  // settings-l10n: off

  private func register(_ got: YoLinked, replace: UInt8?) async {
    do {
      try await accounts.link(got, replace: replace)
      close()
    } catch AccountError.hub(.DeviceLimit(let devices)) {
      if got.vault != nil {
        // Vault linking cannot pass a replacement slot; free one on the other device first.
        linked = nil
        phase = .failed(limitText(devices.count))
      } else {
        pick = nil
        phase = .replace(devices.map(OwnDevice.init))
      }
    } catch {
      if replace != nil {
        problem = Problems.words(for: error)
      } else {
        phase = .failed(Problems.words(for: error))
      }
    }
  }

  private func replace() async {
    guard let linked, let pick else { return }
    busy = true
    defer { busy = false }
    await register(linked, replace: pick)
  }
}

// settings-l10n: on

/// The ways back into the account (Oy spec 2.6), as the page shows them: each door's state and the nudge.
struct WaysBack: Sendable, Equatable {
  enum Nudge: Sendable { case none, secondWay, onlyThisDevice }
  let recoveryKey: String
  let passkey: String
  /// This iPhone's own iCloud Keychain, as Security shows it.
  let keychain: String
  /// Another device's cloud copy: the vault does not say whose (an Android's Google backup), nor whether it ever got
  /// there, only whether it was used.
  let cloud: String?
  let nudge: Nudge

  init(_ doors: [YoVaultDoor], _ status: YoBackupStatus, own: Bool, ownDoor: Bool) {
    let door = { (kind: UInt8) in doors.first { $0.kind == kind } }
    let passkeyCount = doors.filter { $0.kind == 2 }.count
    recoveryKey = door(1).map { $0.confirmed ? trKey("Saved") : trKey("Not confirmed") } ?? trKey("Off")
    passkey = passkeyCount == 0 ? trKey("Off") : "\(passkeyCount)"
    keychain = own ? trKey("On") : trKey("Off")
    cloud = ownDoor ? nil : door(3).map { $0.confirmed ? trKey("Used") : trKey("Not confirmed") }
    nudge =
      switch status {
      case .keychainOnly: .secondWay
      case .onlyThisDevice: .onlyThisDevice
      default: .none
      }
  }
}

/// Settings › Devices, "Ways Back": the doors into the account's vault (Oy spec 2.6) and what to add.
struct WaysBackSection: View {
  let ways: WaysBack

  var body: some View {
    Section {
      row("key.fill", tr("Recovery Key"), tr(ways.recoveryKey))
      row("person.badge.key.fill", tr("Passkeys"), tr(ways.passkey))
      if let cloud = ways.cloud { row("cloud.fill", tr("Cloud Backup"), tr(cloud)) }
      row("key.icloud.fill", tr("iCloud Keychain"), tr(ways.keychain))
    } header: {
      Text(tr("Ways Back"))
    } footer: {
      switch ways.nudge {
      case .none: EmptyView()
      case .secondWay: Text(tr("Add a second way back: save your recovery key or add a passkey."))
      case .onlyThisDevice:
        Text(tr("Only this device can get into your account. Save your recovery key or add a passkey now."))
          .foregroundStyle(.red)
      }
    }
  }

  private func row(_ symbol: String, _ title: String, _ value: String) -> some View {
    LabeledContent {
      Text(value).foregroundStyle(.secondary)
    } label: {
      Label(title, systemImage: symbol).labelStyle(Tile(.amethyst))
    }
  }
}
