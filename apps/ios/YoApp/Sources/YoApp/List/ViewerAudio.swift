// When the viewer (HeldMedia) takes the audio from other apps. No imports: tests/viewer-audio.sh.

enum ViewerAudio {
  /// Only for a video that is heard: a photo, a video without a sound track and a muted one leave music playing.
  static func takes(video: Bool, soundTrack: Bool, muted: Bool) -> Bool { video && soundTrack && !muted }
}
