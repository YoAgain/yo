import Foundation

/// The account is full. With fewer than 16 devices listed, the hub gives the place of a removed one again only after ten
/// minutes. Said the same wherever a device comes in.
enum DeviceLimit {
  static let most = 16

  /// Before a new device is let in: the devices one of which has to go for it, the longest unused first, never this one
  /// (`mine`); nil while there is room.
  static func toChoose<Device>(
    _ devices: [Device], mine: UInt8, number: (Device) -> UInt8, lastSeen: (Device) -> Date
  ) -> [Device]? {
    guard devices.count >= most else { return nil }
    return devices.filter { number($0) != mine }.sorted { lastSeen($0) < lastSeen($1) }
  }

  /// The English; `tr` has it in Settings' language.
  static func text(_ devices: Int) -> String {
    devices < 16
      ? trKey("The place of a device you removed is free after 10 minutes. Try again then.")
      : trKey("Your account has 16 devices. Remove one on your other device in Yodentity › Devices, then try again.")
  }

  // settings-l10n: off (the new device's linking page is the core: English)
  /// On the page where one can be chosen to go.
  static func choose(_ devices: Int) -> String {
    devices < 16
      ? "The place of a device you removed is free after 10 minutes. Try again then, or choose one to remove now; it gets signed out."
      : "Your account has the most devices it can have. Choose one to remove; it gets signed out."
  }
  // settings-l10n: on
}

/// When the hub is asked whether an approved device joined: soon at first, then as long as a code is good.
func joinPauses() -> [Duration] {
  Array(repeating: .seconds(3), count: 20) + Array(repeating: .seconds(15), count: 36)
}
