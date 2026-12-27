import SwiftUI
import UIKit
import UserNotifications
import YoCore

struct StatusPage: View {
  var summaryOnly = false
  /// Just a coloured dot (its word for VoiceOver), for the Account title.
  var wordOnly = false
  @Environment(Friends.self) private var friends
  @Environment(AccountStore.self) private var accounts
  @Environment(Inbox.self) private var inbox
  @State private var yosView = 0
  @State private var connectionView = 0
  @State private var showingKeys = false
  @State private var syncMilliseconds: UInt64?
  @State private var storage: LocalStorageUsage?
  @State private var storageTotal = trKey("Calculating…")
  @State private var usage = trKey("Checking…")
  @State private var mostYos = "—"
  @State private var tally: EncryptionTally?
  /// Read once when the page opens (and on a change), never in the body: reading touches UserDefaults.
  @State private var crashes: [CrashReports.Record] = []
  @State private var status: SecurityStatus?
  @State private var lastAnswer: Date?
  @State private var syncChecking = true
  @State private var syncSucceeded: Bool?
  @State private var reachable: Bool?
  @State private var milliseconds: Int?
  @State private var allowed: Bool?
  @State private var accepted: Bool?
  @State private var savedAt: Date?
  @State private var backupAvailable = false
  @AppStorage("stats.sent") private var sent = 0
  @AppStorage("stats.received") private var received = 0
  @State private var crashesOn = CrashReports.on
  @State private var renewFailed: String?
  /// When the push registration was last renewed: "Done" on its button for a moment.
  @State private var renewed: Date?
  /// The node requests go to now; nil: the hub's shared host.
  @State private var node = connectedNode()

  /// The last answers shown at once (no "Checking" while one is known); the checks refresh them quietly.
  init(summaryOnly: Bool = false, wordOnly: Bool = false) {
    self.summaryOnly = summaryOnly
    self.wordOnly = wordOnly
    guard let last = StatusMemory.last else { return }
    restoredFor = last.client
    _reachable = State(initialValue: last.reachable)
    _milliseconds = State(initialValue: last.milliseconds)
    _lastAnswer = State(initialValue: last.lastAnswer)
    _accepted = State(initialValue: last.accepted)
    _allowed = State(initialValue: last.allowed)
    _status = State(initialValue: last.status)
    _tally = State(initialValue: last.tally)
    _savedAt = State(initialValue: last.savedAt)
    _backupAvailable = State(initialValue: last.backupAvailable)
    _storage = State(initialValue: last.storage)
    if let total = last.storageTotal { _storageTotal = State(initialValue: total) }
    if let usage = last.usage { _usage = State(initialValue: usage) }
    _syncMilliseconds = State(initialValue: last.syncMilliseconds)
    _syncSucceeded = State(initialValue: last.syncSucceeded)
    _syncChecking = State(initialValue: last.syncSucceeded == nil)
  }

  /// The client whose answers this page started from.
  private var restoredFor: ObjectIdentifier?

  /// The answers it started from are this client's: another account starts from nothing.
  private var remembered: Bool {
    restoredFor != nil && restoredFor == accounts.client.map(ObjectIdentifier.init)
  }

  private func remember() {
    StatusMemory.last = StatusMemory.Snapshot(
      client: accounts.client.map(ObjectIdentifier.init), reachable: reachable, milliseconds: milliseconds,
      lastAnswer: lastAnswer, accepted: accepted, allowed: allowed, status: status, tally: tally, savedAt: savedAt,
      backupAvailable: backupAvailable, storage: storage, storageTotal: storage == nil ? nil : storageTotal,
      usage: usage, syncMilliseconds: syncMilliseconds, syncSucceeded: syncSucceeded)
  }

  private var serverCheck: Check { productServerCheck(reachable: reachable, milliseconds: milliseconds.map(UInt32.init)) }

