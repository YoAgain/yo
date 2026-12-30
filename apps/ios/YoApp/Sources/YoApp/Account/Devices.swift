// Multi-device (spec 2.5): Settings › Devices lists the account's devices; one scanner reads a friend's code or a new
// device's link code; a new device shows its link code under "Got Yo? Sign In". Everything about linking shows only on
// a hub that adds devices (`DeviceLinking.check`).
import SwiftUI
import UIKit
import YoCore

/// Whether the hub adds devices (`YO_ADD_DEVICES`): `/.well-known/yo-hub` says `"link": true`. Asked at start and once
/// a day while Yo runs; a failed ask (no connection) keeps the last answer and asks again next time.
@MainActor enum DeviceLinking {
  private static let key = "devices.linking"
  private static let vaultKey = "devices.vault"
  private static let enforceKey = "devices.vault-enforce"
  private static let groupSendKey = "devices.group-send"
  private static let refreshInterval: TimeInterval = 24 * 3600
  /// The last answer, kept for when no answer comes (no connection).
  private(set) static var on: Bool? = UserDefaults.standard.object(forKey: key) as? Bool
  /// Whether the hub keeps vaults (`"vault": true`, Oy spec 2.6), from the same answer.
  private(set) static var vault: Bool? = UserDefaults.standard.object(forKey: vaultKey) as? Bool
  /// Whether the hub has the old path off (`"vault_enforce": true`, issue #20); else the vault is a dry run.
  private(set) static var enforce: Bool? = UserDefaults.standard.object(forKey: enforceKey) as? Bool
  /// Whether the hub takes one message for several accounts of a group (`"group_send": true`, Oy spec 3.4).
  private(set) static var groupSend: Bool? = UserDefaults.standard.object(forKey: groupSendKey) as? Bool
  /// When the hub last answered `/.well-known/yo-hub` in this run; nil until it has.
  private(set) static var askedAt: Date?

  /// Whether the hub offers the vault: only then does the app take the vault's steps at start.
  static func vaultOffered() async -> Bool {
    _ = await check()
    return vault ?? false
  }

  /// Whether the hub said so this run (`check`), not only the last time.
  static var heard: Bool { askedAt != nil }

  /// Whether `/.well-known/yo-hub` has not been answered yet in this run, or at least a day ago.
  static var due: Bool { askedAt.map { Date().timeIntervalSince($0) >= refreshInterval } ?? true }

  /// Whether the hub said this run that the old path still holds.
  static var oldPathHolds: Bool { heard && enforce == false }

  /// The hub's vault mode for this build: not shown (an older build, a pause, a hub without it), the dry run (the
  /// iCloud Keychain item of before stays the account's), or the old path off.
  static func vaultMode() async -> YoVaultMode {
    _ = await check()
    if enforce == true { return .enforced }
    return vault == true ? .dryRun : .notShown
  }

  /// What the hub says it offers this build (`/.well-known/yo-hub`), asked now.
  private static var request: URLRequest {
    var request = URLRequest(url: Hub.url.appending(path: ".well-known/yo-hub"), timeoutInterval: 8)
    request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
    // The build: the hub shows the vault only from its first one (`vault_min_build`).
    request.setValue(AppUpdate.wire, forHTTPHeaderField: "Yo-App")
    return request
  }

