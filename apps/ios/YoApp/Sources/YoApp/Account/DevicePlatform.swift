// A device in the account's list by the app it runs (Yo-App `PLATFORM/BUILD`): what to call it and its symbol.
import Foundation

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
