// Contacts in the profile: every friend and whether its encryption is as it should be (spec 2, 3).
import SwiftUI
import UIKit
import YoCore

typealias Check = ProductCheck

extension ProductCheck {
  var symbol: String {
    switch self {
    case .ok: "checkmark.circle.fill"
    case .open: "circle"
    case .waiting: "clock.fill"
    case .problem: "exclamationmark.triangle.fill"
    }
  }

  var color: Color {
    switch self {
    case .ok: .green
    case .open: Color(.tertiaryLabel)
    case .waiting: .orange
    case .problem: .red
    }
  }
}

extension ContactState {
  var sessionsCheck: Check {
    productSessionsCheck(sessions: UInt32(sessions.count), unready: sessions.contains { $0.retrying || !$0.usable })
  }

  func facts(_ friend: Friend, loaded: Bool = true) -> ProductContact {
    ProductContact(
      blocked: friend.blocked, friendGone: friend.gone, contactGone: contact?.gone == true,
      unconfirmed: contact?.unconfirmed == true, outdated: contact?.outdated == true, keyChanged: friend.keyChanged,
      verified: contact?.verified == true, hasUser: friend.user != nil, loaded: loaded,
      sessions: UInt32(sessions.count), sessionsUnready: sessions.contains { $0.retrying || !$0.usable })
  }

  func overall(_ friend: Friend) -> Check { productContactCheck(contact: facts(friend)) }
}

/// Verifying a contact and confirming their new key (spec 2.3); then what waited for them goes again.
@MainActor
enum Verification {
  static func setVerified(
    _ user: String, _ verified: Bool, accounts: AccountStore, inbox: Inbox, friends: Friends,
    outbox: MediaOutbox
  ) async throws {
    guard let client = accounts.client else { return }
    try await Hub.run { try client.setVerified(who: user, verified: verified) }
    resume(accounts: accounts, inbox: inbox, friends: friends, outbox: outbox)
  }

  /// Yos to them go again (unverified until the safety numbers are compared again).
  static func confirm(
    _ user: String, accounts: AccountStore, inbox: Inbox, friends: Friends, outbox: MediaOutbox
  ) async throws {
    guard let client = accounts.client else { return }
    try await Hub.run { try client.confirmIdentity(who: user) }
    resume(accounts: accounts, inbox: inbox, friends: friends, outbox: outbox)
  }

  private static func resume(accounts: AccountStore, inbox: Inbox, friends: Friends, outbox: MediaOutbox) {
    inbox.resume(accounts: accounts, friends: friends)
    outbox.retryNow()
  }
}

extension ProductContactMark {
  var symbol: String { self == .verified ? "checkmark.seal.fill" : "exclamationmark.circle.fill" }
  var color: Color { self == .verified ? .green : .orange }
}

/// A contact under Settings › Account › Contacts: a mark only for an exception (verified, or something to look at).
struct ContactListRow: View {
  let friend: Friend
  let state: ContactState?
  let mark: ProductContactMark?
  let summary: String
  let details: () -> Void

  var body: some View {
    Button(action: details) {
      HStack(spacing: 10) {
        Avatar(name: friend.name, size: 28)
        Text(friend.name).lineLimit(1).minimumScaleFactor(0.5)
        Spacer(minLength: 0)
        if let mark {
          Image(systemName: mark.symbol).foregroundStyle(mark.color).accessibilityHidden(true)
        }
      }
    }
    .tint(Color(.label))
    .accessibilityValue(summary)
    .disabled(friend.user != nil && state == nil)
  }
}

private struct ContactsList: View {
  @Environment(Friends.self) private var friends
  @Environment(AccountStore.self) private var accounts
  @State private var states: [String: ContactState] = [:]
  @State private var unavailable = true
  @State private var open: Friend?
  @State private var openGroup: Friend?