  static func check(force: Bool = false) async -> Bool {
    if !force, !due, let on { return on }
    if let (data, response) = try? await HubTransport.publicData(for: request),
       let status = (response as? HTTPURLResponse)?.statusCode {
      if status == 200, let features = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
        remember(
          features["link"] as? Bool == true, vault: features["vault"] as? Bool == true,
          enforce: features["vault_enforce"] as? Bool == true, groupSend: features["group_send"] as? Bool == true)
      } else if status == 404 {
        remember(false, vault: false, enforce: false, groupSend: false)  // a hub from before the flag
      }
    }
    return on ?? false
  }

  /// Reads a v1 (`yo-link:`) or v2 (`yo-link2:`) link code via the core.
  nonisolated static func offer(in text: String) -> YoLinkOffer? {
    try? linkOffer(text: text)
  }

  private static func remember(_ value: Bool, vault offered: Bool, enforce enforced: Bool, groupSend sendOnce: Bool) {
    askedAt = Date()
    on = value
    vault = offered
    enforce = enforced
    groupSend = sendOnce
    UserDefaults.standard.set(value, forKey: key)
    UserDefaults.standard.set(offered, forKey: vaultKey)
    UserDefaults.standard.set(enforced, forKey: enforceKey)
    UserDefaults.standard.set(sendOnce, forKey: groupSendKey)
  }
}

/// One of the account's devices as the pages show it.
struct OwnDevice: Sendable, Identifiable, Equatable {
  let number: UInt8
  let lastSeen: Date
  /// When it registered, as the hub says it: with the number, which device it is.
  let created: UInt64
  let app: String
  /// The name the account's vault keeps for it (Oy spec 2.6), if any.
  let given: String?
  /// When it was linked (to the hour at the hub); only for one named as another of the account's.
  private(set) var linked: Date?
  /// Another one of the account's is named the same: its number is shown too.
  private(set) var same = false
  var id: UInt8 { number }

  /// The account's `devices`, those named the same told apart.
  static func all(_ devices: [YoDevice]) -> [OwnDevice] {
    let listed = devices.map(OwnDevice.init)
    let same = sameNamed(listed.map { ($0.number, $0.name) })
    return zip(listed, devices).map { own, device in
      guard same.contains(own.number) else { return own }
      var own = own
      own.same = true
      own.linked = device.createdAtMs > 0 ? Date(timeIntervalSince1970: Double(device.createdAtMs) / 1000) : nil
      return own
    }
  }

  private init(_ device: YoDevice) {
    number = device.number
    lastSeen = Date(timeIntervalSince1970: Double(device.lastSeenMs) / 1000)
    created = device.createdAtMs
    app = device.app
    given = device.name.flatMap { $0.isEmpty ? nil : $0 }
  }

  private var platform: DevicePlatform { DevicePlatform(app: app) }

  var name: String { numbered(given ?? platform.name ?? "Device \(number)") }  // l10n: core (the linking page)

  private func numbered(_ name: String) -> String { same ? "\(name) (\(number))" : name }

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
    let seen =
      if calendar.isDateInToday(lastSeen) {
        "active today"  // l10n: core
      } else if calendar.isDateInYesterday(lastSeen) {
        "active yesterday"  // l10n: core
      } else {
        "active " + lastSeen.formatted(date: .abbreviated, time: .omitted)
      }
    guard let linked else { return seen }
    return seen + " · linked " + linked.formatted(date: .abbreviated, time: .omitted)  // l10n: core
  }

  /// `name` in Settings' language (the linking page keeps the English).
  @MainActor var settingsName: String {
    numbered(given ?? platform.name.map { $0 == "Computer" ? tr("Computer") : $0 } ?? tr("Device %lld", Int(number)))
  }

  /// `lastSeenText` in Settings' language; `mine`: this device.
  @MainActor func settingsLastSeen(mine: Bool) -> String {
    let calendar = Calendar.current
    let day = Date.FormatStyle(date: .abbreviated, time: .omitted).locale(SettingsLanguage.shared.locale)
    let seen =
      if mine {
        tr("This Device")
      } else if calendar.isDateInToday(lastSeen) {
        tr("active today")
      } else if calendar.isDateInYesterday(lastSeen) {
        tr("active yesterday")
      } else {
        tr("active %@", lastSeen.formatted(day))
      }
    return linked.map { seen + " · " + tr("linked %@", $0.formatted(day)) } ?? seen
  }
}

extension AccountStore {
  /// How many the account has, without those on their way out.
  func deviceCount() async throws -> Int { removed.shown(try await listedDevices().devices).count }

