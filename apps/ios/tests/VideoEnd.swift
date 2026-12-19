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
// AVFoundation's "unknown" (-11800) names its cause only in the error beneath it: reported with it, by domain and
// code (never a description). Any other error keeps its own code alone.
let beneath = NSError(domain: "NSOSStatusErrorDomain", code: -16800)
check(Recorded.reportCode(NSError(domain: "AVFoundationErrorDomain", code: -11800,
  userInfo: [NSUnderlyingErrorKey: beneath, NSLocalizedDescriptionKey: "private"])) == "-11800/NSOSStatusErrorDomain -16800",
  "unknown with its cause")
check(Recorded.reportCode(NSError(domain: "AVFoundationErrorDomain", code: -11800)) == "-11800", "unknown alone")
check(Recorded.reportCode(NSError(domain: "AVFoundationErrorDomain", code: -11830,
  userInfo: [NSUnderlyingErrorKey: beneath])) == "-11830", "another code keeps its own")
check(Recorded.reportCode(NSError(domain: "AVFoundationErrorDomain", code: -11800,
  userInfo: [NSUnderlyingErrorKey: NSError(domain: "bad|domain\nx", code: 1)])) == "-11800/bad domain x 1", "a clean domain")
print("video end: ok")
