#!/usr/bin/env bash
# The waits between tries (Backoff.swift), on Linux: an upload's grow to half an hour and end at its last try; the
# inbox's after 429s grow to a minute.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cat > "$tmp/main.swift" <<'SWIFT'
func check(_ ok: Bool, _ what: String) { if !ok { fatalError(what) } }
check(Backoff.upload(tries: 1) == 30 && Backoff.upload(tries: 2) == 60 && Backoff.upload(tries: 3) == 120, "doubling")
check(Backoff.upload(tries: 7) == 1800, "half an hour at most")
check(Backoff.upload(tries: Backoff.uploadTries) == nil, "then a tap")
let waited = (1..<Backoff.uploadTries).compactMap { Backoff.upload(tries: $0) }.reduce(0, +)
check((1...3).map(Backoff.offline) == [5, 10, 20] && Backoff.offline(tries: 7) == 320 && Backoff.offline(tries: 99) == 320,
  "without a network: soon again, five minutes at most")
check(waited > 3600 && waited < 3 * 3600, "an hour or two of tries, never 50 in a row")
check(Backoff.limited(1) == 5 && Backoff.limited(2) == 10 && Backoff.limited(5) == 60 && Backoff.limited(50) == 60, "429s")
check([0, 1_500, 5_000, 30_500, 60_000, 24 * 3_600_000, .max].map(Backoff.parked) == [2, 2, 5, 30.5, 60, 60, 60],
  "new senders the hub does not name yet: as the core says, 2 s to a minute, never growing")
let first = (0..<200).map { _ in Backoff.inbox(again: false) }, later = (0..<200).map { _ in Backoff.inbox(again: true) }
check(first.allSatisfy { (0.8...1.2).contains($0) } && later.allSatisfy { (4.0...6.0).contains($0) }, "1 s, then 4 to 6 s")
check(later.max()! - later.min()! > 1, "not all phones at once")
check(Backoff.inbox(again: true, network: false) == 60, "no network: its coming ends the wait")
var tries = 0
for _ in 0..<50 { tries = Backoff.limitedTries(tries) }
check(Backoff.upload(tries: tries) == 1800, "the hub's limit never makes an upload wait for a tap")
check(Backoff.upload(tries: Backoff.limitedTries(0)) == 30, "30 s after the first 429")
print("Backoff: uploads to half an hour and a tap after the last try, the inbox after 429s to a minute, as the core says for new senders passed")
SWIFT
swiftc -module-cache-path "$tmp/modules" -swift-version 6 "$here/../YoApp/Sources/YoApp/Shared/Backoff.swift" "$tmp/main.swift" -o "$tmp/check"
"$tmp/check"
