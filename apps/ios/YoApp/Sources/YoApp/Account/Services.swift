// Settings › Services: the Yo Services catalog (api.justyo.app/services) and the services this account is connected
// with (IFTTT…), since when, and Disconnect. A bot tapped is asked about on the list ("Add & Yo").
// The core keeps the connections (synced, the same on every device); Disconnect is its disconnect: the service is told,
// end-to-end encrypted, and forgets this account.
import Foundation
import ImageIO
import SwiftUI
import YoCore

extension ConnectedService {
  /// Connected, on the way there, or on the way out; refused or ended ones are not shown.
  init?(_ connection: YoConnection, sinceMs: UInt64) {
    let phase: Phase
    if connection.ending {
      phase = .disconnecting
    } else if connection.connected {
      phase = .connected
    } else if connection.waiting {
      phase = .connecting
    } else {
      return nil
    }
    let since = phase == .connected && sinceMs > 0 ? Date(timeIntervalSince1970: Double(sinceMs) / 1000) : nil
    self.init(user: connection.user, name: connection.name, phase: phase, since: since)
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

/// Asked only while Settings › Services is open, at most once an hour; the catalog and its pictures stay on the phone.
extension ServiceCatalog {
  private static let endpoint = URL(string: base + "/services")!
  private static let cacheKey = "services.catalog.v1"
  private static let timeKey = "services.catalog.at"
  private static let maxLogoBytes = 512 * 1024

  private static let session: URLSession = {
    let config = URLSessionConfiguration.ephemeral
    config.httpCookieStorage = nil
    config.httpShouldSetCookies = false
    config.urlCredentialStorage = nil
    config.urlCache = nil
    config.timeoutIntervalForRequest = 12
    config.timeoutIntervalForResource = 15
    return URLSession(configuration: config)
  }()

  static func cached(includeTests: Bool = Hub.isDevApp) -> [ServiceEntry]? {
    guard let data = UserDefaults.standard.data(forKey: cacheKey) else { return nil }
    return decode(data, includeTests: includeTests)
  }

  static var isFresh: Bool { fresh(UserDefaults.standard.object(forKey: timeKey) as? Date) }

  static func fetch(includeTests: Bool = Hub.isDevApp) async -> [ServiceEntry]? {
    guard let data = await load(endpoint, most: maxBytes), let entries = decode(data, includeTests: includeTests)
    else { return nil }
    UserDefaults.standard.set(data, forKey: cacheKey)
    UserDefaults.standard.set(Date(), forKey: timeKey)
    return entries
  }

  /// A service's picture, small; kept once it reads as one.
  static func logo(_ url: URL) async -> UIImage? {
    let folder = URL.cachesDirectory.appending(path: "service-logos", directoryHint: .isDirectory)
    let file = folder.appending(path: "\(url.lastPathComponent)-\(url.query() ?? "")")
    if let kept = try? Data(contentsOf: file), let image = picture(kept) { return image }
    guard let data = await load(url, most: maxLogoBytes), let image = picture(data) else { return nil }
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try? data.write(to: file, options: .atomic)
    return image
  }

  private static func picture(_ data: Data) -> UIImage? {
    let options = [
      kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 144,
    ] as [CFString: Any]
    guard let source = CGImageSourceCreateWithData(data as CFData, nil),
      let size = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
      let width = size[kCGImagePropertyPixelWidth] as? Int, let height = size[kCGImagePropertyPixelHeight] as? Int,
      max(width, height) <= 2048,
      let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    else { return nil }
    return UIImage(cgImage: image)
  }

  /// Never more than `most` bytes, and never from anywhere else.
  private static func load(_ url: URL, most: Int) async -> Data? {
    guard let (bytes, response) = try? await session.bytes(for: request(url), delegate: NoRedirects()),
      (response as? HTTPURLResponse)?.statusCode == 200, response.expectedContentLength <= Int64(most)
    else { return nil }
    var data = Data()
    do {
      for try await byte in bytes {
        data.append(byte)
        if data.count > most {
          bytes.task.cancel()
          return nil
        }
      }
    } catch { return nil }
    return data
  }

  private final class NoRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
      _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
      newRequest request: URLRequest
    ) async -> URLRequest? { nil }
  }
}

