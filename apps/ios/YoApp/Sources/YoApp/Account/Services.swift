// Settings › Devices › Services: the services this account is connected with (IFTTT…), since when, and Disconnect.
// The core keeps the connections (synced, the same on every device); Disconnect is its disconnect: the service is told,
// end-to-end encrypted, and forgets this account.
import SwiftUI
import YoCore

/// A service as the section shows it.
struct ConnectedService: Sendable, Identifiable, Equatable {
  enum Phase: Sendable { case connected, connecting, disconnecting }
  let user: String
  let name: String
  let phase: Phase
  /// Since when it is connected; nil when not (yet), or the core does not say.
  let since: Date?
  var id: String { user }

  /// Connected, on the way there, or on the way out; refused or ended ones are not shown.
  init?(_ connection: YoConnection, sinceMs: UInt64) {
    if connection.ending {
      phase = .disconnecting
    } else if connection.connected {
      phase = .connected
    } else if connection.waiting {
      phase = .connecting
    } else {
      return nil
    }
    user = connection.user
    name = connection.name
    since = phase == .connected && sinceMs > 0 ? Date(timeIntervalSince1970: Double(sinceMs) / 1000) : nil
  }

  /// The line under its name, in Settings' language.
  @MainActor var detail: String {
    switch phase {
    case .connecting: tr("Connecting…")
    case .disconnecting: tr("Disconnecting…")
    case .connected:
      since.map {
        tr("Connected since %@", $0.formatted(Date.FormatStyle(date: .abbreviated, time: .omitted).locale(SettingsLanguage.shared.locale)))
      } ?? tr("Connected")
    }
  }
}

extension AccountStore {
  /// The account's services, off the main actor.
  func connectedServices() async -> [ConnectedService] {
    guard let client else { return [] }
    let found = try? await Hub.run(reportErrors: false) {
      client.connections().compactMap { ConnectedService($0, sinceMs: client.connectedSinceMs(user: $0.user)) }
    }
    return found ?? []
  }

  func disconnectService(_ user: String) async throws {
    guard let client else { throw AccountError.hub(.State) }
    try await Hub.run { try client.disconnectService(user: user) }
  }
}

/// The section, for Settings › Devices.
@MainActor
struct ServicesSection: View {
  @Environment(AccountStore.self) private var accounts
  @Environment(Inbox.self) private var inbox
  @State private var services: [ConnectedService] = []
  @State private var leaving: ConnectedService?
  @State private var problem: String?

  var body: some View {
    Section {
      if services.isEmpty {
        Text(tr("No Connected Services")).foregroundStyle(.secondary)
      }
      ForEach(services) { service in
        HStack {
          Label {
            VStack(alignment: .leading, spacing: 2) {
              Text(service.name)
              Text(service.detail).font(.footnote).foregroundStyle(.secondary)
            }
          } icon: {
            Avatar(name: service.name, size: 30)
          }
          Spacer(minLength: 0)
          if service.phase == .connected {
            Button(tr("Disconnect"), role: .destructive) { leaving = service }
              .buttonStyle(.borderless)
              .accessibilityIdentifier("services.disconnect")
          }
        }
        .accessibilityIdentifier("services.row")
      }
    } header: {
      Text(tr("Services"))
    } footer: {
      Text(
        services.isEmpty
          ? tr("Services you connect, like IFTTT, show here.")
          : tr("A connected service can Yo you and sees the Yos you send it."))
    }
    // Again when a service answered (connected, ended), or another device of the account changed one.
    .task(id: inbox.connectionsChanged) { await load() }
    .alert(tr("Disconnect %@?", leaving?.name ?? ""), isPresented: $leaving.isPresent, presenting: leaving) { service in
      Button(tr("Disconnect"), role: .destructive) { Task { await disconnect(service) } }
      Button(tr("Cancel"), role: .cancel) {}
    } message: { service in
      Text(tr("%@ can’t Yo you any more and forgets your account. You can connect it again later.", service.name))
    }
    .settingsProblemAlert($problem)
  }

  private func load() async {
    let found = await accounts.connectedServices()
    withAnimation { services = found }
  }

  private func disconnect(_ service: ConnectedService) async {
    do {
      try await accounts.disconnectService(service.user)
    } catch {
      problem = Problems.words(for: error)
    }
    await load()
  }
}
