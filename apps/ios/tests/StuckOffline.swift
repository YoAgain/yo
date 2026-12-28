import Foundation

final class Clock: @unchecked Sendable {
  var now = Date(timeIntervalSince1970: 1_800_000_000)
}
let clock = Clock()
let trail = OfflineTrail(capacity: 30) { clock.now }

// The last 30 events only, one line each, short.
for i in 1...40 { trail.note("event \(i)") }
precondition(trail.entries.count == 30 && trail.entries.first?.text == "event 11" && trail.entries.last?.text == "event 40")
trail.note("two\nlines " + String(repeating: "x", count: 300))
precondition(!trail.entries.last!.text.contains("\n") && trail.entries.last!.text.count == 120, "one short line")

// Routes without ids, user names or queries; the inbox's wait kept.
precondition(OfflineTrail.route("GET", "/v1/inbox?wait=25") == "GET v1/inbox wait=25")
precondition(OfflineTrail.route("GET", "/v1/inbox?split=1&wait=0") == "GET v1/inbox wait=0")
precondition(OfflineTrail.route("GET", "/v1/inbox?wait=25abc") == "GET v1/inbox wait=25", "the wait's digits only")
precondition(OfflineTrail.route("GET", "/v1/blobs/0a1b2c3d?ticket=secret") == "GET v1/blobs")
precondition(OfflineTrail.route("GET", "/v1/username/alice") == "GET v1/username")
precondition(OfflineTrail.route("POST", "/v1/groups/abcdef/members") == "POST v1/groups")

// A request under way shows until it ends; then one event with its outcome and duration.
let inbox = trail.started("GET v1/inbox wait=0 [signed,ohttp]")
let push = trail.started("PUT v1/push [signed]")
clock.now += 2.5
trail.ended(push, "200")
precondition(trail.entries.last?.text == "PUT v1/push [signed] → 200 2.5 s")
precondition(trail.running.map(\.text) == ["GET v1/inbox wait=0 [signed,ohttp] …"], "the stuck one still under way")
trail.ended(push, "again")  // ended once only
precondition(trail.entries.last?.text == "PUT v1/push [signed] → 200 2.5 s")

// An episode: saved past 15 s on screen (each tick while it stays), reported once past 30 s.
var episode = OfflineEpisode(since: clock.now)
precondition(episode.tick(5) == [] && episode.tick(5) == [])
precondition(episode.tick(5) == [.save] && episode.worthReportingAfterRelaunch)
precondition(episode.tick(5) == [.save] && episode.tick(5) == [.save])
precondition(episode.tick(5) == [.save, .report], "past 30 s: reported")
precondition(episode.tick(5) == [.save], "once per episode")
precondition(!OfflineEpisode(since: clock.now, shown: 14).worthReportingAfterRelaunch, "a short one is not worth it")
var suspended = OfflineEpisode(since: clock.now)
precondition(suspended.tick(3600) == [] && suspended.shown == OfflineEpisode.tickMost, "a suspension counts no more")

// Saved and found again at the next launch as it was.
episode.opened = "notification tap"
episode.network = "cellular"
episode.trail = trail.entries
episode.running = trail.running
let saved = try JSONEncoder().encode(episode)
let found = try JSONDecoder().decode(OfflineEpisode.self, from: saved)
precondition(found == episode && found.running.map(\.text) == ["GET v1/inbox wait=0 [signed,ohttp] …"],
  "the stuck request saved for the relaunch's report")

// The report's text: the facts first, then the trail with each event's age, then what is still under way.
clock.now += 10
precondition(!episode.noNetwork, "a network, and no answer: a problem")
var plane = episode
plane.network = "none"
precondition(plane.noNetwork, "the phone has no network: Offline is right, no problem of Yo's")
let text = episode.details(kind: "relaunched", now: clock.now, running: trail.running)
let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
precondition(lines[0].hasPrefix("relaunched: Offline 35 s on screen since 2027-01-15T08:00:02Z"), String(lines[0]))
precondition(lines[0].contains("opened: notification tap") && lines[0].contains("network: cellular"))
precondition(lines.count == 1 + 30 + 2, "every event and the one under way")
precondition(lines[30].hasSuffix("s PUT v1/push [signed] → 200 2.5 s") && lines[30].contains("-10.0 s"), String(lines[30]))
precondition(lines[31] == "under way:" && lines[32].contains("-12.5 s GET v1/inbox wait=0"), String(lines[32]))

// At most three a day.
var sent: [Date] = []
let day = clock.now
precondition(OfflineReportLimit.allow(&sent, now: day) && OfflineReportLimit.allow(&sent, now: day + 60))
precondition(OfflineReportLimit.allow(&sent, now: day + 120) && !OfflineReportLimit.allow(&sent, now: day + 180))
precondition(sent.count == 3)
precondition(OfflineReportLimit.allow(&sent, now: day + 86_401), "a day later again")
precondition(sent.count == 3, "only the last day kept")
print("stuck-offline: ok")
