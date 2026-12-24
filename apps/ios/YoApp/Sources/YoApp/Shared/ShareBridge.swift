// What the app and its extensions hand each other in the App Group: the friends list, shares the extension could
// not send itself, and Yo notifications. One writer per file.
import Foundation
import Intents
import UserNotifications
import WidgetKit
import YoCore

enum ShareBridge {
  struct Friend: Codable, Equatable, Sendable {
    var name: String
    var color: Int
    /// The user id at the hub, else the name (before the first Yo).
    var to: String
    /// A bot ("/" before its name); nil in lists saved before it was kept.
    var bot: Bool?
  }

  struct List: Codable, Equatable, Sendable {
    let owner: String
    let friends: [Friend]
  }

  /// A share waiting for the app; its media lies beside it, `<id>.jpg` or `<id>.mp4`.
  struct Share: Codable, Sendable {
    let id: UUID
    /// The account whose list it was picked from: only that one sends it.
    let owner: String
    let to: String
    let name: String
    let kind: MediaFile.Kind
    let width: Int
    let height: Int
    let durationMs: UInt32
    let created: Date
    /// Not made small yet (the extension ran out of memory): the original's file extension; the app converts it.
    var original: String? = nil
    /// The original is the part chosen in the trimmer: not asked for again. Else the app looks at its length first.
    var cut: Bool? = nil
    /// What was shared, the same for every friend it goes to: uploaded once for all of them.
    var share: String? = nil
  }

  /// Without the group in the signature (Yo Dev from dev/push.sh) the container is nil and nothing is shared.
  static let group = Hub.isDevApp ? "group.app.justyo.ios.dev" : "group.app.justyo.ios"

