// Why TLS refused the hub's certificate (HubTransport.refusal). Foundation only: tests/tls-refusal.sh.
import Foundation

enum TLSRefusal: Equatable, Sendable {
  case foreignRoot
  case wrongName
  case other(Int?)

  static let place = ""

  init(trustCode: Int?) { self = .other(trustCode) }

  var expected: Bool { false }

  func code(_ urlCode: Int) -> String { String(urlCode) }
}
