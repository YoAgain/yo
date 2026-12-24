#!/usr/bin/env bash
# Paged and single-user contact/friend reads (Shared/ContactPages.swift) on Linux, and no whole-list `contacts()` or
# `friends()` calls left on `YoClient` in the iOS or watch sources (#37).
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
app="$here/../YoApp/Sources/YoApp"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

cat > "$tmp/YoCore.swift" <<'SWIFT'
import Foundation

public struct YoContact: Sendable {
  public let user: String
  public let handles: [String]
  public let name: String?
  public let verified: Bool
  public let code: Bool
  public let unconfirmed: Bool
  public let blocked: Bool
  public let gone: Bool
  public let outdated: Bool
  public let accepted: Bool
  public let bot: Bool

  public init(
    user: String, handles: [String], name: String?, verified: Bool, code: Bool, unconfirmed: Bool,
    blocked: Bool, gone: Bool, outdated: Bool, accepted: Bool, bot: Bool
  ) {
    self.user = user
    self.handles = handles
    self.name = name
    self.verified = verified
    self.code = code
    self.unconfirmed = unconfirmed
    self.blocked = blocked
    self.gone = gone
    self.outdated = outdated
    self.accepted = accepted
    self.bot = bot
  }
}

public struct YoFriend: Sendable {
  public let user: String
  public let name: String?
  public let color: UInt8?
  public let blocked: Bool

  public init(user: String, name: String?, color: UInt8?, blocked: Bool) {
    self.user = user
    self.name = name
    self.color = color
    self.blocked = blocked
  }
}

public struct YoContactPage: Sendable {
  public let contacts: [YoContact]
  public let next: String?
}

public struct YoFriendPage: Sendable {
  public let friends: [YoFriend]
  public let next: String?
}

public enum MessageKind: Sendable { case yo }

public enum YoEvent: Sendable {
  case newChat(user: String)
  case message(user: String, sentAtMs: UInt64, kind: MessageKind)
  case profile(user: String, name: String)
  case identityChanged(user: String)
  case groupMessage(group: String, user: String, sentAtMs: UInt64, kind: MessageKind)
  case groupChanged(group: String)
  case deviceAdded(user: String)
  case connectionChanged(user: String)
  case sent(user: String, sentAtMs: UInt64, kind: MessageKind)
  case notSent(user: String, group: String?, sentAtMs: UInt64, kind: MessageKind)
}

public enum YoError: Error, Sendable {
  case State
}

public final class YoClient: @unchecked Sendable {
  private let contacts: [YoContact]
  private let friends: [YoFriend]
  private let stuckCursor: Bool
  private let failContactsPageAtCall: Int?
  private let failFriendsPageAtCall: Int?
  private let failContactUser: String?
  public private(set) var contactsPageCalls: [String?] = []
  public private(set) var friendsPageCalls: [String?] = []
  public private(set) var contactCalls: [String] = []

  public init(
    contacts: [YoContact], friends: [YoFriend], stuckCursor: Bool = false,
    failContactsPageAtCall: Int? = nil, failFriendsPageAtCall: Int? = nil, failContactUser: String? = nil
  ) {
    self.contacts = contacts
    self.friends = friends
    self.stuckCursor = stuckCursor
    self.failContactsPageAtCall = failContactsPageAtCall
    self.failFriendsPageAtCall = failFriendsPageAtCall
    self.failContactUser = failContactUser
  }

  public func contactsPage(after: String?, limit: UInt32) throws -> YoContactPage {
    contactsPageCalls.append(after)
    if failContactsPageAtCall == contactsPageCalls.count { throw YoError.State }
    if stuckCursor { return YoContactPage(contacts: contacts, next: "stuck") }
    let start = after.flatMap { id in contacts.firstIndex { $0.user == id }.map { $0 + 1 } } ?? 0
    let slice = Array(contacts.dropFirst(start).prefix(Int(limit)))
    let next = start + slice.count < contacts.count ? slice.last?.user : nil
    return YoContactPage(contacts: slice, next: next)
  }

  public func friendsPage(after: String?, limit: UInt32) throws -> YoFriendPage {
    friendsPageCalls.append(after)
    if failFriendsPageAtCall == friendsPageCalls.count { throw YoError.State }
    if stuckCursor { return YoFriendPage(friends: friends, next: "stuck") }
    let start = after.flatMap { id in friends.firstIndex { $0.user == id }.map { $0 + 1 } } ?? 0
    let slice = Array(friends.dropFirst(start).prefix(Int(limit)))
    let next = start + slice.count < friends.count ? slice.last?.user : nil
    return YoFriendPage(friends: slice, next: next)
  }

  public func contact(user: String) throws -> YoContact? {
    contactCalls.append(user)
    if failContactUser == user { throw YoError.State }
    return contacts.first { $0.user == user }
  }
}
SWIFT

swiftc -module-cache-path "$tmp/modules" -swift-version 6 -emit-library -emit-module -module-name YoCore \
  "$tmp/YoCore.swift" -o "$tmp/libYoCore.so"
cp "$here/ContactPages.swift" "$tmp/main.swift"
swiftc -module-cache-path "$tmp/modules" -swift-version 6 -I "$tmp" -L "$tmp" -lYoCore \
  "$app/Shared/ContactPages.swift" "$tmp/main.swift" -o "$tmp/check"
LD_LIBRARY_PATH="$tmp${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" "$tmp/check"

# Guard against new whole-list calls on YoClient.
! grep -rn -E '(client|\$0)\.(contacts|friends)\(\)' "$here/../YoApp/Sources" "$here/../YoWatch/Sources" \
  || { echo "contact-pages: whole-list client.contacts() or client.friends() call found"; exit 1; }
