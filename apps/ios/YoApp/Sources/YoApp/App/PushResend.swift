// When the push token goes to the hub (Push.send), without UIKit: tested on Linux (tests/push-resend.sh).

enum PushResend {
  /// Whether `token` goes to the hub: one it has not taken from this client yet (`taken`: the last it took for the
  /// account; `sameClient`: from the client open now). On the app's return (`onReturn`) only when no earlier try
  /// still runs (`running`): that one keeps its waits. Without this the tries ended after a few minutes (a phone
  /// offline, a TLS error) and the hub went without the token until the app was started anew, days later on iOS.
  static func due(token: String?, taken: String?, sameClient: Bool, running: Int, onReturn: Bool) -> Bool {
    guard let token else { return false }
    if taken == token && sameClient { return false }
    return !onReturn || running == 0
  }
}