  var body: some View {
    Form {
      Section {
        if friends.contacts.isEmpty {
          Text(tr("No contacts yet.")).foregroundStyle(.secondary)
        }
        ForEach(friends.contacts.sorted(by: Self.byName)) { friend in
          let state = friend.user.flatMap { states[$0] }
          let facts = (state ?? ContactState()).facts(friend, loaded: !unavailable && state != nil)
          ContactListRow(
            friend: friend, state: state, mark: productContactMark(contact: facts),
            summary: productContactSummary(contact: facts, lang: .english)
          ) { open = friend }
        }
      }
      let groups = friends.all.filter { $0.group != nil }.sorted(by: Self.byName)
      if !groups.isEmpty {
        Section(tr("Groups")) {
          ForEach(groups) { group in
            Button {
              openGroup = group
            } label: {
              HStack(spacing: 10) {
                Image(systemName: "person.3.fill")
                  .font(.system(size: 12, weight: .semibold))
                  .foregroundStyle(.white)
                  .frame(width: 28, height: 28)
                  .background(Color.row(group.color), in: .circle)
                Text(group.name).lineLimit(1).minimumScaleFactor(0.5)
              }
            }
            .tint(Color(.label))
          }
        }
      }
    }
    .navigationTitle(tr("Contacts"))
    .navigationBarTitleDisplayMode(.inline)
    .sheet(item: $openGroup) { group in GroupMembersSheet(bar: group).systemAppearance().appObjects() }
    .sheet(item: $open) { friend in
      NavigationStack {
        ContactDetail(friend: friend, state: states[friend.user ?? ""]) { user, loaded in
          states[user] = loaded
        }
        .toolbar {
          ToolbarItem(placement: .confirmationAction) {
            Button(tr("Done"), systemImage: "checkmark") { open = nil }
          }
        }
      }
      .presentationDetents([.large])
      .presentationDragIndicator(.hidden)
      .systemAppearance().appObjects()
    }
    .task(id: Reload(accounts.client, friends.contacts)) {
      while !Task.isCancelled {
        if UIApplication.shared.applicationState == .background {
          do { try await Task.sleep(for: .seconds(1)) } catch { return }
          continue
        }
        if let loaded = await ContactState.loadAll(accounts, friends) {
          states = loaded
          unavailable = false
        } else {
          unavailable = true
        }
        do { try await Task.sleep(for: .seconds(5)) } catch { return }
      }
    }
  }

  private static func byName(_ a: Friend, _ b: Friend) -> Bool {
    a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
  }
}

extension ContactState {
  @MainActor static func loadAll(_ accounts: AccountStore, _ friends: Friends) async -> [String: ContactState]? {
    guard let client = accounts.client else { return nil }
    let users = friends.contacts.compactMap(\.user)
    let loaded = try? await Hub.run { try ContactState.load(client, users: users) }
    return client === accounts.client ? loaded : nil
  }
}

struct EncryptionTally: Equatable {
  var encrypted = 0
  var total = 0
  /// Contacts with a real problem (red), e.g. a changed key: the only thing the Account row shows.
  var problems = 0

  @MainActor static func load(_ accounts: AccountStore, _ friends: Friends) async -> EncryptionTally? {
    guard let states = await ContactState.loadAll(accounts, friends) else { return nil }
    let contacts = friends.contacts.filter { !$0.blocked }
    // No Yo exchanged yet means no session to check: counts as fine.
    let good = contacts.filter { friend in
      let state = friend.user.flatMap { states[$0] } ?? ContactState()
      let check = state.overall(friend)
      return check == .ok || (check != .problem && state.sessions.isEmpty)
    }
    let problems = contacts.filter { friend in
      (friend.user.flatMap { states[$0] } ?? ContactState()).overall(friend) == .problem
    }
    return EncryptionTally(encrypted: good.count, total: contacts.count, problems: problems.count)
  }
}

struct PublicKeyRow: View {
  let title: String
  let value: String
  @State private var whole = false

  var body: some View {
    VStack(alignment: .leading, spacing: 3) {
      Text(title).font(.subheadline.weight(.semibold))
      Text(value).font(.system(.footnote, design: .monospaced))
        .foregroundStyle(.secondary)
        .lineLimit(whole ? nil : 1)
        .truncationMode(.middle)
        .fixedSize(horizontal: false, vertical: whole)
        .textSelection(.enabled)
    }
    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
    .padding(.vertical, 6)
    .contentShape(Rectangle())
    .onTapGesture { withAnimation(.snappy) { whole.toggle() } }
    .contextMenu {
      Button(tr("Copy"), systemImage: "doc.on.doc") { UIPasteboard.general.string = value }
    }
  }
}

