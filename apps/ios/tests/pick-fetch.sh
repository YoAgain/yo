#!/usr/bin/env bash
# What is picked in Photos on its way here (PickFetch.swift) on Linux: how far it is, that nothing moves any more, given
# up at once though the source never answers, no file left behind; the camera's words for it; what did not go is told
# by the next start.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cat > "$tmp/main.swift" <<'SWIFT'
import Foundation

func check(_ ok: Bool, _ what: String) {
  guard ok else { print("FAIL: \(what)"); exit(1) }
}

final class Heard: @unchecked Sendable {
  private let lock = NSLock()
  private var all: [PickProgress] = []
  func add(_ one: PickProgress) { lock.withLock { all.append(one) } }
  var words: [PickProgress] { lock.withLock { all } }
}

final class Held: @unchecked Sendable {
  private let lock = NSLock()
  private var kept: (@Sendable (URL?) -> Void)?
  let progress = Progress(totalUnitCount: 100)
  func start(_ done: @escaping @Sendable (URL?) -> Void) -> Progress {
    lock.withLock { kept = done }
    return progress
  }
  func answer(_ url: URL?) { lock.withLock { kept }?(url) }
}

let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: dir) }
@Sendable func file(_ name: String) -> URL {
  let url = dir.appendingPathComponent(name)
  try? Data("yo".utf8).write(to: url)
  return url
}
func there(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

// Here at once, answered before it is waited for.
let quick = try await PickFetch.file { done in done(file("quick")); return Progress(totalUnitCount: 1) }
check(there(quick), "a file that is here comes at once")

// None to be had.
do {
  _ = try await PickFetch.file { done in done(nil); return Progress(totalUnitCount: 1) }
  check(false, "nothing delivered is an error")
} catch { check(error is PickFetch.NotDelivered, "it says so: \(error)") }

// How far it is, quiet while nothing moves, on again when it does, then the file.
let slow = Held(), heard = Heard()
let coming = Task { try await PickFetch.file(quiet: 0.3, every: 0.02, report: heard.add, slow.start) }
try await Task.sleep(for: .milliseconds(100))
slow.progress.completedUnitCount = 40
try await Task.sleep(for: .milliseconds(600))
slow.progress.completedUnitCount = 70
try await Task.sleep(for: .milliseconds(100))
slow.answer(file("slow"))
check(there(try await coming.value), "a slow one comes too")
check(heard.words == [.loading(nil), .loading(0.4), .quiet(0.4), .loading(0.7)], "what it said: \(heard.words)")

// Never an answer: given up at once when it is no longer wanted, the source told; a file that comes later is removed.
let stuck = Held()
let hanging = Task { try await PickFetch.file(every: 0.02, stuck.start) }
try await Task.sleep(for: .milliseconds(100))
let began = ContinuousClock.now
hanging.cancel()
let end = await hanging.result
check(began.duration(to: .now) < .seconds(1), "no longer wanted, it ends at once")
if case .failure(let error) = end { check(error is CancellationError, "as cancelled: \(error)") } else { check(false, "no file") }
check(stuck.progress.isCancelled, "Photos is told")
let late = file("late")
stuck.answer(late)
check(!there(late), "a late file is removed")

// Never an answer, with a limit.
let limited = Held()
do {
  _ = try await PickFetch.file(every: 0.02, limit: 0.2, limited.start)
  check(false, "the limit ends it")
} catch { check(error is PickFetch.NotDelivered && limited.progress.isCancelled, "the limit: \(error)") }

// The words.
func said(_ picks: (PickWords.One, Bool)...) -> PickWords.Said? { PickWords.of(picks.map { (one: $0.0, video: $0.1) }) }
check(said((.here, false)) == nil, "all here: nothing")
check(said((.coming(.loading(nil), long: false), false)) == nil, "only a moment: nothing")
check(said((.coming(.loading(nil), long: true), false))?.text == "Loading from Photos…", "no number")
check(said((.coming(.loading(0.409), long: true), true), (.here, false))?.text == "Loading from Photos… 40%", "one")
check(said((.coming(.loading(0.2), long: true), true), (.coming(.loading(0.6), long: false), true))?.text
  == "Loading 2 from Photos… 40%", "two")
check(said((.coming(.loading(0.2), long: true), true), (.coming(.loading(nil), long: true), true))?.text
  == "Loading 2 from Photos…", "one of them without a number")
check(said((.coming(.quiet(0.2), long: true), true), (.here, true)) == .init(text: PickWords.stillLoading, mark: .ring(0.2), again: true), "quiet")
check(said((.failed, false), (.coming(.quiet(nil), long: true), true))
  == .init(text: "Couldn’t Load 1 Photo · Try Again", mark: .warning, again: true), "failed")
check(said((.coming(.loading(0.25), long: true), true), (.coming(.loading(0.75), long: true), true))?.mark == .ring(0.5),
  "the ring as the number")
check(said((.coming(.loading(0.2), long: true), true), (.coming(.loading(nil), long: true), true))?.mark == .ring(nil),
  "without a number it turns")
check(PickWords.notLoaded(videos: [true, true]) == "Couldn’t Load 2 Videos", "videos")
check(PickWords.unsent(videos: [false]) == "1 photo couldn’t be sent", "unsent")
check(PickWords.unsent(videos: [false, true]) == "2 items couldn’t be sent", "both kinds")

// What a start of Yo left behind.
let notes = PickNotes(dir: dir.appendingPathComponent("notes"))
check(notes.take().isEmpty, "nothing yet")
let (went, lost) = (UUID(), UUID())
notes.add(went, video: true)
notes.add(lost, video: false)
notes.done(went)
check(notes.take() == [false], "only what did not go")
check(notes.take().isEmpty, "told once")
print("Picked in Photos: progress, quiet, given up at once, nothing left behind, told later passed")
SWIFT
swiftc -module-cache-path "$tmp/modules" -swift-version 6 "$here/../YoApp/Sources/YoApp/Shared/PickFetch.swift" \
  "$tmp/main.swift" -o "$tmp/check"
"$tmp/check"
