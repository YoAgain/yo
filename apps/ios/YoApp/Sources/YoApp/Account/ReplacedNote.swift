import Foundation

/// Said once on the welcome and the Sign In card of a device whose account another one has: why, and how many Yos from
/// here were never sent.
@MainActor func replacedNote(inactive: Bool, unsent: Int) -> String {
  let why = inactive
    ? tr("This device was removed because it wasn't used for a long time. Link it again from your other device.")
    : tr("Your account is in use on another device.")
  return unsent > 0 ? "\(why) \(tr("Yos not sent: %lld.", unsent))" : why
}
