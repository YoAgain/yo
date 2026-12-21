import Foundation

func check(_ ok: Bool, _ what: String, line: Int = #line) {
  guard ok else { print("FAILED line \(line): \(what)"); exit(1) }
}

let file = URL(fileURLWithPath: "/tmp/v.mov")
let key = "AVErrorRecordingSuccessfullyFinishedKey"
func error(_ domain: String, _ code: Int, finished: Bool? = nil) -> NSError {
  NSError(domain: domain, code: code, userInfo: finished.map { [key: $0] } ?? [:])
}

// A video recorded: its file.
check(Recorded.of(file, error: nil, finishedKey: key) == .file(file), "no error")
// At the longest length AVFoundation says so with an error, but the file is whole.
check(Recorded.of(file, error: error("AVFoundationErrorDomain", -11810, finished: true), finishedKey: key) == .file(file),
  "the length limit")
// Held too briefly, or cut off before the first frame (AVError.noDataCaptured): nothing to send, nothing failed.
check(Recorded.of(file, error: error("AVFoundationErrorDomain", -11805), finishedKey: key) == .empty, "no data")
check(Recorded.of(file, error: error("AVFoundationErrorDomain", -11805, finished: false), finishedKey: key) == .empty,
  "no data, said unfinished")
// Anything else: a failed video, reported.
check(Recorded.of(file, error: error("AVFoundationErrorDomain", -11800, finished: false), finishedKey: key) == .failed,
  "unknown failure")
check(Recorded.of(file, error: error("AVFoundationErrorDomain", -11807), finishedKey: key) == .failed, "disk full")
check(Recorded.of(file, error: error("NSOSStatusErrorDomain", -11805), finishedKey: key) == .failed, "other domain")
check(Recorded.of(file, error: error("AVFoundationErrorDomain", -11805, finished: true), finishedKey: key) == .file(file),
  "whole after all")
// Only a failure is a problem to report; no data is counted as expected.
check(!Recorded.empty.reported && Recorded.failed.reported && !Recorded.file(file).reported, "reported")
// A photo asked for as the camera stopped (AVError.sessionNotRunning: the app left, a call, the camera closed):
// counted as expected, the photo told as not sent; any other failure of a photo is reported.
check(Recorded.photoExpected(error("AVFoundationErrorDomain", -11803)), "session not running")
check(!Recorded.photoExpected(error("AVFoundationErrorDomain", -11800)), "unknown failure")
check(!Recorded.photoExpected(error("AVFoundationErrorDomain", -11830)), "too many in flight")
check(!Recorded.photoExpected(error("NSOSStatusErrorDomain", -11803)), "other domain")
// A video with no data beside a photo in one stack: only the photo went, and only it shows as sent.
struct Item: Identifiable, Equatable { let id: Int; var thumbnail = "" }
let batch = [Item(id: 1, thumbnail: "photo, come late"), Item(id: 2, thumbnail: "empty video"), Item(id: 3)]
check(Recorded.sent(batch, went: [Item(id: 1), Item(id: 3)]) == [batch[0], batch[2]], "only what went")
check(Recorded.sent(batch, went: []).isEmpty, "nothing went")
print("video end: ok")
