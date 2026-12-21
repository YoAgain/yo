import Foundation

func check(_ ok: Bool, _ what: String, line: Int = #line) {
  guard ok else { print("FAILED line \(line): \(what)"); exit(1) }
}

// A photo makes no sound: music goes on, whatever the viewer's sound button says (#69).
check(!ViewerAudio.takes(video: false, soundTrack: false, muted: false), "photo")
check(!ViewerAudio.takes(video: false, soundTrack: false, muted: true), "photo, muted")
// A video heard takes the audio while it shows.
check(ViewerAudio.takes(video: true, soundTrack: true, muted: false), "video with sound")
// One without a sound track (filmed without the microphone), or muted, has nothing to play over the music.
check(!ViewerAudio.takes(video: true, soundTrack: false, muted: false), "video without a sound track")
check(!ViewerAudio.takes(video: true, soundTrack: true, muted: true), "muted video")
check(!ViewerAudio.takes(video: true, soundTrack: false, muted: true), "muted video without a sound track")
// Away from the background until in front again: its sound is given back, and taken again after. `inactive` alone
// (Control Center, a call's banner) changes nothing, on the way out and back neither.
var away = false
for (active, background, want) in [
  (false, false, false), (true, false, false),
  (false, false, false), (false, true, true), (false, false, true), (true, false, false),
] {
  away = ViewerAudio.away(away, active: active, background: background)
  check(away == want, "active \(active), background \(background)")
}
print("viewer audio: ok")