  func ownDevicesAndMine() async throws -> (devices: [OwnDevice], mine: UInt8) {
    let (devices, mine) = try await listedDevices()
    return (OwnDevice.all(devices), mine)
  }

  /// The account's devices as the hub lists them and this one's number, off the main actor (the client may be busy
  /// receiving).
  func listedDevices() async throws -> (devices: [YoDevice], mine: UInt8) {
    guard let client else { throw AccountError.hub(.State) }
    return try await Hub.run { (try client.ownDevices(), client.deviceNumber()) }
  }

  /// Takes a device out now, for who waits for it. An error only where the hub still has it or cannot be asked.
  func takeOut(_ device: OwnDevice) async throws {
    guard let client else { throw AccountError.hub(.State) }
    defer { devicesChanged() }
    switch try await Hub.run({ try client.takeOutDevice(number: device.number, createdAtMs: device.created) }) {
    case .gone: return
    case .listed(let problem): throw NotRemoved(problem: problem)
    case .unknown: throw NotRemoved(problem: .noConnection)
    }
  }

  /// Names this device for the account's devices (kept in the vault, Oy spec 2.6).
  func nameThisDevice(_ name: String) async throws {
    guard let client else { throw AccountError.hub(.State) }
    try await Hub.run { try client.setDeviceName(name: name) }
  }

  /// The ways back into the account (Oy spec 2.6): the vault's doors and the nudge; none without a vault.
  /// Whether iCloud is signed in iOS tells only an app with the iCloud capability (Apple QA1935), which Yo does not need:
  /// this iPhone’s own item counts, as for the red dot.
  func waysBack() async -> WaysBack? {
    guard let client else { return nil }
    let own = await keychainOpens()
    let door = ownDoor
    let aside = account.flatMap { try? SyncedAccount.doorAside($0.userID) }
    return try? await Hub.run { () -> WaysBack? in
      guard client.hasVault() else { return nil }
      let status = client.backupStatus(cloudSignedIn: own)
      var devices: Int?
      if case .onlyThisDevice = status { devices = try? client.ownDevices().count }
      return WaysBack(client.vaultDoors(), status,
        ownDoors: [door, aside].compactMap { $0.flatMap { keychainDoorId(secret: $0) } }, devices: devices)
    }
  }

  /// The keychain door's secret in this iPhone's iCloud Keychain item.
  private var ownDoor: Data? {
    account.flatMap { SyncedAccount.load($0.userID) }.flatMap { syncedItemDoor(item: $0) }
  }

  /// This iPhone's own iCloud Keychain has the account and opens it: "On" in Security. A door
  /// taken out since opens nothing any more, nor does the account key alone once the vault holds.
  func keychainOpens() async -> Bool {
    guard let client, keychainRecoveryActive else { return false }
    let door = ownDoor
    return (try? await Hub.run { door.map { client.keychainDoorCurrent(secret: $0) } ?? !client.vaultEnforced() }) ?? false
  }

  /// Whether the code still takes an answer; `Refused` 404 or 409: no.
  func checkLink(_ offer: YoLinkOffer) async throws {
    guard let client else { throw AccountError.hub(.State) }
    try await Hub.run { try client.linkCheck(offer: offer) }
  }

  func approveLink(_ offer: YoLinkOffer) async throws -> YoClient {
    guard let client else { throw AccountError.hub(.State) }
    try await Hub.run { try client.linkApprove(offer: offer) }
    return client
  }
}

/// Settings › Devices: every device of the account, this one marked; the others can be removed.
@MainActor
struct DevicesPage: View {
  @Environment(AccountStore.self) private var accounts
  @State private var listed: [YoDevice] = []
  @State private var mine: UInt8?
  @State private var removing: OwnDevice?
  @State private var scanning = false
  @State private var problem: String?
  @State private var naming = false
  @State private var newName = ""

