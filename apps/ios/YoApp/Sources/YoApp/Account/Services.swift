// Settings › Services: the Yo Services catalog (api.justyo.app/services) and the services this account is connected
// with (IFTTT…), since when, and Disconnect. Bots (bridge == nil) can be tapped to add and Yo right away.
// The core keeps the connections (synced, the same on every device); Disconnect is its disconnect: the service is told,
// end-to-end encrypted, and forgets this account.
import Foundation
import SwiftUI
import YoCore

/// A connected (or connecting/disconnecting) bridge service from the core.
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

/// One entry of the Yo Services catalog (`GET https://api.justyo.app/services`).
struct ServiceEntry: Sendable, Codable, Identifiable, Equatable {
  struct Bridge: Sendable, Codable, Equatable {
    let helpUrl: String?
    let returnUrl: String?

    enum CodingKeys: String, CodingKey {
      case helpUrl = "help_url"
      case returnUrl = "return_url"
    }
  }

  let name: String
  let group: String?
  let about: String
  let bridge: Bridge?
  let logo: String?

  enum CodingKeys: String, CodingKey {
    case name, group, about, bridge, logo
  }

  var id: String { name.lowercased() }
  var isBridge: Bool { bridge != nil }

  var isTest: Bool {
    name.lowercased() == "pingtest" || about.lowercased().contains("(for tests)")
  }

  /// Logo image URL on api.justyo.app, only when relative ("/…") and safe.
  var logoURL: URL? {
    guard let logo, logo.hasPrefix("/"), !logo.hasPrefix("//"),
      let url = URL(string: ServiceCatalog.apiBase + logo),
      url.scheme?.lowercased() == "https",
      url.host()?.lowercased() == "api.justyo.app"
    else { return nil }
    return url
  }

  /// Where connecting this bridge begins: its `help_url` if safe HTTPS, else justyo.co's page for it.
  var connectURL: URL {
    if let help = bridge?.helpUrl, let url = URL(string: help),
      url.scheme?.lowercased() == "https",
      let host = url.host(), !host.isEmpty
    {
      return url
    }
    let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
    let slug = name.lowercased().addingPercentEncoding(withAllowedCharacters: allowed) ?? name.lowercased()
    return URL(string: "https://justyo.co/p/services/\(slug)") ?? URL(string: "https://justyo.co/p/services")!
  }
}

extension ServiceEntry {
  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    name = try c.decode(String.self, forKey: .name)
    group = try c.decodeIfPresent(String.self, forKey: .group)
    about = try c.decodeIfPresent(String.self, forKey: .about) ?? ""
    bridge = try c.decodeIfPresent(Bridge.self, forKey: .bridge)
    logo = try c.decodeIfPresent(String.self, forKey: .logo)
  }
}

/// A connectable service entry combined with this account's live connection state, if any.
struct BridgeServiceItem: Sendable, Identifiable, Equatable {
  let entry: ServiceEntry
  let connection: ConnectedService?
  var id: String { entry.id }
}

/// Fetches and caches `https://api.justyo.app/services` without cookies or account credentials.
enum ServiceCatalog {
  static let apiBase = "https://api.justyo.app"
  private static let endpoint = URL(string: apiBase + "/services")!
  private static let cacheKey = "services.catalog.v1"
  private static let maxBytes = 256 * 1024

  private static let session: URLSession = {
    let config = URLSessionConfiguration.ephemeral
    config.httpCookieStorage = nil
    config.httpShouldSetCookies = false
    config.urlCredentialStorage = nil
    config.timeoutIntervalForRequest = 12
    config.timeoutIntervalForResource = 15
    return URLSession(configuration: config)
  }()

  static func decode(_ data: Data, includeTests: Bool = Hub.isDevApp) -> [ServiceEntry]? {
    guard data.count <= maxBytes,
      let decoded = try? JSONDecoder().decode([ServiceEntry].self, from: data)
    else { return nil }
    return includeTests ? decoded : decoded.filter { !$0.isTest }
  }

  static func cached(includeTests: Bool = Hub.isDevApp) -> [ServiceEntry]? {
    guard let data = UserDefaults.standard.data(forKey: cacheKey) else { return nil }
    return decode(data, includeTests: includeTests)
  }

  static func fetch(includeTests: Bool = Hub.isDevApp) async -> [ServiceEntry]? {
    var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
    request.httpShouldHandleCookies = false
    guard let (data, response) = try? await session.data(for: request),
      let http = response as? HTTPURLResponse, http.statusCode == 200,
      let entries = decode(data, includeTests: includeTests)
    else { return nil }
    UserDefaults.standard.set(data, forKey: cacheKey)
    return entries
  }

