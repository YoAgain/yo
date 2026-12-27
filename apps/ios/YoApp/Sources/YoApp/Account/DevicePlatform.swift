// A device in the account's list by the app it runs (Yo-App `PLATFORM/BUILD`): what to call it and its symbol.
import Foundation

/// The devices another one of the account's is named the same as ("Computer" and "Computer"): these are shown with their
/// number, which the hub gives each once, and when they were linked.
func sameNamed(_ names: [(number: UInt8, name: String)]) -> Set<UInt8> {
  let alike = Dictionary(grouping: names) { $0.name.trimmingCharacters(in: .whitespaces).lowercased() }
  return Set(alike.values.filter { $0.count > 1 }.joined().map(\.number))
}

struct DevicePlatform: Equatable {
  /// "ios", "watchos", …, lower-cased; "" when the hub knows no app.
  let id: String

  init(app: String) { id = app.split(separator: "/").first.map { $0.lowercased() } ?? "" }

  /// nil when the hub knows no app (the list says "Device N").
  var name: String? {
    switch id {
    case "ios": "iPhone"
    case "android": "Android"
    case "watchos", "watch": "Apple Watch"
    case "wearos": "Wear OS"
    case "": nil
    default: "Computer"
    }
  }

  var symbol: String {
    switch id {
    case "ios", "android": "iphone"
    case "watchos", "watch": "applewatch"
    case "wearos": "watch.analog"
    case "cli", "yo": "terminal.fill"
    default: "laptopcomputer"
    }
  }
}