  private var devices: [OwnDevice] { OwnDevice.all(accounts.removed.shown(listed)) }

  var body: some View {
    let devices = devices
    Form {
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
      } footer: {
        // Above the list: under sixteen devices nobody would see it.
        if !accounts.removed.waiting.isEmpty {
          Text(tr("Still removing %@", accounts.removed.waiting.formatted(.list(type: .and).locale(SettingsLanguage.shared.locale))))
            .accessibilityIdentifier("devices.waiting")
        }
      }
      Section {
        ForEach(devices) { device in
          HStack {
            Label {
              VStack(alignment: .leading, spacing: 2) {
                Text(device.settingsName)
                Text(device.settingsLastSeen(mine: device.number == mine))
                  .font(.footnote)
                  .foregroundStyle(.secondary)
                if accounts.removed.failed(device) {
                  Text(tr("Not removed, still signed in")).font(.footnote).foregroundStyle(.red)
                }
              }
            } icon: {
              Image(systemName: device.symbol)
            }
            .labelStyle(Tile(device.color))
            Spacer(minLength: 0)
            if device.number != mine {
              Button(tr("Remove"), role: .destructive) { removing = device }
                .buttonStyle(.borderless)
            } else if accounts.hasVault {  // the vault keeps the name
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
    }
    .animation(.default, value: devices)
    .navigationTitle(tr("Devices"))
    .accessibilityIdentifier("devices.page")
    .refreshable {
      accounts.removed.again()
      await load()
    }
    .task {
      await load()
      problem = accounts.removed.seen() ?? problem
    }
    .onChange(of: accounts.removed.changes) {
      listed.removeAll { accounts.removed.gone($0) }
      if let failed = accounts.removed.seen() { problem = failed }
    }
    .sheet(isPresented: $scanning, onDismiss: { Task { await load() } }) {
      // Half height: the camera in a card.
      NavigationStack { ScanPage(close: { scanning = false }, done: { scanning = false }) }
        .sheetDetents([.medium])
        .presentationBackground(Color(.systemGroupedBackground))  // opaque, as Settings: no see-through glass
        .systemAppearance().appObjects()
    }
    .alert(tr("Remove %@?", removing?.settingsName ?? ""), isPresented: $removing.isPresent) {
      Button(tr("Remove"), role: .destructive) {
        if let device = removing { accounts.removed.remove(device) }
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
    do { (listed, mine) = try await accounts.listedDevices() } catch { problem = Problems.words(for: error) }
  }

  private func rename() async {
    do {
      try await accounts.nameThisDevice(String(newName.prefix(32)))
      await load()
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
    .alert(tr("Add %@?", Invite.name(of: friend ?? "")), isPresented: $friend.isPresent) {
      Button(tr("Add")) {
        Invite.shared.pending = friend
        friend = nil
        done()
      }
      Button(tr("Cancel"), role: .cancel) { friend = nil; scannerKey += 1 }
    } message: {
      Text(tr("%1$@ can Yo you and you can Yo %1$@.", Invite.name(of: friend ?? "")))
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
    } else if let url = URL(string: text), let code = Invite.code(in: url) {
      friend = code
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

/// One confirming tap before this account goes to the device that showed the code. With the account full, the device that
/// goes for it is chosen here first: the new one could only fail, its code used up.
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
  @State private var counted = false
  /// The account is full: those one of which goes; nil: there is room, or not known yet.
  @State private var full: [OwnDevice]?
  @State private var pick: UInt8?

  var body: some View {
    VStack(spacing: 16) {
      Image(systemName: "iphone")
        .font(.system(size: 44))
        .foregroundStyle(Color.amethyst)
        .padding(.top, 28)
      Text(dead ? tr("Code Expired") : tr("Link the new device?")).font(.title2.bold())
      if !dead {
        Text(tr("It gets your account: your name, friends and Yos. Continue only if it is in front of you."))
          .multilineTextAlignment(.center)
          .foregroundStyle(.secondary)
      }
      if let full, !dead {
        Text(tr("Your account has 16 devices. Choose one to remove; it gets signed out."))
          .font(.subheadline.weight(.medium))
          .multilineTextAlignment(.center)
        choices(full)
      }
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
            Group { if busy { ProgressView() } else { Text(full == nil ? tr("Link") : tr("Remove and Link")) } }
              .frame(maxWidth: .infinity, minHeight: 40)
          }
          .buttonStyle(.glassProminent)
          .tint(.amethyst)
          .disabled(busy || (full != nil && pick == nil))
          .accessibilityIdentifier("link.confirm")
        }
      }
    }
    .padding(.horizontal, 24)
    .padding(.bottom, 16)
    .sheetDetents([full == nil ? .medium : .large])
    .presentationDragIndicator(.visible)
    .interactiveDismissDisabled(busy)
    .task {
      // Not known (no connection): asked again by Link.
      if let found = try? await accounts.ownDevicesAndMine(), !busy, !counted { count(found) }
    }
  }

  private func choices(_ devices: [OwnDevice]) -> some View {
    ScrollView {
      VStack(spacing: 0) {
        ForEach(devices) { device in
          Button { pick = device.number } label: {
            HStack {
              Label {
                VStack(alignment: .leading, spacing: 2) {
                  Text(device.settingsName)
                  Text(device.settingsLastSeen(mine: false)).font(.footnote).foregroundStyle(.secondary)
                }
              } icon: {
                Image(systemName: device.symbol)
              }
              .labelStyle(Tile(device.color))
              Spacer(minLength: 0)
              if pick == device.number { Image(systemName: "checkmark").foregroundStyle(Color.amethyst) }
            }
            .frame(minHeight: 52)
            .contentShape(.rect)
          }
          .buttonStyle(.plain)
          .accessibilityAddTraits(pick == device.number ? .isSelected : [])
          .accessibilityIdentifier("link.remove")
        }
      }
    }
    .disabled(busy)
  }

  private func count(_ found: (devices: [OwnDevice], mine: UInt8)) {
    counted = true
    withAnimation { full = DeviceLimit.toChoose(found.devices, mine: found.mine, number: \.number, lastSeen: \.lastSeen) }
  }

  private func approve() async {
    busy = true
    problem = nil
    defer { busy = false }
    do {
      if !counted { count(try await accounts.ownDevicesAndMine()) }
      guard full == nil || pick != nil else { return }  // one is to be chosen first
      let linkedNow = try await linkedMakingRoom(
        replacing: pick,
        check: { try await accounts.checkLink(offer) },
        remove: { number in
          guard let device = full?.first(where: { $0.number == number }) else { return }
          try await accounts.takeOut(device)
        },
        freed: { (full, pick) = (nil, nil) },
        approve: { inbox.deviceApproved(try await accounts.approveLink(offer), accounts: accounts) })
      if linkedNow {
        linked()
      } else {
        problem = tr("This code expired or was already used. Make a new one on the new device.")
        dead = true
      }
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
  /// Cancel tapped while it registers.
  @State private var cancelling = false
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
        // Also while it registers (as Android): then the page goes once what is out at the hub is answered.
        if !cancelling {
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
      Text("On your other phone, open Yo, tap the camera and point it at this code.")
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
          Text("On a computer where you’re signed in, run “yo link” and paste this code. Never send it to anyone.")
            .font(.subheadline)
            .multilineTextAlignment(.center)
            .opacity(0.85)
          Text(request.text)
            .font(.caption.monospaced())
            .textSelection(.enabled)
            .padding(10)
            .background(.white.opacity(0.2), in: .rect(cornerRadius: 14))
            .accessibilityIdentifier("link.code")
        }
        PrimaryButton(showCode ? "Copy Code" : "Link with a Computer") {
          if showCode { UIPasteboard.general.string = request.text } else { showCode = true }
        }
        .accessibilityIdentifier("link.showCode")
      }
    case .linking:
      ProgressView().padding(.top, 80)
      Text("Linking…").font(.yo(28))
      Text("Getting your account from your other device.").font(.subheadline).opacity(0.85)
    case .replace(let devices):
      Text("\(devices.count) Devices").font(.yo(28))
      Text(DeviceLimit.choose(devices.count))
        .font(.subheadline)
        .multilineTextAlignment(.center)
        .opacity(0.85)
      DevicesToGo(devices: devices, pick: $pick)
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
      opened = try await SignInStep.run { try await Hub.run(reportErrors: false) { try linkStart(transport: transport) } }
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
    if phase == .linking || busy {
      cancelling = true
      return accounts.cancelSignIn()
    }
    if linked != nil { accounts.cancelRegistration() }
    close()
  }

  private func register(_ got: YoLinked, replace: UInt8?) async {
    do {
      try await accounts.link(got, replace: replace)
      close()
    } catch is CancellationError {
      close()
    } catch AccountError.hub(.DeviceLimit(let devices)) {
      if got.vault != nil {
        // A code opens no vault by itself: one goes on the other device, or by passkey or recovery key (`FullAccountPage`).
        linked = nil
        phase = .failed(tr(DeviceLimit.text(devices.count)))
      } else {
        pick = nil
        phase = .replace(OwnDevice.all(devices))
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

/// The devices one of which goes for this one, one picked.
private struct DevicesToGo: View {
  let devices: [OwnDevice]
  @Binding var pick: UInt8?

  var body: some View {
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
  }
}

/// A sign-in by passkey or recovery key at the account's most devices: one is chosen to go. Only once the vault's door
/// or the backup opened (`AccountStore.fullAccount`).
@MainActor
struct FullAccountPage: View {
  let devices: [OwnDevice]
  let choose: (UInt8?) -> Void
  @State private var pick: UInt8?

  var body: some View {
    NavigationStack {
      ScrollView {
        VStack(spacing: 16) {
          Text("\(devices.count) Devices").font(.yo(28))
          Text(DeviceLimit.choose(devices.count))
            .font(.subheadline)
            .multilineTextAlignment(.center)
            .opacity(0.85)
          DevicesToGo(devices: devices, pick: $pick)
          PrimaryButton("Remove and Sign In") { choose(pick) }
            .disabled(pick == nil)
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 16)
        .frame(maxWidth: .infinity)
      }
      .scrollBounceBehavior(.basedOnSize)
      .background(Color.amethyst.ignoresSafeArea())
      .toolbar {
        ToolbarItem(placement: .topBarLeading) { Button(role: .close) { choose(nil) } }
      }
    }
    .foregroundStyle(.white)
    .preferredColorScheme(.dark)
  }
}

// settings-l10n: on

/// What Security tells of the ways back into the account (Oy spec 2.6) beside its own rows: another device's cloud copy
/// and the nudge.
struct WaysBack: Sendable, Equatable {
  enum Nudge: Sendable { case none, secondWay, onlyLinkedDevices, onlyThisDevice }
  /// Another device's cloud copy: the vault does not say whose (an Android's Google backup), nor whether it ever got
  /// there, only whether it was used. This iPhone's own door is not among them.
  let cloud: String?
  let nudge: Nudge

  /// `devices`: the account's; nil: not known (offline), and none is said to be the only one.
  init(_ doors: [YoVaultDoor], _ status: YoBackupStatus, ownDoors: [Data], devices: Int?) {
    let clouds = doors.filter { $0.kind == 3 && !ownDoors.contains($0.id) }
    cloud =
      clouds.isEmpty ? nil : clouds.contains { $0.confirmed } ? trKey("Used") : trKey("Not confirmed")
    nudge =
      switch status {
      case .keychainOnly: .secondWay
      case .onlyThisDevice: devices == 1 ? .onlyThisDevice : .onlyLinkedDevices
      default: .none
      }
  }
}