struct ContactSecurityPage: View {
  var summaryOnly = false
  @Environment(AccountStore.self) private var accounts
  @Environment(Friends.self) private var friends
  @State private var tally: EncryptionTally?
  var body: some View {
    Group {
      if summaryOnly {
        // A red mark only for a real problem, no count.
        if let tally, tally.problems > 0 {
          Image(systemName: Check.problem.symbol).foregroundStyle(Check.problem.color)
            .accessibilityLabel(tr("Contacts need attention"))
        } else {
          Color.clear.frame(width: 1, height: 1).accessibilityHidden(true)  // keeps the tally task alive
        }
      } else {
        ContactsList()
      }
    }
    .task(id: Reload(accounts.client, friends.contacts)) {
      while !Task.isCancelled {
        tally = await EncryptionTally.load(accounts, friends)
        do { try await Task.sleep(for: .seconds(5)) } catch { return }
      }
    }
  }
}

/// One contact as a small card: the code to compare and Mark as Verified; checks and keys under Technical Details.
private struct ContactDetail: View {
  let friend: Friend
  @Environment(AccountStore.self) private var accounts
  @Environment(Friends.self) private var friends
  @Environment(Inbox.self) private var inbox
  @Environment(MediaOutbox.self) private var outbox
  @State private var state: ContactState?
  @State private var problem: String?
  @State private var confirmingVerify = false
  @State private var scanning = false
  @State private var safetyNumber = ""
  /// The number was asked for: without one the page says so.
  @State private var asked = false
  /// Handed to the list so its mark follows at once.
  let updated: (String, ContactState) -> Void

  init(
    friend: Friend, state: ContactState?, updated: @escaping (String, ContactState) -> Void = { _, _ in }
  ) {
    self.friend = friend
    self.updated = updated
    _state = State(initialValue: state)
    _safetyNumber = State(initialValue: state?.safetyNumber.map(Self.grouped) ?? "")
  }

  var body: some View {
    Form {
      if friend.user == nil {
        Section { StatusRow(title: tr("Chat"), value: tr("Not Yet"), check: .open) }
      } else if let state {
        if friend.gone || state.contact?.gone == true || state.contact?.outdated == true
          || state.contact?.unconfirmed == true || friend.keyChanged
        {
          Section { attention(state) }
        }
        if let user = friend.user, state.safetyNumber != nil || (asked && state.contact != nil) {
          Section {
            // Their texts are centered: the lines between the rows would each begin at one, not at the edge.
            verification(state, user: user).alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
          }
        }
        Section {
          NavigationLink {
            ContactTechnicalDetails(friend: friend, state: state, safetyNumber: safetyNumber)
          } label: {
            Text(tr("Technical Details"))
          }
        }
      } else {
        Section { StatusRow(title: tr("Chat"), value: tr("Updating…"), check: .waiting) }
      }
    }
    .navigationTitle(friend.name)
    .navigationBarTitleDisplayMode(.inline)
    .toolbar {
      ToolbarItem(placement: .principal) {
        HStack(spacing: 5) {
          Text(friend.name).font(.headline).lineLimit(1)
          Image(systemName: "lock.fill").font(.caption).foregroundStyle(.secondary)
            .accessibilityLabel(tr("End-to-end encrypted"))
        }
        .accessibilityElement(children: .combine)
      }
    }
    .task(id: Reload(accounts.client, friends.all.filter { $0.key == friend.key })) {
      while !Task.isCancelled {
        await load()
        do { try await Task.sleep(for: .seconds(5)) } catch { return }
      }
    }
    .settingsProblemAlert($problem)
  }

  @ViewBuilder private func attention(_ state: ContactState) -> some View {
    if friend.gone || state.contact?.gone == true {
      StatusRow(title: tr("Account"), value: tr("Deleted"), check: .problem)
    } else if state.contact?.outdated == true {
      StatusRow(title: "Yo", value: tr("Needs Update"), check: .waiting)
    }
    if state.contact?.unconfirmed == true {
      StatusRow(title: tr("Key"), value: tr("Changed"), check: .problem)
    } else if friend.keyChanged {
      StatusRow(title: tr("Key"), value: tr("Changed"), check: .waiting)
    }
  }

