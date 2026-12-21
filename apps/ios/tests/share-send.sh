#!/usr/bin/env bash
# The share sheet's items (YoShare/ShareSend.swift) on Linux: two photos to a friend whose key changed, the core queuing
# the first and refusing the second; each ends in one place, nothing is dropped, nothing goes twice.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
swiftc -module-cache-path "$tmp/modules" -swift-version 6 -emit-library -emit-module -module-name YoCore "$here/WaitsCore.swift" -o "$tmp/libYoCore.so"
cat > "$tmp/main.swift" <<'SWIFT'
import YoCore

func check(_ ok: Bool, _ what: String, line: Int = #line) { if !ok { fatalError("line \(line): \(what)") } }

/// Where each item is after the share: `uploading` and `sending` say what the core does with it.
@MainActor func share(
  _ items: [String], open: Bool = true, uploading: (String) throws -> Void = { _ in }, sending: (String) throws -> Bool
) -> (outcome: ShareOutcome, sent: [String], app: [String]) {
  var (sent, app): ([String], [String]) = ([], [])
  let outcome = ShareSend.run(
    items, open: open, stopped: { false },
    upload: { item -> String? in if item.hasPrefix("raw") { return nil }; try uploading(item); return item },
    yo: { item, _ in let went = try sending(item); sent.append(item); return went },
    later: { app.append($0); return true }, failed: { _ in })
  return (outcome, sent, app)
}

// The first is in the core's outbox: not the app's too. The second never was: it is the app's, with the rest.
var changed = share(["1", "2", "3"]) { throw $0 == "1" ? YoError.Held : YoError.Unconfirmed }
check(changed.app == ["2", "3"] && changed.sent.isEmpty, "handed on: \(changed.app)")
check(changed.outcome == ShareOutcome(sent: 0, queued: 3, failed: 0, waits: "confirmNewKey"), "\(changed.outcome)")

// Their app too old: each is in the outbox. Said by the upload already: nothing is in it, so it is the app's.
let old = share(["1", "2"]) { _ in throw YoError.Outdated }
check(old.app.isEmpty && old.outcome == ShareOutcome(queued: 2, waits: "needsUpdate"), "\(old)")
let early = share(["1", "2"], uploading: { _ in throw YoError.Outdated }) { _ in true }
check(early.app == ["1", "2"] && early.sent.isEmpty && early.outcome.waits == "needsUpdate", "\(early)")

// As before: sent; waiting by itself; not now; only the app can make it; refused; no state at all.
check(share(["1", "2"]) { $0 == "1" }.outcome == ShareOutcome(sent: 1, queued: 1), "sent, and past the hub's bucket")
let offline = share(["1", "2"]) { _ in throw YoError.Network }
check(offline.app == ["1", "2"] && offline.outcome == ShareOutcome(queued: 2), "\(offline)")
let raw = share(["raw", "2"]) { _ in true }
check(raw.app == ["raw"] && raw.sent == ["2"], "\(raw)")
check(share(["1", "2"]) { _ in throw YoError.Blocked }.outcome == ShareOutcome(failed: 2), "refused")
check(share(["1"], open: false) { _ in true }.app == ["1"], "locked: the app's")
print("share-send: ok")
SWIFT
swiftc -module-cache-path "$tmp/modules" -swift-version 6 -I "$tmp" -L "$tmp" -lYoCore \
  "$here/../YoApp/Sources/YoApp/Shared/Waits.swift" "$here/../YoApp/Sources/Extensions/YoShare/ShareSend.swift" \
  "$tmp/main.swift" -o "$tmp/check"
LD_LIBRARY_PATH="$tmp${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" "$tmp/check"