  /// The one word for the Status row and the Account title's dot (the core's rule).
  private var overall: ProductStatus {
    productStatusSummary(
      health: ProductHealth(
        reachable: reachable, milliseconds: milliseconds.map(UInt32.init), accepted: accepted,
        notificationsAllowed: allowed, pushRegistered: Push.shared.registered(for: accounts.account?.userID), status: status,
        encryptedContacts: tally.map { UInt32($0.encrypted) }, contacts: UInt32(tally?.total ?? 0),
        backupAvailable: backupAvailable, backupSaved: savedAt != nil, storageKnown: storage != nil,
        answered: lastAnswer != nil),
      lang: .english)
  }

  private var connectionValue: String {
    switch connectionView {
    case 0:
      let probe = RoundTripProbe.shared
      return probe.measured ? probe.value : tr("Measuring…")
    case 1: return reachable == false ? tr("Offline") : milliseconds.map { "\($0) ms" } ?? tr("Checking…")
    default: return syncChecking ? tr("Checking…") : syncMilliseconds.map { "\($0) ms" } ?? tr("Unavailable")
    }
  }

  private var connectionCheck: Check {
    switch connectionView {
    case 0:
      let probe = RoundTripProbe.shared
      return !probe.measured ? .open : probe.milliseconds == nil ? .waiting : .ok
    case 1: return serverCheck
    default: return syncSucceeded.map { $0 ? .ok : .waiting } ?? .open
    }
  }

  private var serverName: String {
    switch node {
    case .frankfurt: tr("Frankfurt")
    case .tokyo: tr("Tokyo")
    case .chicago: tr("Chicago")
    case .named(let name): name
    case nil: tr("Shared Server")
    }
  }

  private func renewPush() async {
    guard !Push.shared.renewing else { return }  // a second tap: the first one says what came of it
    renewFailed = nil
    renewed = nil
    do {
      guard try await Push.shared.renew(accounts) else { return }
      let settings = await UNUserNotificationCenter.current().notificationSettings()
      allowed = [.authorized, .provisional, .ephemeral].contains(settings.authorizationStatus)
      withAnimation(.smooth) { renewed = .now }
      UINotificationFeedbackGenerator().notificationOccurred(.success)
      AccessibilityNotification.Announcement(tr("Done")).post()
    } catch {
      let text = productProblemText(problem: Problems.problem(of: error), lang: .english)
      renewFailed = text
      AccessibilityNotification.Announcement(text).post()
      Problems.shared.report(error) { Task { await renewPush() } }
    }
  }

