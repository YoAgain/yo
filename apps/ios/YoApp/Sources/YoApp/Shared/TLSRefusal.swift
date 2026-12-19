// Why TLS refused the hub's certificate (HubTransport.refusal). Foundation only: tests/tls-refusal.sh.
import Foundation

/// The trust's own verdict on the hub's certificate when TLS refused it, by SecTrustEvaluateWithError's OSStatus.
enum TLSRefusal: Equatable, Sendable {
  /// A root this phone does not trust (errSecNotTrusted): a network that intercepts TLS (a filter, a school's or
  /// company's WLAN, a portal) and shows its own certificate. The phone's place, not the app's or the hub's: expected.
  case foreignRoot
  /// A certificate for another name (errSecHostNameMismatch): a problem.
  case wrongName
  /// Any other reason, by its code (nil: none given): a problem.
  case other(Int?)

  /// The same for every route: counted once a day (CountedErrors), not reported once per route.
  static let place = "HubTransport TLS"

  /// errSecNotTrusted and errSecHostNameMismatch (Security is not on Linux).
  private static let notTrusted = -67843
  private static let hostNameMismatch = -67602

  init(trustCode: Int?) {
    switch trustCode {
    case Self.notTrusted: self = .foreignRoot
    case Self.hostNameMismatch: self = .wrongName
    default: self = .other(trustCode)
    }
  }

  var expected: Bool { self == .foreignRoot }

  /// The counted code: the URL error's, then the reason ("-1200/foreignRoot", "-1202/other/-67609").
  func code(_ urlCode: Int) -> String {
    switch self {
    case .foreignRoot: "\(urlCode)/foreignRoot"
    case .wrongName: "\(urlCode)/wrongName"
    case .other(let trust?): "\(urlCode)/other/\(trust)"
    case .other(nil): "\(urlCode)/other"
    }
  }
}
