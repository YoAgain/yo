import Foundation

/// Said once on the welcome and the Sign In card of a device whose account another one has: why, and how many Yos from
/// here were never sent.
@MainActor func replacedNote(inactive: Bool, unsent: Int) -> String {
  let why = inactive ? replacedDeviceMessage(inactive: true) : tr("Your account is in use on another device.")
  return unsent > 0 ? "\(why) \(tr("Yos not sent: %lld.", unsent))" : why
}