  @ViewBuilder private func verification(_ state: ContactState, user: String) -> some View {
    let verified = state.contact?.verified == true
    VStack(spacing: 8) {
      Text(tr("Compare Code")).font(.subheadline).foregroundStyle(.secondary)
      if state.safetyNumber != nil {
        Text(safetyNumber)
          .font(.system(.body, design: .monospaced))
          .multilineTextAlignment(.center)
          .textSelection(.enabled)
          .accessibilityLabel(tr("Code %@", safetyNumber))
      } else {
        Text(tr("No code yet. Check your connection.")).multilineTextAlignment(.center)
      }
      // Or scan each other's code: verified only when it matches (compared by the core).
      if let image = state.safetyCode.flatMap(RecoveryQR.image(bytes:)) {
        Image(uiImage: image)
          .interpolation(.none).resizable().scaledToFit()
          .frame(width: 134, height: 134)
          .padding(8)
          .background(.white)
          .accessibilityHidden(true)
      }
      // Their own code named this key: less than verified, so said quietly.
      if state.contact?.code == true {
        Text(tr("Matches the Code You Scanned")).font(.subheadline).foregroundStyle(.secondary)
      }
    }
    .frame(maxWidth: .infinity)
    .padding(.vertical, 6)
    if state.safetyCode != nil {
      Button(tr("Scan QR Code")) { scanning = true }
        .foregroundStyle(.tint)
        .frame(maxWidth: .infinity, minHeight: 44)
        .contentShape(Rectangle())
        .sheet(isPresented: $scanning) {
          SafetyScan { scanned in
            scanning = false
            compare(scanned, user: user)
          }
          .systemAppearance().appObjects()
        }
    }
    Group {
      if verified {
        Menu {
          Button(tr("Clear Verification"), systemImage: "xmark.seal", role: .destructive) {
            change {
              try await Verification.setVerified(
                user, false, accounts: accounts, inbox: inbox, friends: friends, outbox: outbox)
            }
          }
        } label: {
          Label(tr("Verified"), systemImage: "checkmark.seal.fill").foregroundStyle(.green)
            .frame(maxWidth: .infinity, minHeight: 44)
            .contentShape(Rectangle())
        }
      } else if state.safetyNumber != nil {
        Button(tr("Mark as Verified")) { confirmingVerify = true }
          .foregroundStyle(.tint)
          .frame(maxWidth: .infinity, minHeight: 44)
          .contentShape(Rectangle())
      }
    }
    .alert(tr("Mark %@ as Verified?", friend.name), isPresented: $confirmingVerify) {
      Button(tr("Mark as Verified")) {
        change {
          try await Verification.setVerified(
            user, true, accounts: accounts, inbox: inbox, friends: friends, outbox: outbox)
        }
      }
      Button(tr("Cancel"), role: .cancel) {}
    } message: {
      Text(tr("Only if the codes match. Compare them with %@ in person or on a call.", friend.name))
    }
    if state.contact?.unconfirmed == true {
      Button(tr("Confirm New Key")) {
        change {
          try await Verification.confirm(
            user, accounts: accounts, inbox: inbox, friends: friends, outbox: outbox)
        }
      }
      .foregroundStyle(.tint)
      .frame(maxWidth: .infinity, minHeight: 44)
      .contentShape(Rectangle())
    }
  }

  /// Verified only when the code scanned off the contact's screen matches (spec 2.3).
  private func compare(_ scanned: Data, user: String) {
    guard let client = accounts.client else { return }
    change {
      guard try await Hub.run({ try client.safetyCodeMatches(who: user, scanned: scanned) }) else {
        problem = tr("That code doesn’t match. Check you scanned this contact’s code.")
        return
      }
      try await Verification.setVerified(
        user, true, accounts: accounts, inbox: inbox, friends: friends, outbox: outbox)
    }
  }

  private func change(_ work: @escaping @MainActor () async throws -> Void) {
    Task {
      do {
        try await work()
      } catch {
        problem = Problems.words(for: error)
      }
      await load()
    }
  }

  /// In fives, three to a line, from its digits only: the core's own spacing cuts the fives in the wrong places.
  private static func grouped(_ number: String) -> String {
    let digits = Array(number.filter(\.isNumber))
    let fives = stride(from: 0, to: digits.count, by: 5).map {
      String(digits[$0..<min($0 + 5, digits.count)])
    }
    return stride(from: 0, to: fives.count, by: 3).map {
      fives[$0..<min($0 + 3, fives.count)].joined(separator: " ")
    }
    .joined(separator: "\n")
  }

