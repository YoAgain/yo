import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// `Yo-App` on the wire (YoIP 4.1): only where the hub reads it outside. A direct request (discovery, help, a
/// development hub) names it; a wrapped one (`/v1/ohttp`) names it only inside, and a ticket transfer carries the one
/// sealed in its ticket (OyIP 4.1), so the TLS proxy sees neither's app and version. As Android's `namesAppOutside`.
enum OuterApp {
  static func named(path: String) -> Bool {
    let route = path.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? path
    return route != "/v1/ohttp" && !route.hasPrefix("/v1/blobs/t/")
  }

  /// Names the app (`wire`) on `request` for `path`, or makes sure it names none.
  static func name(_ request: inout URLRequest, path: String, wire: String) {
    request.setValue(named(path: path) ? wire : nil, forHTTPHeaderField: "Yo-App")
  }
}
