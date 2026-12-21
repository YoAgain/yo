// When the viewer (HeldMedia) takes the audio from other apps. No imports: tests/viewer-audio.sh.

enum ViewerAudio {
  /// Only for a video that is heard: a photo, a video without a sound track and a muted one leave music playing.
  static func takes(video: Bool, soundTrack: Bool, muted: Bool) -> Bool { video && soundTrack && !muted }

  /// Whether the app is away: from the background on until it is in front again. `inactive` alone (Control Center, a
  /// call's banner) changes nothing.
  static func away(_ before: Bool, active: Bool, background: Bool) -> Bool { background || (before && !active) }
}
