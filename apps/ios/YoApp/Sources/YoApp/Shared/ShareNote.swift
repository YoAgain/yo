// A photo or video shared to a friend, in the App Group from before its first try: the share extension sends it
// itself, and what iOS cut off, or the hub could not take, the app sends. Never lost, whenever the extension ends, and
// never sent by both: each takes it by a rename, which only one of them can win.
import Foundation
import YoCore

/// Where it stands is the end of its note's name; the media lies beside it, `<id>.jpg` or `<id>.mp4`:
///
///     <id>.json         whoever comes first
///     <id>.json.going   the extension queues it in the core's outbox, the turn on the state held: over in
///                       milliseconds, or once the hub answered where it cannot go in steps (`sendOnce`)
///                       or it still makes the media, which lies there as it was shared: over in `goingMost` too, or
///                       the app makes it
///     <id>.json.app     the app's, until its own outbox has it (by the same id)
///     none              in the core's outbox, sent, or refused for good
final class ShareNote: OneSend, @unchecked Sendable {
  /// Longer than any turn lasts: the extension ended in it, almost surely before the outbox had it.
  static let goingMost: TimeInterval = 60

  private let note: URL
  private let media: URL
  /// False: no room on the disk. It is sent all the same, and nothing is left if that fails.
  let kept: Bool
  private let lock = NSLock()
  private var value = false

  init(note: URL, media: URL, kept: Bool = true) { (self.note, self.media, self.kept) = (note, media, kept) }

  private var going: URL { note.appendingPathExtension("going") }

  /// The core's outbox has it, whatever its send then said.
  var isQueued: Bool { lock.withLock { value } }

  func take() -> Bool {
    guard kept else { return true }
    // The time of the step, for `claim`.
    try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: note.path)
    return rename(note.path, going.path) == 0
  }

  /// Tapped, and the extension only now makes it small: `media` lies there as it was shared, `text` says so, and both are
  /// the extension's. Should it end, for whatever reason, the app has all it needs after `goingMost`.
  static func early(note: URL, media: URL, text: Data, options: Data.WritingOptions = .atomic) throws -> ShareNote {
    let early = ShareNote(note: note, media: media)
    try text.write(to: early.going, options: options)
    return early
  }

  /// It is made (`media`, and `text` as its note says it now), or stays as it was shared (nil): from here on it is as any
  /// other. The media first: ended in between, the app makes a small one small again.
  func made(_ media: Data?, text: Data?, options: Data.WritingOptions = .atomic) {
    // Gone: longer than `goingMost`, and the app has it. Its time new, so the app keeps off for these steps.
    guard (try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: going.path)) != nil else { return }
    if let media, let text, (try? media.write(to: self.media, options: options)) != nil {
      try? text.write(to: going, options: options)
    }
    putBack()
  }

  func putBack() { _ = rename(going.path, note.path) }

  func queued() {
    lock.withLock { value = true }
    drop()
    // Also where the app has the note by now (the step outlasted `goingMost`): it would send it a second time.
    if kept { try? FileManager.default.removeItem(at: media) }
  }

  /// Over: sent, or refused for good. The note first: media without one is nobody's. False: the app has the note, so
  /// the media stays, and the app sends it.
  @discardableResult
  func drop() -> Bool {
    guard kept else { return true }
    var mine = false
    for file in [going, note] where (try? FileManager.default.removeItem(at: file)) != nil { mine = true }
    if mine { try? FileManager.default.removeItem(at: media) }
    return mine
  }

  /// `file` as the app's note, if it is one the app may have now; nil: no note, or the extension is at it.
  static func claim(_ file: URL, now: Date = Date()) -> URL? {
    let mine: URL
    switch file.pathExtension {
    case "app": return file
    case "json": mine = file.appendingPathExtension("app")
    case "going":
      let attributes = try? FileManager.default.attributesOfItem(atPath: file.path)
      guard let at = attributes?[.modificationDate] as? Date, abs(now.timeIntervalSince(at)) > goingMost else {
        return nil
      }
      mine = file.deletingPathExtension().appendingPathExtension("app")
    default: return nil
    }
    return rename(file.path, mine.path) == 0 ? mine : nil
  }
}
