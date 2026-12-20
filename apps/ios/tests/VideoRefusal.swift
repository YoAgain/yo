import Foundation

func check(_ ok: Bool, _ what: String, line: Int = #line) {
  guard ok else { print("FAILED line \(line): \(what)"); exit(1) }
}

// A video that cannot be opened says so; "too long" only for one longer than a Yo's.
check(VideoRefusal.unreadable.text == "Can’t Open Video", "unreadable: \(VideoRefusal.unreadable.text)")
check(VideoRefusal.tooLong.text == "Video too long · max 10 s", "too long: \(VideoRefusal.tooLong.text)")
print("video refusal: ok")