  private func load() async {
    friends.keyChangeSeen(friend)  // the list no longer marks it
    guard let client = accounts.client, let user = friend.user else { return }
    let loaded = try? await Hub.run { try ContactState.loadWithSafetyNumber(client, user: user) }
    if client === accounts.client, !Task.isCancelled, let loaded {
      safetyNumber = loaded.safetyNumber.map(Self.grouped) ?? ""
      state = loaded
      asked = true
      updated(user, loaded)
    }
  }
}

/// The camera on a contact's safety code.
private struct SafetyScan: View {
  let found: (Data) -> Void
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    NavigationStack {
      Group {
        if QRScanner.isAvailable {
          QRScanner(found: { _ in }, bytes: found).ignoresSafeArea(edges: .bottom)
        } else {
          ContentUnavailableView(tr("No Camera"), systemImage: "camera")
        }
      }
      .navigationTitle(tr("Scan QR Code"))
      .navigationBarTitleDisplayMode(.inline)
      .toolbar { ToolbarItem(placement: .topBarLeading) { Button(role: .close) { dismiss() } } }
    }
  }
}

private struct ContactTechnicalDetails: View {
  let friend: Friend
  let state: ContactState
  let safetyNumber: String
  @Environment(Friends.self) private var friends
  @State private var waitShown = ContactTechnicalDetails.waitOptionShown
  /// "Wait 5 s Before Sending" is hidden: five quick taps on Identity show it.
  static var waitOptionShown: Bool {
    get { UserDefaults.standard.bool(forKey: "settings.waitOptionShown") }
    set { UserDefaults.standard.set(newValue, forKey: "settings.waitOptionShown") }
  }

  var body: some View {
    Form {
      Section {
        StatusRow(
          title: tr("Identity"),
          value: state.contact?.unconfirmed == true || friend.keyChanged ? tr("Changed") : "",
          check: state.contact?.unconfirmed == true ? .problem : friend.keyChanged ? .waiting : .ok)
          .contentShape(Rectangle())
          .onTapGesture(count: 5) {
            withAnimation(.smooth) { waitShown.toggle() }
            Self.waitOptionShown = waitShown
            UINotificationFeedbackGenerator().notificationOccurred(.success)
          }
        if !state.sessions.isEmpty {
          StatusRow(title: tr("Sealed Yos"), value: "", check: .ok)
          StatusRow(title: tr("Devices"), value: "\(state.sessions.count)", check: state.sessionsCheck)
        }
      }
      Section(tr("Keys")) { keyInfo }
      if waitShown {
        Section {
          let current = friends.all.first { $0.key == friend.key }
          Toggle(
            tr("Wait 5 s Before Sending"),
            isOn: Binding(
              get: { current?.undoFirst ?? false },
              set: {
                friends.setUndoFirst(friend, $0)
                if $0 { friends.setUndoSeconds(friend, 5) }
              }))
        }
      }
    }
    .navigationTitle(tr("Technical Details"))
    .navigationBarTitleDisplayMode(.inline)
  }

  @ViewBuilder private var keyInfo: some View {
    PublicKeyRow(title: tr("User ID"), value: friend.user ?? "").accessibilityElement(children: .combine)
    if let key = state.accountKey {
      PublicKeyRow(title: tr("Account Key"), value: key).accessibilityElement(children: .combine)
    }
    if state.safetyNumber != nil {
      PublicKeyRow(title: tr("Safety Number"), value: safetyNumber).accessibilityElement(children: .combine)
    }
    ForEach(state.sessions, id: \.device) { session in
      PublicKeyRow(title: tr("Device Key"), value: session.device).accessibilityElement(children: .combine)
    }
  }
}

/// Reload trigger for contact pages: another core, or a friend's chat, key, gone or blocked state changed.
struct Reload: Equatable {
  let client: ObjectIdentifier?
  let friends: [String]

  init(_ client: YoClient?, _ friends: [Friend]) {
    self.client = client.map(ObjectIdentifier.init)
    self.friends = friends.map {
      "\($0.key)/\($0.user ?? "")/\($0.keyChanged)/\($0.gone)/\($0.blocked)"
    }
  }
}
