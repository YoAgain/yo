// The app's side of sharing (ShareBridge): publishes the list to the extensions and sends what the share
// extension could not send itself through the media outbox. A video over the limit whose part was not chosen there is
// asked for here first (`trims`).
import Foundation
import UIKit
import WidgetKit
import YoCore

@MainActor
enum ShareInbox {
  private static var taking = false
  /// Asked to take while it did: once more after it.
  private static var again = false
  static let trims = ShareTrims()
  /// Bumped at sign-out: a take under way stops.
  private static var generation = 0

  /// Nil when signed out. Written in order on one queue: an older list never lands after a newer one or a sign-out.
  static func publish(_ list: ShareBridge.List?) {
    WatchLink.shared.publish(list)
    CarPlayList.shared.publish(list)
    guard let file = ShareBridge.friendsFile else { return }
    let data = list.flatMap { try? JSONEncoder().encode($0) }
    writing.async {
      if let data {
        Diagnostics.attempt({ try data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]) })
      } else {
        try? FileManager.default.removeItem(at: file)
      }
      // Siri and Shortcuts know friends by name ("Yo Mia").
      YoShortcuts.updateAppShortcutParameters()
      SiriMessages.teachNames(list)
    }
    reloadWidgets()
    FriendSpotlight.update(list)
  }

  /// Coalesced: a run of Yos reorders the list with each.
  private static func reloadWidgets() {
    guard widgetReload == nil else { return }
    widgetReload = Task {
      try? await Task.sleep(for: .seconds(2))
      widgetReload = nil
      WidgetCenter.shared.reloadAllTimelines()
      // A renamed friend: the Yo Back control names them as the list does.
      ControlCenter.shared.reloadControls(ofKind: ShareBridge.yoBackControlKind)
    }
  }

  private static var widgetReload: Task<Void, Never>?

  private static let writing = DispatchQueue(label: "app.justyo.share-list", qos: .utility)

  static func clear() {
    WatchLink.shared.publish(nil)
    generation += 1
    trims.clear()
    FriendSpotlight.wipe()
    guard let container = ShareBridge.container else { return }
    try? FileManager.default.removeItem(at: container.appending(path: "Outbox"))
    let list = container.appending(path: "friends.json")
    writing.async {  // after any list still being written
      try? FileManager.default.removeItem(at: list)
      SiriMessages.teachNames(nil)
    }
  }

  /// The extension's outbox into the media outbox, oldest first; each leaves the group once the outbox has it.
  static func take(outbox: MediaOutbox, accounts: AccountStore) {
    guard !taking else { again = true; return }
    guard let client = accounts.client, let dir = ShareBridge.outbox else { return }
    taking = true
    let generation = generation
    Task {
      defer {
        taking = false
        if again {
          again = false
          take(outbox: outbox, accounts: accounts)
        }
      }
      let shares = await Task.detached(priority: .utility) { waiting(in: dir) }.value
      for (share, note) in shares where !trims.holds(share.id) {
        let media = ShareBridge.media(share, in: dir)
        // An original the extension could not make small is made here.
        let made: Made
        if let ext = share.original {
          made = await original(share, at: media, ext: ext)
        } else {
          made = .data(await Task.detached(priority: .utility) { try? Data(contentsOf: media) }.value)
        }
        // Signed out or switched meanwhile: nothing goes under the new account.
        guard generation == self.generation, client === accounts.client, let owner = accounts.shareOwner else { return }
        // There but not readable now (locked): tried again later.
        if case .unreadable = made { continue }
        if case .data(nil) = made, FileManager.default.fileExists(atPath: media.path) { continue }
        if case .tooLong = made, share.owner == owner {
          // As its note is now: the trimmer may have been answered since they were read.
          if let now = read(note), now.cut != true { trims.add(.init(share: now, note: note, media: media)) }
          continue
        }
        let file: MediaFile? = switch made {
        case .data(let data?):
          MediaFile(kind: share.kind, data: data, width: share.width, height: share.height, durationMs: share.durationMs)
        case .file(let file): file
        default: nil
        }
        if let file, share.owner == owner {
          // The share's id: taken in once even when the app ended before the note was removed.
          guard
            await outbox.send(
              file, to: share.to, from: client, accounts: accounts, id: share.id, at: share.created, share: share.share)
          else { continue }
          Stats.sentYo(to: share.name)
        } else if share.owner == owner, FileManager.default.fileExists(atPath: media.path) {
          // Nothing could be made of it: said, never dropped in silence. In the background (no encoder there, nobody
          // to read it) it is tried again when Yo opens.
          guard UIApplication.shared.applicationState != .background else { continue }
          if case .refused(let why) = made { say(why) } else { say(nil) }
        }
        remove(note, media)
      }
    }
  }

  /// The next of `trims` in the list's trimmer (`show`), called once nothing else is on screen; the trimmer is up
  /// before this first waits. X: the share is given up. Its part chosen: that takes the original's place, and `take`
  /// sends it like any other. Closed by anything else (signed out, the app ended): the note is as it was, asked again
  /// when Yo opens.
  static func choose(outbox: MediaOutbox, accounts: AccountStore, show: (VideoTrim?) -> Void) async {
    guard let ask = trims.next else { return }
    let (note, media) = (ask.note, ask.media)
    let copy = FileManager.default.temporaryDirectory.appending(
      path: "\(UUID().uuidString).\(ask.share.original ?? "mov")")
    guard (try? FileManager.default.copyItem(at: media, to: copy)) != nil else { return trims.end(ask) }
    trims.begin(ask)
    let generation = generation
    var asked: VideoTrim?
    let result = await VideoTrim.run(copy) {
      asked = $0 ?? asked
      trims.trim = $0
      show($0)
    }
    try? FileManager.default.removeItem(at: copy)
    // Signed out meanwhile: `clear` removed it.
    guard generation == self.generation else {
      if case .cut(let cut) = result { try? FileManager.default.removeItem(at: cut) }
      return
    }
    switch result {
    case .cut(let cut):
      let kept = await Task.detached(priority: .userInitiated) { keep(cut, of: ask) }.value
      guard generation == self.generation else { return remove(note, media) }
      trims.end(ask)
      if kept { take(outbox: outbox, accounts: accounts) } else { say(nil) }
    case .failed(.tooLong):  // not saved (no room, or left meanwhile): asked again
      trims.end(ask)
      say(.tooLong)
    case .failed(.unreadable):
      remove(note, media)
      trims.end(ask)
      say(.unreadable)
    case .cancelled:
      if asked?.refused == true { remove(note, media) }
      trims.end(ask)
    }
  }

  /// The chosen part in the original's place, then its note: ended in between, the note still has its length looked at.
  nonisolated private static func keep(_ cut: URL, of ask: ShareTrims.Ask) -> Bool {
    defer { try? FileManager.default.removeItem(at: cut) }
    var share = ask.share
    (share.original, share.cut) = (cut.pathExtension, true)
    let options: Data.WritingOptions = [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
    do {
      try Data(contentsOf: cut, options: .alwaysMapped).write(to: ask.media, options: options)
      try JSONEncoder().encode(share).write(to: ask.note, options: options)
      return true
    } catch {
      Diagnostics.record(error)
      return false
    }
  }

  nonisolated private static func read(_ note: URL) -> ShareBridge.Share? {
    (try? Data(contentsOf: note)).flatMap { try? JSONDecoder().decode(ShareBridge.Share.self, from: $0) }
  }

  private static func remove(_ note: URL, _ media: URL) {
    for file in [note, media] { try? FileManager.default.removeItem(at: file) }
  }

  private static func say(_ why: VideoRefusal?) {
    Problems.shared.say(why?.text ?? productText(text: .notSent, lang: .english))
  }

  /// `tooLong`: its part is to be chosen first.
  private enum Made: Sendable { case data(Data?), file(MediaFile?), unreadable, tooLong, refused(VideoRefusal) }

  /// From a copy: MediaFile.video deletes what it reads.
  nonisolated private static func original(_ share: ShareBridge.Share, at media: URL, ext: String) async -> Made {
    let copy = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).\(ext)")
    guard (try? FileManager.default.copyItem(at: media, to: copy)) != nil else {
      return FileManager.default.fileExists(atPath: media.path) ? .unreadable : .file(nil)
    }
    switch share.kind {
    case .video:
      switch VideoRefusal.original(
        seconds: await MediaFile.length(of: copy), pictures: await MediaFile.pictures(in: copy),
        limit: MediaFile.longestVideo, cut: share.cut == true)
      {
      case .goes: return .file(await MediaFile.video(copy))
      case .asks:
        try? FileManager.default.removeItem(at: copy)
        return .tooLong
      case .refused(let why):
        try? FileManager.default.removeItem(at: copy)
        return .refused(why)
      }
    case .photo:
      defer { try? FileManager.default.removeItem(at: copy) }
      return .file(await Task.detached(priority: .utility) {
        (try? Data(contentsOf: copy, options: .alwaysMapped)).flatMap(MediaFile.photo)
      }.value)
    }
  }

  /// Noted shares, oldest first, each the app's from here on (ShareNote). Media an hour old without a note go; a note
  /// that does not decode is set aside.
  nonisolated private static func waiting(in dir: URL) -> [(share: ShareBridge.Share, note: URL)] {
    let manager = FileManager.default
    let files = (try? manager.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.creationDateKey])) ?? []
    var shares: [(share: ShareBridge.Share, note: URL)] = []
    for file in files {
      guard let note = ShareNote.claim(file), let data = try? Data(contentsOf: note) else { continue }
      if let share = try? JSONDecoder().decode(ShareBridge.Share.self, from: data) {
        shares.append((share, note))
      } else {
        try? manager.moveItem(at: note, to: note.appendingPathExtension("unreadable"))
      }
    }
    // Any note, read or not, protects its media by id prefix ("<id>.json", "<id>.json.app", "<id>.jpg").
    let id = { (file: URL) in String(file.lastPathComponent.prefix { $0 != "." }) }
    let notes = files.filter { $0.lastPathComponent.contains(".json") }
    let noted = Set(notes.map(id))
    for file in files where !file.lastPathComponent.contains(".json") && !noted.contains(id(file)) {
      let created = (try? file.resourceValues(forKeys: [.creationDateKey]))?.creationDate ?? .distantPast
      if Date.now.timeIntervalSince(created) > 3600 { try? manager.removeItem(at: file) }
    }
    return shares.sorted { $0.share.created < $1.share.created }
  }
}