  static var container: URL? {
    FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group)
  }

  static var friendsFile: URL? { container?.appending(path: "friends.json") }

  static var outbox: URL? {
    guard var dir = container?.appending(path: "Outbox", directoryHint: .isDirectory) else { return nil }
    Diagnostics.attempt({ try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) })
    // Never in the backup, as MediaStorage.
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    Diagnostics.attempt({ try dir.setResourceValues(values) })
    return dir
  }

  static func media(_ share: Share, in dir: URL) -> URL {
    dir.appending(path: share.id.uuidString + (share.kind == .photo ? ".jpg" : ".mp4"))
  }

  static func note(_ id: UUID, in dir: URL) -> URL { dir.appending(path: id.uuidString + ".json") }

  /// Nil: signed out.
  static func readList() -> List? {
    guard let file = friendsFile, let data = try? Data(contentsOf: file) else { return nil }
    return try? JSONDecoder().decode(List.self, from: data)
  }

  /// The media first, the note last: a share without its note is not there yet.
  static func put(_ file: MediaFile, for friend: Friend, of owner: String, share: String) -> Share? {
    guard let dir = outbox else { return nil }
    let made = Share(
      id: UUID(), owner: owner, to: friend.to, name: friend.name, kind: file.kind, width: file.width, height: file.height,
      durationMs: file.durationMs, created: .now, share: share)
    do {
      try file.data.write(to: media(made, in: dir), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
      try JSONEncoder().encode(made).write(
        to: note(made.id, in: dir), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
      return made
    } catch {
      Diagnostics.record(error)
      try? FileManager.default.removeItem(at: media(made, in: dir))
      return nil
    }
  }

  /// An original the extension had no memory to convert, for the app to convert and send. Order as `put`.
  static func putOriginal(
    _ url: URL, kind: MediaFile.Kind, cut: Bool, for friend: Friend, of owner: String, share: String
  ) -> Share? {
    guard let dir = outbox else { return nil }
    let made = Share(
      id: UUID(), owner: owner, to: friend.to, name: friend.name, kind: kind, width: 0, height: 0, durationMs: 0,
      created: .now, original: url.pathExtension.isEmpty ? (kind == .photo ? "jpg" : "mov") : url.pathExtension,
      cut: cut ? true : nil, share: share)
    do {
      try FileManager.default.copyItem(at: url, to: media(made, in: dir))
      try JSONEncoder().encode(made).write(
        to: note(made.id, in: dir), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
      return made
    } catch {
      Diagnostics.record(error)
      try? FileManager.default.removeItem(at: media(made, in: dir))
      return nil
    }
  }

  /// "Yo Back" works on the Lock Screen without unlocking (sent as a guest). The hub's push names the category too, so
  /// the action is there even when the notification service runs out of time.
  static let yoCategory = "yo"
  static let yoBackAction = "yo.back"

  /// Set by the app and the service alike: after a restart the service may show a Yo before the app has run.
  static func registerCategories() {
    let yoBack = UNNotificationAction(identifier: yoBackAction, title: "Yo Back", options: [],
      icon: UNNotificationActionIcon(templateImageName: "yo.back"))
    UNUserNotificationCenter.current().setNotificationCategories([
      // Siri announces communication notifications automatically.
      UNNotificationCategory(identifier: yoCategory, actions: [yoBack], intentIdentifiers: [INSendMessageIntentIdentifier],
        options: [.allowInCarPlay])
    ])
  }

  /// One Yo, one notification of its own (iOS stacks them by thread).
  struct Yos: Sendable {
    /// "Mia"; a group's "Mia in #Hey".
    let name: String
    let senderName: String
    let senderUser: String
    /// The sender's user id, or "group:" and the group's id: the notification's thread.
    let user: String
    let kind: MediaFile.Kind?
    /// As Inbox.take calls it ("user/sent at"), so one notified and one received count once.
    let id: String
    /// A group's bar name in the list.
    var bar: String? = nil
    var request = false

    var title: String { bar.map { listBarTitle(name: $0, group: true, bot: false) } ?? senderName }

    var body: String {
      productNotificationBody(sender: bar != nil || request ? senderName : nil,
        kind: kind == .video ? .video : kind == .photo ? .photo : .yo,
        request: request, lang: .english)
    }

    var notificationIdentifier: String { productNotificationId(eventId: id) }

    var sentAtMs: UInt64 { UInt64(id.split(separator: "/").last ?? "") ?? 0 }
  }

  /// The Yos among `events`, newest first. `requests`: senders and groups not accepted yet (`requests(of:in:)`).
  static func yos(
    in events: [YoEvent], name: (String) -> String, group: (String) -> String = { _ in "" },
    requests: Set<String> = []
  ) -> [Yos] {
    var all: [Yos] = []
    for event in events {
      var yos: Yos
      switch event {
      case .message(let user, let at, let kind):
        let from = name(user)
        yos = Yos(name: from, senderName: from, senderUser: user, user: productNotificationThread(user: user, group: nil),
          kind: kind.media?.kind, id: "\(user)/\(at)")
      case .groupMessage(let id, let user, let at, let kind):
        let groupName = group(id)
        let from = name(user)
        yos = Yos(
          name: productNotificationGroupName(name: from, group: groupName, lang: .english),
          senderName: from, senderUser: user, user: productNotificationThread(user: user, group: id), kind: kind.media?.kind,
          id: "\(id)/\(user)/\(at)")
        yos.bar = groupName.isEmpty ? productText(text: .group, lang: .english) : groupName  // as the list names the group's bar (Friends.takeGroups)
      default: continue
      }
      yos.request = requests.contains(yos.user)
      all.append(yos)
    }
    return all.sorted { $0.sentAtMs > $1.sentAtMs }
  }

  /// Who of `events`' senders, and which of their groups, are not accepted yet (spec 3.3): those contacts alone read,
  /// never every request there is (the notification service's memory is small).
  static func requests(of client: YoClient, in events: [YoEvent]) -> Set<String> {
    var senders = Set<String>()
    var groups = Set<String>()
    for event in events {
      switch event {
      case .message(let user, _, _): senders.insert(user)
      case .groupMessage(let id, _, _, _): groups.insert(id)
      default: continue
      }
    }
    var requests = senders.filter { user in
      Diagnostics.attempt({ try client.contact(user: user) }).flatMap { $0 }.map { !$0.accepted } ?? false
    }
    if !groups.isEmpty {
      for group in Diagnostics.attempt({ try client.groups() }) ?? [] where groups.contains(group.id) && !group.accepted && !group.left {
        requests.insert("group:" + group.id)
      }
    }
    return requests
  }

  /// The name as the app's list shows it, else as the core knows them.
  static func name(of user: String, client: YoClient) -> String {
    let owner = Hub.bytes(client.userId())?.base64EncodedString()
    if let list = readList(), list.owner == owner, let friend = list.friends.first(where: { $0.to == user }) {
      return friend.name
    }
    // That one contact, read on demand.
    guard let contact = Diagnostics.attempt({ try client.contact(user: user) }) else {
      return productText(text: .someone, lang: .english)
    }
    if let name = contact?.handles.first ?? contact?.name, !name.isEmpty, name != "?" { return name }
    UnknownSender.record(place: "notification", user: user, contact: contact.map(UnknownSender.facts), group: nil,
      friend: readList()?.friends.contains { $0.to == user } ?? false)
    return productText(text: .someone, lang: .english)
  }

  /// One Yo notification, threaded by sender or group (iOS ignores a summary argument since iOS 15). Every Yo is
  /// `.active` (it lights the screen) and rings (the core's `notification_sounds`).
  static func yo(_ content: UNMutableNotificationContent, _ yo: Yos, sounds: Bool) {
    (content.title, content.subtitle, content.body) = (yo.title, "", yo.body)
    content.sound = sounds ? UNNotificationSound(named: UNNotificationSoundName("yo.caf")) : nil
    content.interruptionLevel = .active
    content.categoryIdentifier = yoCategory
    content.threadIdentifier = yo.user
    // `user` for Yo Back, also to someone not on the list yet; `id` so the app shows the Yo once.
    content.userInfo = ["from": yo.bar ?? yo.name, "sender": yo.name, "user": yo.user, "id": yo.id,
      "senderUser": yo.senderUser, "senderName": yo.senderName]
    if yo.bar != nil { content.userInfo["group"] = yo.title }
  }

  /// The newest of `new` goes into `content`, each other one is added as its own. Returns the identifiers of the
  /// notifications `content` replaces.
  /// `unread`: the core's count of Yos received since the app last showed them, the badge (else the Yo notifications
  /// on the screen are counted).
  /// `unsure`: something came that could not be shown, so nobody says that there is nothing new.
  static func write(
    _ content: UNMutableNotificationContent, _ new: [Yos], over delivered: [UNNotification], unread: UInt32? = nil,
    unsure: Bool = false
  ) -> [String] {
    // Nothing new (a push whose Yos an earlier push or the app took): never one more bare "Yo" (an empty one is not
    // hidden either, without the filtering entitlement), but the newest Yo notification again, quietly, in its place.
    guard let newest = new.first else { return again(content, over: delivered, unread: unread, unsure: unsure) }
    let shown = delivered.filter { $0.request.content.categoryIdentifier == yoCategory }
    // The unread Yos; opening the app clears both (Inbox.collectDelivered, YoClient.markRead).
    let badge = NSNumber(value: unread.map(Int.init) ?? shown.count + new.count)
    // Every Yo rings (the core's rule).
    let sounds = productNotificationSounds(new: new.reversed().map(\.user))
    // Oldest first, so this push's own lands on top.
    for (other, sound) in zip(new.dropFirst().reversed(), sounds) {
      let own = UNMutableNotificationContent()
      yo(own, other, sounds: sound)
      UNUserNotificationCenter.current().add(
        UNNotificationRequest(identifier: other.notificationIdentifier,
          content: CommunicationNotification.updated(own), trigger: nil))
    }
    yo(content, newest, sounds: sounds.last ?? true)
    badged(content, badge, set: unread != nil)
    return nothings(delivered)
  }

  /// "No new Yos" still on screen: gone with whatever comes next, so there is never more than one.
  private static func nothings(_ delivered: [UNNotification]) -> [String] {
    delivered.filter { $0.request.content.body == NotifyFallback.noNewYos && $0.request.content.userInfo["id"] == nil }
      .map(\.request.identifier)
  }

  /// The core's count is set at once: iOS may post the notifications of several pushes out of order (a burst), and
  /// the last one posted would set the badge it carries. A count from the screen goes with the notification.
  private static func badged(_ content: UNMutableNotificationContent, _ badge: NSNumber, set: Bool) {
    if set {
      UNUserNotificationCenter.current().setBadgeCount(badge.intValue)
    } else {
      content.badge = badge
    }
  }

  /// The newest Yo notification on screen repeated quietly into `content`; returns its identifier to remove. None on
  /// screen: "No new Yos", silent too (an empty one would show "You may have received a Yo"), or that very text if
  /// `unsure`. Never a bare "Yo": it looks like one.
  private static func again(
    _ content: UNMutableNotificationContent, over delivered: [UNNotification], unread: UInt32?, unsure: Bool
  ) -> [String] {
    (content.sound, content.interruptionLevel) = (nil, .passive)
    let yos = delivered.filter {
      $0.request.content.categoryIdentifier == yoCategory && $0.request.content.userInfo["id"] != nil
    }
    guard let newest = yos.max(by: { $0.date < $1.date }) else {
      (content.title, content.subtitle, content.body) = ("", "", unsure ? NotifyFallback.text : NotifyFallback.noNewYos)
      // Nobody's: no Yo Back on it.
      content.categoryIdentifier = ""
      if let unread { badged(content, NSNumber(value: Int(unread)), set: true) }
      return nothings(delivered)
    }
    let shown = newest.request.content
    (content.title, content.subtitle, content.body) = (shown.title, shown.subtitle, shown.body)
    (content.categoryIdentifier, content.threadIdentifier, content.userInfo) =
      (shown.categoryIdentifier, shown.threadIdentifier, shown.userInfo)
    badged(content, NSNumber(value: unread.map(Int.init) ?? yos.count), set: unread != nil)
    return [newest.request.identifier] + nothings(delivered)
  }

  /// Yos the app or share extension took themselves (the service then finds them read); skips ones already shown.
  static func post(_ yos: [Yos], unread: UInt32? = nil) async {
    let center = UNUserNotificationCenter.current()
    let delivered = await center.deliveredNotifications()
    let written = Set(delivered.compactMap { $0.request.content.userInfo["id"] as? String })
    let new = yos.filter { !written.contains($0.id) }.sorted { $0.sentAtMs > $1.sentAtMs }
    guard let newest = new.first else { return }
    let content = UNMutableNotificationContent()
    _ = write(content, new, over: delivered, unread: unread)
    try? await center.add(UNNotificationRequest(identifier: newest.notificationIdentifier,
      content: CommunicationNotification.updated(content), trigger: nil))
  }

  /// Identifiers of `delivered` notifications another device of this account already showed (`marks`, Sync Read).
  static func seen(_ delivered: [UNNotification], by marks: [SeenThread]) -> [String] {
    delivered.filter { note in
      let content = note.request.content
      return covered(thread: content.threadIdentifier, id: content.userInfo["id"] as? String, by: marks)
    }.map(\.request.identifier)
  }

  /// Whether `marks` cover the Yo of a notification thread (`Yos.user`) and id (`Yos.id`): sent up to then.
  static func covered(thread: String, id: String?, by marks: [SeenThread]) -> Bool {
    guard let sentAt = sentAt(id) else { return false }
    let thread = threadID(thread)
    return marks.contains { $0.thread.caseInsensitiveCompare(thread) == .orderedSame && sentAt <= $0.throughMs }
  }

  /// A notification thread as the core names it: a user id, or a group's id without "group:".
  static func threadID(_ thread: String) -> String {
    thread.hasPrefix("group:") ? String(thread.dropFirst("group:".count)) : thread
  }

  /// The sent time in a notification's id ("user/sent at", "group/user/sent at", a media id after it).
  static func sentAt(_ id: String?) -> UInt64? {
    id?.split(separator: "/").last { $0.count <= 15 && UInt64($0) != nil }.flatMap { UInt64($0) }
  }
}

/// Who sent the newest Yo, for the Yo Back intent: written wherever Yos are taken, newest wins. Readable after first
/// unlock, so Yo Back works while locked.
extension ShareBridge {
  struct LastYo: Codable, Equatable, Sendable {
    /// As `List.owner`: another account never sends it back.
    let owner: String
    let to: String
    let name: String
    let sentAtMs: UInt64

    var date: Date { Date(timeIntervalSince1970: Double(sentAtMs) / 1000) }
  }

  /// How long ago, as stories say it: "now", "2m", "3h", "1d".
  static func age(_ date: Date, now: Date = .now) -> String {
    let minutes = Int(now.timeIntervalSince(date) / 60)
    return switch minutes {
    case ..<1: "now"
    case ..<60: "\(minutes)m"
    case ..<1440: "\(minutes / 60)h"
    default: "\(minutes / 1440)d"
    }
  }

  static var lastYoChanged: String { group + ".lastYoChanged" }

  static var lastYoFile: URL? { container?.appending(path: "last-yo.json") }

  static func readLastYo() -> LastYo? {
    guard let file = lastYoFile, let data = try? Data(contentsOf: file) else { return nil }
    return try? JSONDecoder().decode(LastYo.self, from: data)
  }

  /// The newest of `yos`, if newer than the one noted; each of them also among the recent ones (`RecentYo`).
  static func noteLast(_ yos: [Yos], client: YoClient) {
    let yos = yos.filter { !$0.request }
    guard let owner = Hub.bytes(client.userId())?.base64EncodedString() else { return }
    let recent = noteRecent(yos, owner: owner)
    let last = noteNewest(yos, owner: owner)
    guard recent || last else { return }
    CFNotificationCenterPostNotification(
      CFNotificationCenterGetDarwinNotifyCenter(), CFNotificationName(lastYoChanged as CFString), nil, nil, true)
    guard last else { return }
    // The Lock Screen's Yo Back and "Yo from …" name the newest sender, and so does the Yo Back control.
    WidgetCenter.shared.reloadAllTimelines()
    ControlCenter.shared.reloadControls(ofKind: yoBackControlKind)
  }

  private static func noteNewest(_ yos: [Yos], owner: String) -> Bool {
    guard let newest = yos.max(by: { $0.sentAtMs < $1.sentAtMs }), let file = lastYoFile else { return false }
    if let noted = readLastYo(), noted.owner == owner, noted.sentAtMs >= newest.sentAtMs { return false }
    let name = newest.bar.map { $0.isEmpty ? newest.name : $0 } ?? newest.name
    let last = LastYo(owner: owner, to: newest.user, name: name, sentAtMs: newest.sentAtMs)
    guard let data = try? JSONEncoder().encode(last) else { return false }
    Diagnostics.attempt({ try data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]) })
    return true
  }

  static let yoBackControlKind = "app.justyo.ios.controls.back"
}

