// "Offline" that stays, reported as a problem (domain StuckOffline) through the diagnostics queue: once per episode
// on screen past 30 s ("running"), and at the next launch after the app was ended in one past 15 s ("relaunched": the
// person killed it to get going again). With the trail of the way to the hub just before (OfflineTrail).
import Foundation
import UIKit
import YoCore

@MainActor
enum StuckOffline {
  /// The app's one trail; the transport, the shared lock and the lifecycle write into it (`HubTrail`).
  nonisolated static let trail = OfflineTrail()

  private static let savedKey = "stuckOffline.episode"
  private static let sentKey = "stuckOffline.sent"
  private static var episode: OfflineEpisode?
  private static var ticking: Task<Void, Never>?
  private static let started = Date()
  private static var lastReturn: Date?
  private static var lastTap: Date?
  private static var returns = 0

  /// At launch: the hooks, and an episode the last run left saved (ended in it: killed or force-quit).
  static func start() {
    HubTrail.note = { trail.note($0) }
    HubTrail.started = { trail.started("\(OfflineTrail.route($0, $1)) [\($2)]") }
    HubTrail.ended = { trail.ended($0, $1) }
    trail.note("launch")
    let defaults = UserDefaults.standard
    if let data = defaults.data(forKey: savedKey) {
      defaults.removeObject(forKey: savedKey)
      if let saved = try? JSONDecoder().decode(OfflineEpisode.self, from: data), saved.worthReportingAfterRelaunch {
        report(saved, kind: "relaunched", running: saved.running)
      }
    }
  }

  /// An error as the trail names it: a core error's case, else its domain and code; never its text.
  nonisolated static func kind(of error: Error) -> String {
    if let yo = error as? YoError { return Diagnostics.name(yo) }
    let error = error as NSError
    return "\(error.domain) \(error.code)"
  }

  static func tapped() {
    lastTap = Date()
    trail.note("notification tapped")
  }

  /// Back in front after being away (`Reconnect.phase`).
  static func returned() {
    lastReturn = Date()
    returns += 1
    // Left during an episode and back without a kill: it ended there; one still on screen starts again.
    forget()
    if Availability.shared.offline { episode = OfflineEpisode(since: Date()) }
  }

  private static func forget() {
    episode = nil
    UserDefaults.standard.removeObject(forKey: savedKey)
  }

  /// How Yo came to the front last: by a tapped notification (within 10 s of it) or otherwise (its icon, a link, the
  /// App Switcher); a first return long after the process started follows a launch in the background.
  static var opened: String {
    guard let back = lastReturn else { return "not yet in front" }
    var how = lastTap.map { abs($0.timeIntervalSince(back)) < 10 } == true ? "notification tap" : "icon or other"
    if returns == 1, back.timeIntervalSince(started) > 3 { how += " (launched in the background before)" }
    return how
  }

  /// `Availability.offline` changed.
  static func offline(_ on: Bool, local: Bool, remote: Bool) {
    trail.note(on ? "Offline shown (local \(local ? 1 : 0), remote \(remote ? 1 : 0))" : "Offline cleared")
    ticking?.cancel()
    ticking = nil
    guard on else {
      // Cleared by leaving (out of front, nothing on screen to warn): kept, so a kill now is found at the next launch.
      if Reconnect.inFront { forget() } else { trail.note("left with Offline") }
      return
    }
    if episode == nil { episode = OfflineEpisode(since: Date()) }
    ticking = Task { @MainActor in
      var last = ContinuousClock.now
      while !Task.isCancelled {
        do { try await Task.sleep(for: .seconds(5)) } catch { return }
        let now = ContinuousClock.now
        let elapsed = last.duration(to: now)
        last = now
        // Only time on the screen counts; away, the episode waits (a kill then is found at the next launch).
        guard UIApplication.shared.applicationState != .background, var current = episode else { continue }
        let actions = current.tick(Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18)
        current.opened = opened
        current.network = Reconnect.network
        current.flags = "local \(Availability.shared.local ? 1 : 0), remote \(Availability.shared.remote ? 1 : 0)"
        current.trail = trail.entries
        current.running = trail.running
        episode = current
        if actions.contains(.save), let data = try? JSONEncoder().encode(current) {
          UserDefaults.standard.set(data, forKey: savedKey)
        }
        if actions.contains(.report) { report(current, kind: "running", running: trail.running) }
      }
    }
  }

  /// The way to the hub of a sign-up's `step`, which nobody waits on for long.
  static func signUpLine(_ step: String) -> SignUpLine {
    SignUpLine(Hub.transport, step: step, renew: HubTransport.renew) { how in Task { @MainActor in signUp(how) } }
  }

  /// A sign-up given up without an answer: `how` it went, and the way to the hub before.
  private static func signUp(_ how: String) {
    trail.note("gave up, \(how)")
    var episode = OfflineEpisode(since: Date())
    (episode.opened, episode.network, episode.trail) = (opened, Reconnect.network, trail.entries)
    // Without any network nothing is wrong.
    guard !episode.noNetwork else { return }
    report(episode, kind: how, running: trail.running, domain: "SignUp",
      code: String(how.prefix { $0 != ":" }), place: "Onboarding")
  }

  /// Into the diagnostics queue (sent as the person's Send Crashes choice says), at most 3 a day.
  private static func report(
    _ episode: OfflineEpisode, kind: String, running: [OfflineTrail.Entry], domain: String = "StuckOffline",
    code: String? = nil, place: String = "Availability"
  ) {
    let defaults = UserDefaults.standard
    var sent = (defaults.array(forKey: sentKey) as? [Double] ?? []).map { Date(timeIntervalSince1970: $0) }
    let now = Date()
    guard OfflineReportLimit.allow(&sent, now: now) else { return }
    defaults.set(sent.map(\.timeIntervalSince1970), forKey: sentKey)
    var payload = [
      "uuid": UUID().uuidString, "domain": domain, "code": code ?? kind, "place": place,
      "app": AppUpdate.header, "os": ProcessInfo.processInfo.operatingSystemVersionString, "model": Diagnostics.model,
      "details": episode.details(kind: kind, now: now, running: running),
    ]
    if episode.noNetwork { payload["severity"] = "expected" }
    guard let json = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]) else { return }
    Diagnostics.append(String(decoding: json, as: UTF8.self), kind: "error",
      epoch: defaults.string(forKey: "diagnostics.generation"))
    Diagnostics.flush()
  }
}