/// Shared videos over the limit whose part nobody chose yet, one at a time for the list's trimmer
/// (`ShareInbox.choose`). In memory only: until the answer the note stays as it is, so whatever ends the app, the next
/// `take` finds it again.
@MainActor @Observable
final class ShareTrims {
  struct Ask: Sendable {
    let share: ShareBridge.Share
    let note: URL
    let media: URL
  }

  private var asks: [Ask] = []
  /// Its trimmer is open, or its answer being written.
  private var open: UUID?
  @ObservationIgnored fileprivate(set) var trim: VideoTrim?

  /// Nil while one is open.
  var next: Ask? { open == nil ? asks.first : nil }

  func holds(_ id: UUID) -> Bool { asks.contains { $0.share.id == id } }

  fileprivate func add(_ ask: Ask) { if !holds(ask.share.id) { asks.append(ask) } }

  fileprivate func begin(_ ask: Ask) { open = ask.share.id }

  fileprivate func end(_ ask: Ask) {
    asks.removeAll { $0.share.id == ask.share.id }
    if open == ask.share.id { open = nil }
  }

  /// Signed out, or another account: an open trimmer closes.
  fileprivate func clear() {
    (asks, open) = ([], nil)
    trim?.finish(.cancelled)
  }
}

extension AccountStore {
  /// Shares picked from this account's list go only from it.
  var shareOwner: String? { account?.userID.base64EncodedString() }

  func shareList(_ friends: Friends) -> ShareBridge.List? {
    shareOwner.map { ShareBridge.List(owner: $0, friends: friends.shown.map(\.shared)) }
  }
}

extension Friend {
  var shared: ShareBridge.Friend { ShareBridge.Friend(name: name, color: color, to: target, bot: bot) }
}
