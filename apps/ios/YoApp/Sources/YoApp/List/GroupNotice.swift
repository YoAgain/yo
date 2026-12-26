// What happened in a group ("LEO added MIA to FAMILY"), as a picture (YoCard) sent to it as any group photo: every
// member sees it on the group's bar, as Signal shows such changes in the chat.
import SwiftUI
import YoCore

@MainActor
enum GroupNotice {
  /// Renders `sentence` and puts it in the outbox to the group `bar`; its id, nil if it could not be made, nobody
  /// else is in the group, or `client`, the account it happened in, is signed out.
  @discardableResult
  static func send(
    _ sentence: [YoCard.Piece], to bar: Friend, from client: YoClient, accounts: AccountStore, outbox: MediaOutbox
  ) async -> UUID? {
    guard let group = bar.group, client === accounts.client else { return nil }
    // Nobody else in it: nobody to tell.
    let groups = try? await Hub.run { try client.groups() }
    guard groups?.first(where: { $0.id == group }).map({ $0.members.count > 1 }) ?? true else { return nil }
    guard let data = YoCard(sentence: sentence).jpeg(),
      let file = await Task.detached(operation: { MediaFile.photo(data) }).value
    else { return nil }
    let id = UUID()
    let queued = await outbox.send(file, to: bar.target, from: client, accounts: accounts, id: id)
    return queued ? id : nil
  }

  /// Who else is in it, for "LEO made FAMILY with MIA, NOAH and ZOE": at most four by name, then "and 3 more".
  static func with(_ names: [String]) -> [YoCard.Piece] { names.isEmpty ? [] : [" with "] + listed(names) }

  /// "MIA, NOAH and ZOE": at most four by name, then "and 3 more".
  static func listed(_ names: [String]) -> [YoCard.Piece] {
    let shown = names.count > 4 ? Array(names.prefix(3)) : names
    var pieces: [YoCard.Piece] = []
    for (i, name) in shown.enumerated() {
      if i > 0 { pieces.append(i == shown.count - 1 && shown.count == names.count ? " and " : ", ") }
      pieces.append(.user(name))
    }
    if shown.count < names.count { pieces.append(.text(" and \(names.count - shown.count) more")) }
    return pieces
  }

  /// This account's name, as the pictures say who did it.
  static func me(_ accounts: AccountStore) -> String { accounts.account?.username ?? productText(text: .someone, lang: .english) }
}

/// A group's members: each by name, removable (asked first), and friends not in it to tick, as many as the hub's limit
/// (GroupSize) leaves room for, added together with Add. Who could not be is named with the reason (GroupAdding). A
/// change goes to the group as a picture too (GroupNotice).
struct GroupMembersSheet: View {
  let bar: Friend
  @Environment(\.dismiss) private var dismiss
  @Environment(AccountStore.self) private var accounts
  @Environment(Friends.self) private var friends
  @Environment(Inbox.self) private var inbox
  @Environment(MediaOutbox.self) private var outbox
  @State private var members: [String] = []
  @State private var rows = GroupRows()
  @State private var chosen: Set<String> = []
  @State private var leftOut: [String] = []
  @State private var removing: (user: String, name: String)?
  @State private var search = ""
  @State private var ownUser: String?
  @State private var busy = false
  @State private var failed = false
  /// Some of those chosen get the group only later (`groupWaits`).
  @State private var waits = false

  @State private var most = GroupSize.usual
  private var full: Bool { members.count + chosen.count >= most }

