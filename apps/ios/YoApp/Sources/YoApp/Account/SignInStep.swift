import Foundation
import YoCore

/// A step of a sign-in: a new name, the account's key, a passkey, the iCloud Keychain, a link. Under a system alert, Face
/// ID or a call's banner it goes on. Yo left for longer than iOS gives time in the background, it stops there, and is made
/// again by itself once Yo is back in front: the core goes on with the device it saved, so it stays one account and one
/// device.
@MainActor
enum SignInStep {
  /// What the phone says (`UIKit`'s in the app, a test's own).
  struct Phone {
    /// How often Yo went to the background so far.
    var left: @MainActor () -> Int
    var inBackground: @MainActor () -> Bool
    /// Waits until Yo is in front on its fresh connections: those of before are cut off as it comes back. False: cancelled.
    var untilInFront: @MainActor () async -> Bool
    /// Background time for the step; its end.
    var begin: @MainActor () -> @MainActor () -> Void
  }

  /// In front all the time, and another process kept the state or the connections were made anew: so many tries more.
  private static let triesInFront = 3

  /// `cancelled`: the person's Cancel, which ends the core's tries but not this task. No try begins after it.
  static func run<T>(
    _ phone: Phone, cancelled: @MainActor () -> Bool = { false }, _ step: @MainActor () async throws -> T
  ) async throws -> T {
    var tries = 0
    while true {
      guard !cancelled() else { throw CancellationError() }
      let left = phone.left()
      let end = phone.begin()
      defer { end() }
      do {
        return try await step()
      } catch {
        guard !Task.isCancelled, !cancelled() else { throw error }
        if phone.left() != left || phone.inBackground() {
          guard cutOff(error) else { throw error }
        } else {
          guard let error = error as? YoError, SharedAccess.isUnavailable(error) || SharedAccess.isCut(error),
            tries < triesInFront
          else { throw error }
          tries += 1
        }
        end()
        guard await phone.untilInFront() else { throw error }
      }
    }
  }

  /// May have failed only as Yo was in the background (no turn, no connection, the keychain locked), never an answer of
  /// the hub's.
  private static func cutOff(_ error: Error) -> Bool {
    guard let error = error as? YoError else { return error is Keychain.Failure }
    switch error {
    case .Network, .Save, .State, .Closed: return true
    default: return false
    }
  }
}
