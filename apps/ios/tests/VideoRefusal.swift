import Foundation

func check(_ ok: Bool, _ what: String, line: Int = #line) {
  guard ok else { print("FAILED line \(line): \(what)"); exit(1) }
}

// A video that cannot be opened says so; "too long" only for one longer than a Yo's.
check(VideoRefusal.unreadable.text == "Can’t Open Video", "unreadable: \(VideoRefusal.unreadable.text)")
check(VideoRefusal.tooLong.text == "Video too long · max 10 s", "too long: \(VideoRefusal.tooLong.text)")
// Before anything is made of it (YoShare, whose "Will Send When Yo Opens" would come to nothing): no length or no
// picture in it, whatever its length says. One that only could not be made there is none of these.
check(VideoRefusal.of(seconds: nil, pictures: 1) == .unreadable, "no readable length")
check(VideoRefusal.of(seconds: 0, pictures: 1) == .unreadable && VideoRefusal.of(seconds: .nan, pictures: 1) == .unreadable, "no length")
check(VideoRefusal.of(seconds: 5, pictures: 0) == .unreadable, "sound alone")
check(VideoRefusal.of(seconds: 60, pictures: 0) == .unreadable, "long sound alone")
check(VideoRefusal.of(seconds: 5, pictures: 1) == nil && VideoRefusal.of(seconds: 60, pictures: 1) == nil, "a video")
print("video refusal: ok")