  var body: some View {
    NavigationStack {
      ScrollViewReader { list in
        Form {
          if !said.isEmpty {
            Section { ForEach(said, id: \.self) { Text($0).foregroundStyle(.secondary) } }
          }
          Section("Members · \(members.count)") {
            if ownUser != nil {
              GroupMemberRow(name: accounts.account?.username ?? "You", selected: true).disabled(true)
            }
            ForEach(rows.members) { person in
              row(person, selected: true) { removing = (person.user, person.name) }.disabled(busy)
            }
          }
          if !rows.others.isEmpty {
            Section {
              ForEach(rows.others) { person in
                let selected = chosen.contains(person.user)
                row(person, selected: selected) {
                  if selected { chosen.remove(person.user) } else if !full { chosen.insert(person.user) }
                }
                .disabled(busy || (!selected && full))
                .opacity(!selected && full ? 0.4 : 1)
              }
            } header: {
              VStack(alignment: .leading, spacing: 8) {
                Text(addTitle)
                if waits { Text(GroupSize.waiting) }
              }
            }
          }
        }
        // It is on top, above however many rows: the list goes there.
        .onChange(of: said) { if let first = said.first { withAnimation { list.scrollTo(first) } } }
      }
      .searchable(text: $search, prompt: "Find Friends")
      .navigationTitle(bar.name)
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .confirmationAction) {
          if chosen.isEmpty {
            Button("Done") { dismiss() }
          } else {
            Button(GroupAdding.button(chosen.count)) { add() }.disabled(busy)
          }
        }
      }
      .confirmDestructive(
        $removing, title: { "Remove \($0.name)?" },
        message: { _ in "They won’t receive any more Yos from this group." },
        action: { "Remove \($0.name)" },
        run: { remove($0) })
      .task { await load() }
      .task {
        most = await GroupSize.known(accounts.client)
        most = await GroupSize.load(accounts.client)
      }
      .task(id: source) {
        let source = source
        let made = await Task.detached(priority: .userInitiated) { GroupRows.make(source) }.value
        if !Task.isCancelled { rows = made }
      }
      .task(id: chosen) {
        let client = accounts.client
        let answer = await GroupSize.waits(Array(chosen)) { chosen in
          guard let client else { return false }
          return try await Hub.run { try client.groupWaits(members: chosen) }
        }
        if let answer { waits = answer }
      }
    }
  }

  /// That a change failed, or whom it left out and why.
  private var said: [String] { failed ? ["That didn’t work. Try again in a moment."] : leftOut }

  /// The limit only once it is near.
  private var addTitle: String {
    let count = members.count + chosen.count
    guard count + 5 >= most else { return "Add Friends" }
    return GroupSize.title("Add Friends", count: count, size: max(most, members.count))
  }

  private func row(_ person: GroupPerson, selected: Bool, tap: @escaping () -> Void) -> some View {
    Button(action: tap) { GroupMemberRow(name: person.name, selected: selected) }
      .buttonStyle(.plain)
  }

  private var source: GroupRows.Source {
    GroupRows.Source(
      known: friends.all.compactMap { friend in
        friend.group == nil ? friend.user.map { GroupPerson(user: $0, name: friend.name) } : nil
      },
      friends: friends.addable, members: members, me: ownUser, search: search,
      unknown: productText(text: .yoUser, lang: .english))
  }

  private func name(of user: String) -> String {
    friends.all.first { $0.user == user && $0.group == nil }?.name ?? productText(text: .yoUser, lang: .english)
  }

  private func load() async {
    guard let id = bar.group, let client = accounts.client,
      let groups = try? await Hub.run({ try client.groups() })
    else { return }
    let own = try? await Hub.run { client.userId() }
    guard client === accounts.client else { return }
    ownUser = own
    members = groups.first { $0.id == id }?.members ?? []
    friends.takeGroups(groups)
  }

  /// Everyone ticked in one change, told in one picture.
  private func add() {
    let users = Array(chosen)
    change { client, id in
      let done = try await GroupAdding.add(users, to: id, client: client)
      let names = done.added.map { name(of: $0) }
      leftOut = GroupAdding.lines(done.leftOut) { name(of: $0) }
      let line: [YoCard.Piece] = names.isEmpty
        ? [] : [.user(GroupNotice.me(accounts)), " added "] + GroupNotice.listed(names) + [" to ", .group(bar.name)]
      return (done.events, line)
    }
  }

  private func remove(_ who: (user: String, name: String)) {
    change { client, id in
      let events = try await Hub.run { try client.removeFromGroup(group: id, users: [who.user]) }
      return (events, [.user(GroupNotice.me(accounts)), " removed ", .user(who.name), " from ", .group(bar.name)])
    }
  }

  /// Changes the group, then tells it in a picture (sent after the change, so a new member sees it too).
  private func change(_ work: @escaping @MainActor (YoClient, String) async throws -> ([YoEvent], [YoCard.Piece])) {
    guard let id = bar.group, let client = accounts.client else { return }
    busy = true
    failed = false
    leftOut = []
    Task {
      do {
        let (events, line) = try await work(client, id)
        await inbox.absorb(events, client: client, accounts: accounts, friends: friends)
        await load()
        chosen = []
        if !line.isEmpty {
          await GroupNotice.send(
            line, to: friends.all.first { $0.group == id } ?? bar, from: client, accounts: accounts, outbox: outbox)
        }
      } catch {
        failed = true
      }
      busy = false
    }
  }
}