  private var diagnostics: some View {
    Form {
      Section {
        Toggle(
          isOn: Binding(
            get: { crashesOn },
            set: {
              crashesOn = $0
              CrashReports.on = $0
              crashesOn = CrashReports.on
            })
        ) {
          Text(tr("Send Crashes"))
        }
        .accessibilityIdentifier("status.sendCrashes")
        NavigationLink {
          CrashListPage(crashes: crashes)
        } label: {
          LabeledContent(tr("Crash Reports"), value: crashes.isEmpty ? tr("None") : "\(crashes.count)")
        }
        .disabled(crashes.isEmpty)
      } header: {
        Text(tr("Crashes"))
      } footer: {
        Text(tr("Crash reports don’t include names, Yos or photos."))
      }
      Section(tr("Usage")) {
        // A tap cycles total, sent/received, the friend with the most Yos.
        Button {
          withAnimation(.smooth) { yosView = (yosView + 1) % 3 }
        } label: {
          LabeledContent {
            Text(["\(sent + received)", "↑\(sent) · ↓\(received)", mostYos][yosView])
              .foregroundStyle(.secondary)
          } label: {
            Text([tr("Total Yos"), tr("Yos"), tr("Most Yos With")][yosView])
          }
          .contentTransition(.interpolate)
        }
        .tint(Color(.label))
        LabeledContent(tr("Data Usage"), value: tr("%@ this month", tr(usage)))
        LabeledContent(tr("Storage"), value: tr(storageTotal))
      }
      Section(tr("Notifications")) {
        let token = Push.shared.registered(for: accounts.account?.userID)
        StatusRow(
          title: tr("Push Notifications"),
          value: allowed.map { $0 && token ? tr("Ready") : $0 ? tr("No Token") : tr("Not Allowed") } ?? tr("Checking…"),
          check: allowed.map { $0 && token ? .ok : .waiting } ?? .open)
        // As Signal's: a fresh token from APNs to the hub. In the tint, as iOS's own buttons in a list (a labelled row
        // does not take it by itself); what came of it on the row: the red banner is under this sheet.
        let canRenew = !Push.shared.renewing && accounts.client != nil && accounts.account != nil
        Button {
          Task { await renewPush() }
        } label: {
          LabeledContent {
            if Push.shared.renewing {
              ProgressView().controlSize(.small)
            } else if let renewFailed {
              CheckValue(value: renewFailed, check: .waiting)
            } else if renewed != nil {
              CheckValue(value: tr("Done"), check: .ok)
            }
          } label: {
            Text(tr(ProductText.renewPush.english))
              .foregroundStyle(canRenew ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
          }
        }
        .disabled(!canRenew)
        .accessibilityIdentifier("status.renewPush")
        .task(id: renewed) {
          guard renewed != nil, (try? await Task.sleep(for: .seconds(3))) != nil else { return }
          withAnimation(.smooth) { renewed = nil }
        }
      }
      Section(tr("Server")) {
        // The node the requests go to now (#45), else the hub's shared host.
        StatusRow(
          title: tr("Connected To"),
          value: reachable.map { $0 ? serverName : tr("Offline") } ?? tr("Checking…"),
          check: reachable.map { $0 ? .ok : .waiting } ?? .open)
          .contentTransition(.interpolate)
          .accessibilityIdentifier("status.connectedTo")
        // A tap cycles Round Trip, Server Ping and Sync.
        Button {
          withAnimation(.smooth) { connectionView = (connectionView + 1) % 3 }
        } label: {
          LabeledContent {
            HStack(spacing: 6) {
              if connectionView == 0 && RoundTripProbe.shared.running {
                ProgressView().controlSize(.small)
              }
              CheckValue(value: connectionValue, check: connectionCheck)
                .monospacedDigit()
                .contentTransition(.interpolate)
            }
          } label: {
            Text([tr("Round Trip"), tr("Server Ping"), tr("Sync")][connectionView])
              .contentTransition(.interpolate)
              .modifier(RoundTripWaiting())
          }
        }
        .tint(Color(.label))
        .disabled(accounts.client == nil)
        // Oblivious HTTP (spec 4.1): the hub's proxy sees only IP, time and size; direct only in a measuring build.
        let relay = HubTransport.viaOhttp
        StatusRow(
          title: tr("Privacy Relay"), value: relay.map { $0 ? "OHTTP" : tr("Direct") } ?? tr("Checking…"),
          check: relay.map { $0 ? .ok : .problem } ?? .open)
      }
      Section(tr("Encryption")) {
        Button {
          showingKeys = true
        } label: {
          LabeledContent {
            let worst = productIdentityCheck(
              status: status, encrypted: tally.map { UInt32($0.encrypted) }, total: UInt32(tally?.total ?? 0))
            Image(systemName: worst.symbol).foregroundStyle(worst.color)
          } label: {
            Text(tr("Identity"))
          }
        }
        .tint(Color(.label))
        .disabled(status == nil)
        .accessibilityIdentifier("status.identity")
      }
      #if YO_DEV
        Section {
          HitchesRows()
        }
      #endif
    }
    .lineLimit(1)
    .minimumScaleFactor(0.6)
  }

  var body: some View {
    Group {
      if wordOnly {
        let result = overall
        Circle()
          .fill(result.check == .open ? Color(.systemGray3) : result.check.color)
          .frame(width: 10, height: 10)
          .animation(.smooth, value: result.word)
          .accessibilityElement(children: .ignore)
          .accessibilityLabel(tr("Status: %@", tr(result.word)))
      } else if summaryOnly {
        let result = overall
        NavigationLink(value: SettingsView.Page.status) {
          LabeledContent {
            CheckValue(value: tr(result.word), check: result.check).contentTransition(.interpolate)
          } label: {
            Label(tr("Status"), systemImage: "waveform.path.ecg").labelStyle(Tile(.green))
          }
        }
        .accessibilityIdentifier("help.status")
        .animation(.smooth, value: result.word)
      } else {
        diagnostics
          // Measured again a second after each answer while Status is open.
          .task(id: accounts.client.map(ObjectIdentifier.init)) {
            while !Task.isCancelled {
              if !RoundTripProbe.shared.running {
                RoundTripProbe.shared.start(client: accounts.client, quiet: true)
              }
              while RoundTripProbe.shared.running && !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(50))
              }
              do { try await Task.sleep(for: .seconds(1)) } catch { return }
            }
          }
          // The core moves to another node by itself: read again each second, nothing is sent.
          .task {
            while !Task.isCancelled {
              let now = connectedNode()
              if now != node { withAnimation(.smooth) { node = now } }
              do { try await Task.sleep(for: .seconds(1)) } catch { return }
            }
          }
          .sheet(isPresented: $showingKeys) {
            if let status { IdentitySheet(status: status, tally: tally).systemAppearance().appObjects() }
          }
          .navigationTitle(tr("Status"))
          .navigationBarTitleDisplayMode(.inline)
      }
    }
    .task(id: crashesOn) { crashes = CrashReports.shared.history }
    .task {
      while !Task.isCancelled {
        await HubTransport.warmAnonymous()
        try? await Task.sleep(for: .seconds(20))
      }
    }
    .task {
      let loaded = await LocalStorageUsage.load()
      storageTotal = await Task.detached(priority: .utility) { LocalStorageUsage.formatted(loaded.total) }.value
      storage = loaded
      remember()
    }
    .task(id: "\(sent)/\(received)") {
      mostYos =
        Stats.byFriend.max(by: { $0.value < $1.value }).map { "\($0.key) · \($0.value)" } ?? "—"
    }
    .task {
      while !Task.isCancelled {
        usage = DataUsage.total(month: true)
        remember()
        do { try await Task.sleep(for: .seconds(2)) } catch { return }
      }
    }
    .task {
      let settings = await UNUserNotificationCenter.current().notificationSettings()
      allowed = [.authorized, .provisional, .ephemeral].contains(settings.authorizationStatus)
      remember()
    }
    .task(id: accounts.client.map(ObjectIdentifier.init)) {
      if !remembered {
        syncMilliseconds = nil
        syncSucceeded = nil
      }
      syncChecking = syncSucceeded == nil
      defer {
        syncChecking = false
        remember()
      }
      guard let client = accounts.client else {
        syncSucceeded = false
        return
      }
      do {
        let began = ContinuousClock.now
        let (events, contacts) = try await Hub.run {
          let events: [YoEvent]
          // New senders whom the hub does not name yet: it answers, and nothing is wrong.
          do { events = try client.sync(waitS: 0) } catch where client.parkedPause(after: error) != nil { events = [] }
          return (events, (try? ContactPages.forEvents(events, client: client)) ?? [])
        }
        AccountStore.ownDevice.markFetched(userID: client.userId(), deviceKey: client.deviceKey())
        let took = ContinuousClock.now - began
        syncMilliseconds = UInt64(took.components.seconds * 1000 + took.components.attoseconds / 1_000_000_000_000_000)
        guard !Task.isCancelled, client === accounts.client else { return }
        await inbox.handle(
          events, contacts: contacts, client: client, accounts: accounts, friends: friends)
        inbox.lastSync = .now
        syncSucceeded = true
      } catch {
        guard !Task.isCancelled, client === accounts.client else { return }
        syncSucceeded = false
      }
    }
    .task(id: accounts.client.map(ObjectIdentifier.init)) {
      if !remembered {
        reachable = nil
        milliseconds = nil
        lastAnswer = nil
      }
      while !Task.isCancelled {
        if UIApplication.shared.applicationState == .background {
          do { try await Task.sleep(for: .seconds(1)) } catch { return }
          continue
        }
        let client = accounts.client
        let start = ContinuousClock.now
        let code = try? await Hub.run {
          if let client { return try client.statusProbe() }
          return HubTransport(base: Hub.url, timeout: 10).request(
            method: "GET", path: "/.well-known/yo-hub", headers: [], body: Data()
          ).status
        }
        guard !Task.isCancelled, client === accounts.client else { return }
        let elapsed = start.duration(to: .now).components
        milliseconds = Int(elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000)
        reachable = code.map { (200..<300).contains($0) } ?? false
        if reachable == true { lastAnswer = .now }
        if code == 426 { accepted = false } else if reachable == true { accepted = true }
        remember()
        do { try await Task.sleep(for: .seconds(15)) } catch { return }
      }
    }
    .task(id: accounts.client.map(ObjectIdentifier.init)) {
      if !remembered {
        savedAt = nil
        backupAvailable = false
      }
      while !Task.isCancelled {
        if let client = accounts.client {
          do {
            let ms = try await Hub.run { try client.storageSavedAt() }
            guard client === accounts.client, !Task.isCancelled else { return }
            savedAt = ms.map { Date(timeIntervalSince1970: Double($0) / 1000) }
            backupAvailable = true
          } catch { backupAvailable = false }
          remember()
        }
        do { try await Task.sleep(for: .seconds(5)) } catch { return }
      }
    }
    .task(id: Reload(accounts.client, friends.contacts)) {
      while !Task.isCancelled {
        if let loaded = await EncryptionTally.load(accounts, friends) { tally = loaded }
        if let client = accounts.client {
          let loaded = try? await Hub.run { client.securityStatus() }
          guard client === accounts.client, !Task.isCancelled else { return }
          status = loaded
        }
        remember()
        do { try await Task.sleep(for: .seconds(5)) } catch { return }
      }
    }
  }
}