/// The Yos taken lately, wherever they were taken (the app, the notification service, the share extension), for
/// CarPlay's list: it moves and names their bars itself while the app's list does not run (the iPhone locked).
extension ShareBridge {
  struct RecentYo: Codable, Equatable, Sendable {
    /// As `List.owner`.
    let owner: String
    /// The Yo's own id ("user/sent at", "group/user/sent at"): each one counts once.
    let id: String
    /// Its bar, as `Friend.to`: the sender's user id, or "group:" and the group's id.
    let bar: String
    let senderUser: String
    let senderName: String
    let sentAtMs: UInt64
  }

  static var recentYosFile: URL? { container?.appending(path: "recent-yos.json") }
  /// A day's, at most this many.
  static let recentKept = 50

  /// Oldest first.
  static func readRecentYos() -> [RecentYo] {
    guard let file = recentYosFile, let data = try? Data(contentsOf: file) else { return [] }
    return (try? JSONDecoder().decode([RecentYo].self, from: data)) ?? []
  }

  /// True when one was new.
  private static func noteRecent(_ yos: [Yos], owner: String) -> Bool {
    guard let file = recentYosFile else { return false }
    var recent = readRecentYos()
    let known = Set(recent.map(\.id))
    let new = yos.filter { !known.contains($0.id) }.sorted { $0.sentAtMs < $1.sentAtMs }
    guard !new.isEmpty else { return false }
    recent += new.map {
      RecentYo(owner: owner, id: $0.id, bar: $0.user, senderUser: $0.senderUser, senderName: $0.senderName,
        sentAtMs: $0.sentAtMs)
    }
    let dayAgo = UInt64(max(0, Date.now.timeIntervalSince1970 - 24 * 3600) * 1000)
    recent = Array(recent.filter { $0.sentAtMs > dayAgo }.sorted { $0.sentAtMs < $1.sentAtMs }.suffix(recentKept))
    guard let data = try? JSONEncoder().encode(recent) else { return false }
    Diagnostics.attempt({ try data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]) })
    return true
  }
}

