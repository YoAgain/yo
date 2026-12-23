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
// Handed to the app as shared: over the limit it asks, unless the part was chosen; never "fine" where it does not open.
@MainActor func original(_ seconds: Double?, pictures: Int = 1, cut: Bool = false) -> VideoRefusal.Original {
  VideoRefusal.original(seconds: seconds, pictures: pictures, limit: 10, cut: cut)
}
check(original(10) == .goes && original(10.02, cut: true) == .goes, "within the limit, or chosen")
check(original(10.02) == .asks && original(60) == .asks, "nobody chose")
check(original(nil, cut: true) == .refused(.unreadable), "no length")
check(original(60, pictures: 0) == .refused(.unreadable), "no picture")
print("video refusal: ok")