/// The Status checks' last answers while the app runs, so a page opened again starts from them.
@MainActor enum StatusMemory {
  struct Snapshot {
    var client: ObjectIdentifier?
    var reachable: Bool?
    var milliseconds: Int?
    var lastAnswer: Date?
    var accepted: Bool?
    var allowed: Bool?
    var status: SecurityStatus?
    var tally: EncryptionTally?
    var savedAt: Date?
    var backupAvailable: Bool
    var storage: LocalStorageUsage?
    var storageTotal: String?
    var usage: String?
    var syncMilliseconds: UInt64?
    var syncSucceeded: Bool?
  }

  static var last: Snapshot?
}

private struct IdentitySheet: View {
  let status: SecurityStatus
  let tally: EncryptionTally?
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    let checks = productKeyChecks(status: status)
    NavigationStack {
      Form {
        Section {
          StatusRow(
            title: tr("One-Time Keys"), value: "\(status.prekeysAtHub)" + (status.refillPending ? " · " + tr("Refilling") : ""),
            check: checks[0])
          StatusRow(
            title: tr("Signed Key"), value: tr("%lld days old", one: "%lld day old", count: Int(status.signedPrekeyDays)),
            check: checks[1])
          StatusRow(title: tr("Quantum-Safe Sessions"), value: tr("%lld of %lld", Int(status.pqSessions), Int(status.devices)), check: checks[2])
          // A new friend waits for a session until the first Yo between you.
          let contacts = productContactsCheck(encrypted: tally.map { UInt32($0.encrypted) }, total: UInt32(tally?.total ?? 0))
          StatusRow(
            title: tr("Encrypted Friends"), value: tally.map { tr("%lld of %lld", $0.encrypted, $0.total) } ?? "…",
            check: contacts == .open ? .waiting : contacts)
        }
        Section {
          if !status.accountKey.isEmpty { PublicKeyRow(title: tr("Account Key"), value: status.accountKey) }
          if !status.deviceKey.isEmpty { PublicKeyRow(title: tr("Device Key"), value: status.deviceKey) }
        } footer: {
          Text(tr("Friends use these public keys to start encrypted chats with you. Your private keys stay with you."))
        }
      }
      .navigationTitle(tr("Identity"))
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .confirmationAction) { Button(tr("Done"), systemImage: "checkmark") { dismiss() } }
      }
    }
    .presentationDetents([.large])
    .presentationDragIndicator(.hidden)
  }
}