extension AccountStore {
  /// The account's services, off the main actor; nil when they could not be read, or are another account's by now.
  func connectedServices() async -> [ConnectedService]? {
    guard let client else { return nil }
    let found = try? await Hub.run(reportErrors: false) {
      client.connections().compactMap { ConnectedService($0, sinceMs: client.connectedSinceMs(user: $0.user)) }
    }
    return client === self.client ? found : nil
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
  @Environment(\.dynamicTypeSize) private var typeSize

  @State private var catalog: [ServiceEntry]
  /// nil until read: no row says "Connect" for what may be connected.
  @State private var connections: [ConnectedService]?
  /// Being disconnected from here (user ids).
  @State private var ending: Set<String> = []
  @State private var loading: Bool
  @State private var leaving: ConnectedService?
  /// The page outside Yo a bridge is connected on, asked about first.
  @State private var opening: URL?
  @State private var problem: String?

  init(onDone: @escaping () -> Void = {}) {
    self.onDone = onDone
    let cached = ServiceCatalog.cached()
    _catalog = State(initialValue: cached ?? [])
    _loading = State(initialValue: cached == nil)
  }

  private var bridges: [BridgeServiceItem] { ServiceCatalog.bridgeItems(catalog: catalog, connections: connections ?? []) }
  private var bots: [ServiceEntry] { catalog.filter { !$0.bridge } }
  /// Only a friend who is a bot counts, never a person with a name like it.
  private var addedSkeletons: Set<String> {
    Set(friends.all.filter { $0.bot && !$0.blocked && !$0.gone && !$0.request && $0.group == nil }.map { Username.skeleton($0.name) })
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
        }
      }
      if catalog.isEmpty {
        Section {
          if loading {
            ProgressView().frame(maxWidth: .infinity)
          } else {
            Text(tr("Couldn’t load services.")).foregroundStyle(.secondary)
            Button(tr("Retry")) { Task { await loadCatalog() } }
          }
        }
      }
    }
    .navigationTitle(tr("Services"))
    .accessibilityIdentifier("services.page")
    .refreshable { await loadCatalog(again: true) }
    .task { await loadCatalog() }
    // Again when a service answered (connected, ended), or another device of the account changed one.
    .task(id: "\(accounts.account?.username ?? "")/\(accounts.client != nil)/\(inbox.connectionsChanged)") { await followConnections() }
    .onChange(of: accounts.account?.username) { (connections, leaving, ending) = (nil, nil, []) }
    .alert(tr("Disconnect %@?", leaving?.name ?? ""), isPresented: $leaving.isPresent, presenting: leaving) { service in
      Button(tr("Disconnect"), role: .destructive) { Task { await disconnect(service) } }
      Button(tr("Cancel"), role: .cancel) {}
    } message: { service in
      Text(tr("%@ can’t Yo you any more and forgets your account. You can connect it again later.", service.name))
    }
    .alert(tr("Open %@?", opening?.host() ?? ""), isPresented: $opening.isPresent, presenting: opening) { url in
      Button(tr("Open")) { openURL(url) }
      Button(tr("Cancel"), role: .cancel) {}
    }
    .settingsProblemAlert($problem)
  }

  /// A picture, the name with one line under it, and what a tap does; with accessibility sizes that goes below.
  private func row(_ entry: ServiceEntry, line: String, @ViewBuilder action: () -> some View) -> some View {
    let layout = typeSize.isAccessibilitySize
      ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8)) : AnyLayout(HStackLayout(spacing: 12))
    return layout {
      HStack(spacing: 12) {
        if entry.bridge {
          ServiceIcon(name: entry.name, logoURL: entry.logoURL)
        } else {
          BotServiceIcon(name: entry.name, logoURL: entry.logoURL)
        }
        VStack(alignment: .leading, spacing: 2) {
          Text(entry.name)
          if !line.isEmpty { Text(line).font(.footnote).foregroundStyle(.secondary) }
        }
        Spacer(minLength: 0)
      }
      action()
    }
  }

  @ViewBuilder
  private func bridgeRow(_ item: BridgeServiceItem) -> some View {
    if let connection = item.connection {
      let leaves = ending.contains(connection.user)
      row(item.entry, line: leaves ? tr("Disconnecting…") : connection.detail) {
        if connection.phase == .connected && !leaves {
          Button(tr("Disconnect"), role: .destructive) { leaving = connection }
            .buttonStyle(.borderless)
            .accessibilityLabel([tr("Disconnect"), item.entry.name].joined(separator: ", "))
            .accessibilityIdentifier("services.disconnect")
        }
      }
      .accessibilityIdentifier("services.row")
    } else {
      Button {
        if connections != nil { opening = item.entry.connectURL }
      } label: {
        row(item.entry, line: about(item.entry)) {
          if connections != nil {
            HStack(spacing: 4) {
              Text(tr("Connect"))
              Image(systemName: "arrow.up.right").font(.footnote.weight(.semibold)).accessibilityHidden(true)
            }
            .font(.subheadline.weight(.medium))
            .foregroundStyle(Color.amethyst)
          }
        }
      }
      .tint(Color(.label))
      .accessibilityIdentifier("services.connect")
    }
  }

  /// Opens the list, which asks "Add … & Yo" (or "Yo" for a friend): the tap here sends nothing.
  private func botRow(_ bot: ServiceEntry, added: Bool) -> some View {
    Button {
      Invite.shared.pending = bot.name
      onDone()
    } label: {
      row(bot, line: about(bot)) {
        if added {
          Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).accessibilityLabel(tr("Added"))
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

  /// The catalog is in English: the texts known here in Settings' language, another as it came.
  private static let abouts = [
    trKey("Connects Yo with IFTTT."), trKey("Sends back what you send."),
    trKey("Thinks for a moment, then answers with a picture."),
  ]
  private func about(_ entry: ServiceEntry) -> String { Self.abouts.contains(entry.about) ? tr(entry.about) : entry.about }

  private func loadCatalog(again: Bool = false) async {
    if !again && !catalog.isEmpty && ServiceCatalog.isFresh { return }
    loading = true
    let fetched = await ServiceCatalog.fetch()
    withAnimation {
      if let fetched { catalog = fetched }  // else the one from before stays
      loading = false
    }
  }

  private func loadConnections() async {
    guard let found = await accounts.connectedServices() else { return }
    withAnimation { connections = found }
  }

  /// Read now, and again while one is connecting: a connect nobody answers runs out by itself, without an event.
  private func followConnections() async {
    await loadConnections()
    while !Task.isCancelled, connections?.contains(where: { $0.phase == .connecting }) ?? true {
      try? await Task.sleep(for: .seconds(connections == nil ? 2 : 30))
      guard !Task.isCancelled else { return }
      await loadConnections()
    }
  }

  private func disconnect(_ service: ConnectedService) async {
    guard ending.insert(service.user).inserted else { return }
    let client = accounts.client
    var failed: String?
    do {
      try await accounts.disconnectService(service.user)
    } catch {
      failed = Problems.words(for: error)
    }
    if client === accounts.client { await loadConnections() }
    ending.remove(service.user)
    guard client === accounts.client else { return }
    // Ended meanwhile, by another device or although the answer was lost: nothing to say.
    if connections?.contains(where: { $0.user == service.user && $0.phase == .connected }) ?? true { problem = failed }
  }
}

private struct ServiceIcon: View {
  let name: String
  let logoURL: URL?
  var size: CGFloat = 36
  @State private var logo: UIImage?

  var body: some View {
    Group {
      if let logo {
        Image(uiImage: logo)
          .resizable()
          .scaledToFill()
          .frame(width: size, height: size)
          .clipShape(.rect(cornerRadius: size * 0.24))
          .accessibilityHidden(true)
      } else {
        Avatar(name: name, size: size)
      }
    }
    .task(id: logoURL) {
      guard let logoURL else { return logo = nil }
      logo = await ServiceCatalog.logo(logoURL)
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