extension MessageKind {
  var media: (media: YoMedia, kind: MediaFile.Kind)? {
    switch self {
    case .photo(let photo): (photo, .photo)
    case .video(let video, _): (video, .video)
    default: nil
    }
  }
}

/// Yos sent from outside the list, for the list to move the bar on top with "Sent Yo" (FriendList). A file in the App
/// Group (the send may run in YoControls or YoShare) plus a Darwin notification for a list on screen.
struct IntentSent: Codable, Sendable {
  let to: String
  var back = false
  /// In the outbox only when it was noted: "Waiting to Send".
  var waits: Bool?
  let at: Date
  /// Before the core made the Yo, so never later than the Yo itself (`at` is, mostly). None in a note an older Yo left:
  /// that one ends no "Not Delivered".
  var began: Date?

  static let changed = Notification.Name("yo.intentSent")
  private static var darwinName: String { ShareBridge.group + ".intentSent" }
  private static var file: URL? { ShareBridge.container?.appending(path: "intent-sent.json") }
  /// A Yo sent a day ago is no news on opening.
  static let kept: TimeInterval = 24 * 3600

  static func note(to: String, back: Bool, began: Date, at: Date = .now, waits: Bool = false) {
    guard let file else { return }
    let notes = (read(file) + [IntentSent(to: to, back: back, waits: waits, at: at, began: began)]).suffix(20)
    guard let data = try? JSONEncoder().encode(Array(notes)) else { return }
    try? data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    CFNotificationCenterPostNotification(
      CFNotificationCenterGetDarwinNotifyCenter(), CFNotificationName(darwinName as CFString), nil, nil, true)
  }

  /// Oldest first, also those older than `kept` (still the bar's last Yo); the file goes.
  static func take() -> [IntentSent] {
    guard let file else { return [] }
    let notes = read(file)
    try? FileManager.default.removeItem(at: file)
    return notes
  }

  private static func read(_ file: URL) -> [IntentSent] {
    guard let data = try? Data(contentsOf: file) else { return [] }
    return (try? JSONDecoder().decode([IntentSent].self, from: data)) ?? []
  }

  /// Oldest first, the file stays (CarPlay's list reads them beside the app's list, which takes them).
  static func peek() -> [IntentSent] {
    guard let file else { return [] }
    return read(file).filter { $0.at > .now - kept }
  }

  /// Posts `changed` on the main queue for a note from any process.
  @MainActor static func listen() {
    guard !listening else { return }
    listening = true
    CFNotificationCenterAddObserver(
      CFNotificationCenterGetDarwinNotifyCenter(), nil,
      { _, _, _, _, _ in DispatchQueue.main.async { NotificationCenter.default.post(name: IntentSent.changed, object: nil) } },
      darwinName as CFString, nil, .deliverImmediately)
  }
  @MainActor private static var listening = false
}
