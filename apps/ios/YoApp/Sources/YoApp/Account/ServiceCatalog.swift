// The Yo Services catalog as the app reads it: words from outside, so only what the app knows is taken, and briefly. No
// SwiftUI and no core here: apps/ios/tests/service-catalog.sh runs it on Linux. As Android's Services.kt.
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// A bridge the account is connected with, or on the way there or out.
struct ConnectedService: Sendable, Identifiable, Equatable {
  enum Phase: Sendable { case connected, connecting, disconnecting }
  let user: String
  let name: String
  let phase: Phase
  /// Since when it is connected; nil when not (yet), or the core does not say.
  let since: Date?
  var id: String { user }
}

/// One entry of the catalog.
struct ServiceEntry: Sendable, Identifiable, Equatable {
  let name: String
  var about = ""
  /// Connects Yo with another service; else a bot to Yo.
  let bridge: Bool
  var help: String?
  var logo: String?

  var id: String { name.lowercased() }
  var isTest: Bool { id == "pingtest" || about.lowercased().contains("(for tests)") }

  /// Its picture: only one of the catalog's own host, by the path the server gives.
  var logoURL: URL? {
    guard let logo, logo.wholeMatch(of: /\/services\/[A-Za-z0-9._-]{1,64}\.png(\?v=[A-Za-z0-9]{1,64})?/) != nil else { return nil }
    return URL(string: ServiceCatalog.base + logo)
  }

  /// Where connecting it begins, in the browser: the catalog's address if it is one of a partner's known here, else
  /// justyo.co's own page for the service.
  var connectURL: URL {
    if let help, let match = help.wholeMatch(of: /https:\/\/([a-z0-9.-]+)\/[A-Za-z0-9._\/-]*/),
      ServiceCatalog.partners.contains(String(match.1)), let url = URL(string: help)
    {
      return url
    }
    return URL(string: "https://justyo.co/p/services/\(id)") ?? URL(string: "https://justyo.co")!
  }
}

/// A bridge's row: of the catalog, of the account's connections, or both.
struct BridgeServiceItem: Sendable, Identifiable, Equatable {
  let entry: ServiceEntry
  let connection: ConnectedService?
  let id: String
}

enum ServiceCatalog {
  static let base = "https://api.justyo.app"
  /// Whose pages the app opens from the catalog; a new partner's until then by way of justyo.co.
  static let partners: Set<String> = ["justyo.co", "ifttt.com", "ifttt.ai"]
  static let maxBytes = 256 * 1024
  static let maxEntries = 40
  static let maxAbout = 80

  /// Direct, outside OHTTP (YoIP 4.1): so it says nothing of who asks. The same for everybody: no account, no cookie, and
  /// not the app's version or the phone's languages, which URLSession names by itself.
  static func request(_ url: URL) -> URLRequest {
    var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
    request.httpShouldHandleCookies = false
    request.setValue("Yo", forHTTPHeaderField: "User-Agent")
    request.setValue("en", forHTTPHeaderField: "Accept-Language")
    return request
  }

  /// As long as the server says it holds (an hour), it is not asked for again, however often the page opens.
  static func fresh(_ at: Date?, now: Date = Date()) -> Bool {
    at.map { (0..<3600).contains(now.timeIntervalSince($0)) } ?? false
  }

  /// The entries the app can show; nil for no catalog at all, or one with nothing in it: the one before stays then. An
  /// entry that does not read is left out, the others stay. A bot is only what says so (`"bridge": null`): an entry of a
  /// later kind is never offered as one.
  static func decode(_ data: Data, includeTests: Bool) -> [ServiceEntry]? {
    guard data.count <= maxBytes, let list = try? JSONSerialization.jsonObject(with: data) as? [Any] else { return nil }
    var seen: Set<String> = []
    var entries: [ServiceEntry] = []
    for case let raw as [String: Any] in list where entries.count < maxEntries {
      guard let name = raw["name"] as? String, name.wholeMatch(of: /[A-Za-z0-9._]{1,32}/) != nil, let kind = raw["bridge"]
      else { continue }
      let bridge = kind as? [String: Any]
      guard bridge != nil || kind is NSNull else { continue }
      let entry = ServiceEntry(
        name: name, about: brief(raw["about"] as? String ?? ""), bridge: bridge != nil,
        help: bridge?["help_url"] as? String, logo: raw["logo"] as? String)
      guard includeTests || !entry.isTest, seen.insert(entry.id).inserted else { continue }
      entries.append(entry)
    }
    return entries.isEmpty ? nil : entries
  }

  /// One short line: no line breaks, control or direction characters.
  static func brief(_ text: String) -> String {
    var plain = String.UnicodeScalarView()
    for scalar in text.unicodeScalars {
      switch scalar.properties.generalCategory {
      case .control, .format, .lineSeparator, .paragraphSeparator, .privateUse, .unassigned: plain.append(" ")
      default: plain.append(scalar)
      }
    }
    let line = String(plain).split(whereSeparator: \.isWhitespace).joined(separator: " ")
    return line.count <= maxAbout ? line : String(line.prefix(maxAbout - 1)) + "…"
  }

  /// The catalog's bridges, each with its connection, then every connection the catalog does not name (no catalog here
  /// yet, or a service taken out of it): what is connected can always be disconnected.
  static func bridgeItems(catalog: [ServiceEntry], connections: [ConnectedService]) -> [BridgeServiceItem] {
    var left = connections
    var items: [BridgeServiceItem] = []
    for entry in catalog where entry.bridge {
      let index = left.firstIndex { $0.name.lowercased() == entry.id }
      items.append(BridgeServiceItem(entry: entry, connection: index.map { left.remove(at: $0) }, id: entry.id))
    }
    return items + left.map {
      BridgeServiceItem(entry: ServiceEntry(name: $0.name, bridge: true), connection: $0, id: "user:" + $0.user)
    }
  }
}
