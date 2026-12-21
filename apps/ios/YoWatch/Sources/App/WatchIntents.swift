import AppIntents
import Foundation

struct FriendEntity: AppEntity {
  static let typeDisplayRepresentation: TypeDisplayRepresentation = "Friend or Group"
  static let defaultQuery = FriendQuery()

  let id: String
  let title: String
  var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(title)") }
}

struct FriendQuery: EntityStringQuery {
  private var friends: [FriendEntity] {
    (WatchState.read()?.friends ?? []).map { FriendEntity(id: $0.to, title: $0.title) }
  }

  func entities(for identifiers: [String]) async throws -> [FriendEntity] {
    friends.filter { identifiers.contains($0.id) }
  }

  func entities(matching string: String) async throws -> [FriendEntity] {
    let name = string.hasPrefix("#") ? String(string.dropFirst()) : string
    return friends.filter { $0.title.localizedCaseInsensitiveContains(name) }
  }

  func suggestedEntities() async throws -> [FriendEntity] { friends }
}

private enum SendError: Error, CustomLocalizedStringResourceConvertible {
  case notSent
  case noPhone
  var localizedStringResource: LocalizedStringResource {
    switch self {
    case .notSent: "Not Sent"
    case .noPhone: "Couldn't Yo"
    }
  }
}

struct SendYoIntent: AppIntent {
  static let title: LocalizedStringResource = "Send Yo"
  static let openAppWhenRun = false

  @Parameter(title: "Friend") var friend: FriendEntity

  func perform() async throws -> some IntentResult & ProvidesDialog {
    switch await WatchLink.shared.send(to: friend.id, back: false) {
    case .sent: return .result(dialog: "Sent Yo!")
    case .waits(let words): return .result(dialog: "\(words)")
    case .notSent: throw SendError.notSent
    case .noPhone: throw SendError.noPhone
    }
  }
}

struct YoWatchShortcuts: AppShortcutsProvider {
  static var appShortcuts: [AppShortcut] {
    AppShortcut(intent: SendYoIntent(), phrases: ["\(.applicationName) \(\.$friend)"],
                shortTitle: "Send Yo", systemImageName: "hand.wave.fill")
  }
}
