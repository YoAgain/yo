#!/usr/bin/env bash
# The share sheet's items (YoShare/ShareSend.swift) and their notes for the app (Shared/ShareNote.swift) on Linux: two
# photos to a friend whose key changed, the core queuing the first and refusing the second, the sheet closed and the app
# coming at any moment; each ends in one place, nothing is dropped, nothing goes twice.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
swiftc -module-cache-path "$tmp/modules" -swift-version 6 -emit-library -emit-module -module-name YoCore "$here/WaitsCore.swift" -o "$tmp/libYoCore.so"
cat > "$tmp/main.swift" <<'SWIFT'
import Foundation
import YoCore

func check(_ ok: Bool, _ what: String, line: Int = #line) { if !ok { fatalError("line \(line): \(what)") } }

let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

/// What the app takes from the group now, as ShareInbox.waiting.
func appTakes(at now: Date = Date()) -> [String] {
  let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
  return files.compactMap { ShareNote.claim($0, now: now) }.map { String($0.lastPathComponent.prefix { $0 != "." }) }.sorted()
}

func keep(_ items: [String], kept: Bool = true) -> [(item: String, note: ShareNote)] {
  try? FileManager.default.removeItem(at: dir)
  try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
  return items.map { item in
    let (note, media) = (dir.appendingPathComponent("\(item).json"), dir.appendingPathComponent("\(item).jpg"))
    if kept { for file in [note, media] { try! Data([1]).write(to: file) } }
    return (item, ShareNote(note: note, media: media, kept: kept))
  }
}

/// Where each item is after the share: `uploading` and `sending` say what the core does with it. `queues`: its outbox has
/// it before that answer.
@MainActor func share(
  _ items: [String], open: Bool = true, kept: Bool = true, stopped: () -> Bool = { false },
  uploading: (String) throws -> Void = { _ in }, queues: (String) -> Bool = { _ in true },
  sending: (String) throws -> Bool
) -> (outcome: ShareOutcome, sent: [String], app: [String]) {
  var sent: [String] = []
  let outcome = ShareSend.run(
    keep(items, kept: kept), open: open, stopped: stopped,
    send: { item, note in
      if item.hasPrefix("raw") { return .left }
      try uploading(item)
      // The core's `send_once`.
      guard note.take() else { return .waits }
      if queues(item) {
        note.queued()
        sent.append(item)
      } else {
        note.putBack()
      }
      return try sending(item) ? .sent : .waits
    }, failed: { _ in })
  let app = appTakes()
  // Nothing lies about for what is over.
  let left = Set(((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).map { String($0.prefix { $0 != "." }) })
  check(left == Set(app), "left: \(left), the app's: \(app)")
  return (outcome, sent, app)
}

// The first is in the core's outbox: not the app's too. The second never was: it is the app's, with the rest.
let changed = share(["1", "2", "3"], queues: { $0 == "1" }) { throw $0 == "1" ? YoError.Held : YoError.Unconfirmed }
check(changed.app == ["2", "3"] && changed.sent == ["1"], "handed on: \(changed)")
check(changed.outcome == ShareOutcome(sent: 0, queued: 3, failed: 0, waits: "confirmNewKey"), "\(changed.outcome)")

// Their app too old: each is in the outbox. Said by the upload already: nothing is in it, so it is the app's.
let old = share(["1", "2"]) { _ in throw YoError.Outdated }
check(old.app.isEmpty && old.outcome == ShareOutcome(queued: 2, waits: "needsUpdate"), "\(old)")
let early = share(["1", "2"], uploading: { _ in throw YoError.Outdated }) { _ in true }
check(early.app == ["1", "2"] && early.sent.isEmpty && early.outcome.waits == "needsUpdate", "\(early)")

// Sent; waiting by itself; not now; only the app can make it; refused; no state at all; no room for a note.
check(share(["1", "2"]) { $0 == "1" }.outcome == ShareOutcome(sent: 1, queued: 1), "sent, and past the hub's bucket")
let offline = share(["1", "2"], uploading: { _ in throw YoError.Network }) { _ in true }
check(offline.app == ["1", "2"] && offline.outcome == ShareOutcome(queued: 2), "\(offline)")
let raw = share(["raw", "2"]) { _ in true }
check(raw.app == ["raw"] && raw.sent == ["2"], "\(raw)")
let refused = share(["1", "2"], queues: { _ in false }) { _ in throw YoError.Blocked }
check(refused.outcome == ShareOutcome(failed: 2) && refused.app.isEmpty, "\(refused)")
check(share(["1"], open: false) { _ in true }.app == ["1"], "locked: the app's")
check(share(["1"], kept: false) { _ in true }.outcome == ShareOutcome(sent: 1), "sent without a note")
check(share(["1"], open: false, kept: false) { _ in true }.outcome == ShareOutcome(failed: 1), "nowhere: said")

// Done or a swipe before the first, in its upload (the turn taken back fails it), between two, and with the first cut off
// once the outbox had it: the app gets the rest, and only that.
let before = share(["1", "2"], stopped: { true }) { _ in true }
check(before.app == ["1", "2"] && before.sent.isEmpty && before.outcome == ShareOutcome(queued: 2), "\(before)")
var closed = false
let cut = share(["1", "2"], stopped: { closed }, uploading: { _ in closed = true; throw YoError.Network }) { _ in true }
check(cut.app == ["1", "2"] && cut.sent.isEmpty && cut.outcome == ShareOutcome(queued: 2), "\(cut)")
closed = false
let between = share(["1", "2", "3"], stopped: { closed }) { _ in closed = true; return true }
check(between.sent == ["1"] && between.app == ["2", "3"] && between.outcome == ShareOutcome(sent: 1, queued: 2), "\(between)")
closed = false
let late = share(["1", "2"], stopped: { closed }) { _ in closed = true; throw YoError.Network }
check(late.sent == ["1"] && late.app == ["2"] && late.outcome == ShareOutcome(queued: 2), "\(late)")

// The app opened in the first's upload: both are the app's, the extension sends neither.
var app: [String] = []
let opened = share(["1", "2"], uploading: { _ in app += appTakes() }) { _ in true }
check(Set(app) == ["1", "2"] && opened.sent.isEmpty && opened.outcome == ShareOutcome(queued: 2), "\(app) \(opened)")

// The extension ended at any point: before its step the app has it at once; in it, only after a minute; after it, never.
var (_, note) = keep(["1"])[0]
check(note.take() && appTakes().isEmpty, "both at it")
check(appTakes(at: Date() + 61) == ["1"] && !note.take(), "ended in its step")
(_, note) = keep(["1"])[0]
check(note.take(), "taken")
note.putBack()
check(appTakes() == ["1"] && appTakes() == ["1"], "put back; the app's again after it ended")
(_, note) = keep(["1"])[0]
check(note.take(), "taken")
note.queued()
check(appTakes(at: Date() + 61).isEmpty && note.isQueued, "in the outbox")

// The app has the note, then the hub refuses it for good here: the media is the app's, which sends it.
let mediaThere = { FileManager.default.fileExists(atPath: dir.appendingPathComponent("1.jpg").path) }
(_, note) = keep(["1"])[0]
check(appTakes() == ["1"], "the app's")
note.drop()
check(mediaThere() && appTakes() == ["1"], "the media of a note the app has")
(_, note) = keep(["1"])[0]
check(note.take(), "taken")
note.drop()
check(!mediaThere() && appTakes().isEmpty, "its own, in its step")
var had: [String] = []
let both = share(["1"], uploading: { _ in had = appTakes(); throw YoError.Blocked }) { _ in true }
check(had == ["1"] && both.app == ["1"] && both.outcome == ShareOutcome(queued: 1), "refused here, the app's: \(both)")
// Its step outlasted the minute and the app has the note, but the core's outbox has the photo: not sent twice.
(_, note) = keep(["1"])[0]
check(note.take() && appTakes(at: Date() + 61) == ["1"], "the app's after a minute")
note.queued()
check(!mediaThere(), "in the outbox: nothing left for the app to send")

// Tapped while the extension still makes it small: it lies there as it was shared, the extension's. Ended there without a
// word, the app has it after a minute. Made: small, with its new note, and as any other.
let text = { (try? String(contentsOf: dir.appendingPathComponent($0), encoding: .utf8)) ?? "none" }
func original() -> ShareNote {
  _ = keep([])
  let (note, media) = (dir.appendingPathComponent("1.json"), dir.appendingPathComponent("1.jpg"))
  try! Data("large".utf8).write(to: media)
  return try! ShareNote.early(note: note, media: media, text: Data("as shared".utf8))
}
note = original()
check(appTakes().isEmpty && !note.take(), "being made: neither the app's nor to be sent")
check(appTakes(at: Date() + 61) == ["1"] && text("1.json.app") == "as shared" && text("1.jpg") == "large", "ended: the app makes it")
note.made(Data("small".utf8), text: Data("made".utf8))
check(text("1.jpg") == "large" && text("1.json.app") == "as shared" && !note.take(), "too late: the app's, and only the app's")
note = original()
note.made(Data("small".utf8), text: Data("made".utf8))
check(text("1.jpg") == "small" && text("1.json") == "made" && note.take(), "made: the extension sends it")
note.queued()
check(!mediaThere() && appTakes(at: Date() + 61).isEmpty, "and nothing is left")
note = original()
note.made(nil, text: nil)
check(appTakes() == ["1"] && text("1.json.app") == "as shared", "not made: the app's at once")
note = original()
note.drop()
check(!mediaThere() && appTakes(at: Date() + 61).isEmpty, "given up")
try? FileManager.default.removeItem(at: dir)
print("share-send: ok")
SWIFT
swiftc -module-cache-path "$tmp/modules" -swift-version 6 -I "$tmp" -L "$tmp" -lYoCore \
  "$here/../YoApp/Sources/YoApp/Shared/Waits.swift" "$here/../YoApp/Sources/Extensions/YoShare/ShareSend.swift" \
  "$here/../YoApp/Sources/YoApp/Shared/ShareNote.swift" \
  "$tmp/main.swift" -o "$tmp/check"
LD_LIBRARY_PATH="$tmp${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" "$tmp/check"