  /// Connectable services from the catalog paired with live connections, plus any connected service missing from
  /// the catalog (offline without cache, or a removed service).
  static func bridgeItems(catalog: [ServiceEntry], connections: [ConnectedService]) -> [BridgeServiceItem] {
    let byName = Dictionary(connections.map { ($0.name.lowercased(), $0) }, uniquingKeysWith: { first, _ in first })
    var seen: Set<String> = []
    var items: [BridgeServiceItem] = []
    for entry in catalog where entry.isBridge {
      let key = entry.name.lowercased()
      seen.insert(key)
      items.append(BridgeServiceItem(entry: entry, connection: byName[key]))
    }
    for connection in connections {
      let key = connection.name.lowercased()
      guard seen.insert(key).inserted else { continue }
      items.append(
        BridgeServiceItem(
          entry: ServiceEntry(name: connection.name, group: nil, about: "", bridge: .init(helpUrl: nil, returnUrl: nil), logo: nil),
          connection: connection
        ))
    }
    return items
  }

  static func botItems(catalog: [ServiceEntry]) -> [ServiceEntry] {
    catalog.filter { !$0.isBridge }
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

/// Settings › Services: bridges (connect / disconnect) and bots to tap and Yo.
@MainActor
struct ServicesPage: View {
  var onDone: () -> Void

  @Environment(AccountStore.self) private var accounts
  @Environment(Inbox.self) private var inbox
  @Environment(Friends.self) private var friends
  @Environment(\.openURL) private var openURL

  @State private var catalog: [ServiceEntry]
  @State private var connections: [ConnectedService] = []
  @State private var loading: Bool
  @State private var loadFailed = false
  @State private var leaving: ConnectedService?
  @State private var problem: String?

  init(onDone: @escaping () -> Void = {}) {
    self.onDone = onDone
    let cached = ServiceCatalog.cached()
    _catalog = State(initialValue: cached ?? [])
    _loading = State(initialValue: cached == nil)
  }

  private var bridges: [BridgeServiceItem] { ServiceCatalog.bridgeItems(catalog: catalog, connections: connections) }
  private var bots: [ServiceEntry] { ServiceCatalog.botItems(catalog: catalog) }
  private var addedSkeletons: Set<String> {
    Set(friends.all.filter { !$0.blocked && !$0.gone && $0.group == nil }.map { Username.skeleton($0.name) })
  }

  var body: some View {
    let bridges = self.bridges
    let bots = self.bots
    let added = self.addedSkeletons
    Form {
      if !bridges.isEmpty {
        Section {
          ForEach(bridges) { item in
            bridgeRow(item)
          }
        } footer: {
          Text(tr("A connected service can Yo you and sees the Yos you send it."))
        }
      }
      if !bots.isEmpty {
        Section {
          ForEach(bots) { bot in
            botRow(bot, added: added.contains(Username.skeleton(bot.name)))
          }
        } header: {
          Text(tr("Bots"))
        } footer: {
          Text(tr("Tap a bot to add it and send a Yo."))
        }
      }
      if loading && bridges.isEmpty && bots.isEmpty {
        Section {
          HStack {
            Spacer()
            ProgressView()
            Spacer()
          }
        }
      } else if loadFailed && catalog.isEmpty {
        Section {
          Text(tr("Couldn’t load services.")).foregroundStyle(.secondary)
          Button(tr("Retry")) { Task { await refresh() } }
        }
      }
    }
    .navigationTitle(tr("Services"))
    .accessibilityIdentifier("services.page")
    .refreshable { await refresh() }
    .task { await loadCatalog() }
    // Again when a service answered (connected, ended), or another device of the account changed one.
    .task(id: inbox.connectionsChanged) { await loadConnections() }
    .alert(tr("Disconnect %@?", leaving?.name ?? ""), isPresented: $leaving.isPresent, presenting: leaving) { service in
      Button(tr("Disconnect"), role: .destructive) { Task { await disconnect(service) } }
      Button(tr("Cancel"), role: .cancel) {}
    } message: { service in
      Text(tr("%@ can’t Yo you any more and forgets your account. You can connect it again later.", service.name))
    }
    .settingsProblemAlert($problem)
  }

  @ViewBuilder
  private func bridgeRow(_ item: BridgeServiceItem) -> some View {
    if let connection = item.connection {
      HStack(spacing: 12) {
        ServiceIcon(name: item.entry.name, logoURL: item.entry.logoURL, size: 36)
        VStack(alignment: .leading, spacing: 2) {
          Text(item.entry.name)
          if !item.entry.about.isEmpty {
            Text(item.entry.about).font(.footnote).foregroundStyle(.secondary)
          }
          Text(connection.detail).font(.footnote).foregroundStyle(.secondary)
        }
        Spacer(minLength: 8)
        if connection.phase == .connected {
          Button(tr("Disconnect"), role: .destructive) { leaving = connection }
            .buttonStyle(.borderless)
            .accessibilityIdentifier("services.disconnect")
        } else {
          ProgressView()
        }
      }
      .accessibilityIdentifier("services.row")
    } else {
      Button {
        openURL(item.entry.connectURL)
      } label: {
        HStack(spacing: 12) {
          ServiceIcon(name: item.entry.name, logoURL: item.entry.logoURL, size: 36)
          VStack(alignment: .leading, spacing: 2) {
            Text(item.entry.name)
            if !item.entry.about.isEmpty {
              Text(item.entry.about).font(.footnote).foregroundStyle(.secondary)
            }
          }
          Spacer(minLength: 8)
          HStack(spacing: 4) {
            Text(tr("Connect"))
            Image(systemName: "arrow.up.right").font(.footnote.weight(.semibold))
          }
          .font(.subheadline.weight(.medium))
          .foregroundStyle(Color.amethyst)
        }
      }
      .tint(Color(.label))
      .accessibilityIdentifier("services.connect")
    }
  }

  private func botRow(_ bot: ServiceEntry, added: Bool) -> some View {
    Button {
      Invite.shared.pending = bot.name
      onDone()
    } label: {
      HStack(spacing: 12) {
        BotServiceIcon(name: bot.name, logoURL: bot.logoURL, size: 36)
        VStack(alignment: .leading, spacing: 2) {
          Text(bot.name)
          if !bot.about.isEmpty {
            Text(bot.about).font(.footnote).foregroundStyle(.secondary)
          }
        }
        Spacer(minLength: 8)
        if added {
          HStack(spacing: 4) {
            Text(tr("Added")).font(.footnote).foregroundStyle(.secondary)
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
          }
        } else {
          Text(tr("Add"))
            .font(.subheadline.weight(.medium))
            .foregroundStyle(Color.amethyst)
        }
      }
    }
    .tint(Color(.label))
    .accessibilityIdentifier("services.bot")
  }

  private func refresh() async {
    async let freshCatalog = ServiceCatalog.fetch()
    async let freshConnections = accounts.connectedServices()
    let (fetched, found) = await (freshCatalog, freshConnections)
    withAnimation {
      connections = found
      if let fetched {
        catalog = fetched
        loadFailed = false
      } else {
        loadFailed = catalog.isEmpty
      }
      loading = false
    }
  }

  private func loadCatalog() async {
    if catalog.isEmpty { loading = true }
    let fetched = await ServiceCatalog.fetch()
    withAnimation {
      if let fetched {
        catalog = fetched
        loadFailed = false
      } else {
        loadFailed = catalog.isEmpty
      }
      loading = false
    }
  }

  private func loadConnections() async {
    let found = await accounts.connectedServices()
    withAnimation { connections = found }
  }

  private func disconnect(_ service: ConnectedService) async {
    do {
      try await accounts.disconnectService(service.user)
    } catch {
      problem = Problems.words(for: error)
    }
    await loadConnections()
  }
}

private struct ServiceIcon: View {
  let name: String
  let logoURL: URL?
  var size: CGFloat = 36

  var body: some View {
    if let logoURL {
      AsyncImage(url: logoURL) { phase in
        switch phase {
        case .success(let image):
          image
            .resizable()
            .scaledToFill()
            .frame(width: size, height: size)
            .clipShape(.rect(cornerRadius: size * 0.24))
        default:
          Avatar(name: name, size: size)
        }
      }
    } else {
      Avatar(name: name, size: size)
    }
  }
}

private struct BotServiceIcon: View {
  let name: String
  let logoURL: URL?
  var size: CGFloat = 36

  var body: some View {
    ServiceIcon(name: name, logoURL: logoURL, size: size)
      .overlay(alignment: .bottomTrailing) {
        Text("/")
          .font(.yo(9))
          .foregroundStyle(.white)
          .frame(width: 15, height: 15)
          .background(Color.amethyst, in: .circle)
          .overlay { Circle().stroke(Color(.secondarySystemGroupedBackground), lineWidth: 1.5) }
          .offset(x: 2, y: 2)
          .accessibilityHidden(true)
      }
  }
}
