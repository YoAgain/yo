// Add Group (spec 3.4): a name and friends, as many as the hub's groups take, known by user id (a name the hub never
// confirmed can't join yet).
import SwiftUI
import YoCore

struct NewGroupSheet: View {
  @Environment(\.dismiss) private var dismiss
  @Environment(Friends.self) private var friends
  @Environment(Inbox.self) private var inbox
  @Environment(AccountStore.self) private var accounts
  @Environment(MediaOutbox.self) private var outbox
  @FocusState private var naming: Bool
  @State private var ownName = "You"
  @State private var search = ""
  @State private var name = ""
  @State private var members: Set<String> = []
  @State private var creating = false
  @State private var failed = false
  /// The most members, this account among them.
  @State private var size = GroupSize.usual
  /// The friends the search finds, worked out beside the main thread.
  @State private var choices: [GroupPerson] = []
  /// Some of those chosen get the group only later (`groupWaits`).
  @State private var waits = false
  /// The most others.
  private var most: Int { size - 1 }
  /// Chosen past the limit the hub named meanwhile.
  private var over: Int { GroupSize.over(chosen: members.count, size: size) }

  private var canCreate: Bool {
    !creating && !members.isEmpty && over == 0 && !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  }

  private struct Wanted: Equatable {
    let friends: [GroupPerson]
    let search: String
  }

  var body: some View {
    NavigationStack {
      form
      .task {
        ownName = accounts.account?.username ?? "You"
        size = await GroupSize.known(accounts.client)
        size = await GroupSize.load(accounts.client)
      }
      .searchable(text: $search, prompt: "Find Friends")
      .navigationTitle("New Group")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Cancel", role: .cancel) { dismiss() }
        }
        ToolbarItem(placement: .confirmationAction) {
          Button("Create") { create() }
            .disabled(!canCreate)
        }
      }
      .interactiveDismissDisabled(creating)
    }
  }

  private var form: some View {
    Form {
      Section {
        TextField("Group Name", text: $name)
          .focused($naming)
          .submitLabel(canCreate ? .done : .next)
          .onSubmit {
            if canCreate { create() } else { naming = false }
          }
          .onChange(of: name) { if name.utf8.count > 32 { name = FriendList.groupName(name) } }
      }
      Section {
        GroupMemberRow(name: ownName, selected: true).disabled(true)
        ForEach(choices) { friend in
          let user = friend.user
          let chosen = members.contains(user)
          let unavailable = !chosen && members.count >= most
          Button {
            naming = false
            if chosen { members.remove(user) } else if members.count < most { members.insert(user) }
          } label: {
            GroupMemberRow(name: friend.name, selected: chosen)
          }
          .buttonStyle(.plain)
          .accessibilityAddTraits(chosen ? [.isSelected] : [])
          .disabled(unavailable)
          .opacity(unavailable ? 0.4 : 1)
        }
      } header: {
        // Above the friends, however many there are: under 1,000 of them nobody would read it.
        VStack(alignment: .leading, spacing: 8) {
          Text(GroupSize.title("Members", count: members.count + 1, size: size))
          if let line = GroupSize.line(over: over) { Text(line) }
          if waits { Text(GroupSize.waiting) }
        }
      }
      if failed {
        Section {
          Text("The group could not be made. Try again in a moment.")
            .foregroundStyle(.red)
        }
      }
    }
    .formStyle(.grouped)
    .disabled(creating)
    .task(id: Wanted(friends: friends.addable, search: search)) {
      let (people, search) = (friends.addable, search)
      let found = await Task.detached(priority: .userInitiated) { GroupRows.found(people, search) }.value
      if !Task.isCancelled { choices = found }
    }
    .task(id: members) {
      let client = accounts.client
      let answer = await GroupSize.waits(Array(members)) { chosen in
        guard let client else { return false }
        return try await Hub.run { try client.groupWaits(members: chosen) }
      }
      if let answer { waits = answer }
    }
  }

  private func create() {
    guard canCreate, let client = accounts.client else { return }
    naming = false
    let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
    let members = Array(members)
    creating = true
    failed = false
    Task {
      do {
        let made = try await Hub.run { try client.createGroup(name: FriendList.groupName(name), members: members) }
        await inbox.absorb(made.events, client: client, accounts: accounts, friends: friends)
        await inbox.readGroups(client: client, accounts: accounts, friends: friends)
        let bar = friends.all.first(where: { $0.group == made.id })
        if let bar {
          let names = members.compactMap { id in friends.all.first { $0.user == id }?.name }.sorted()
          await GroupNotice.send(
            [.user(GroupNotice.me(accounts)), " made ", .group(bar.name)] + GroupNotice.with(names), to: bar,
            from: client, accounts: accounts, outbox: outbox)
        }
        dismiss()
        // Its first Yo goes to the members once the list shows again, so "Sent Yo" is seen there (none in it: no Yo,
        // the bar waits quietly at the bottom).
        if let bar, !members.isEmpty { DeleteNotice.shared.yo?(bar) }
      } catch {
        failed = true
        Problems.shared.report(error)
      }
      creating = false
    }
  }
}

/// The hub's answer, had already, for the core to read.
private final class Answered: HttpTransport {
  private let answer: HttpResult
  init(answer: HttpResult) { self.answer = answer }
  func request(method: String, path: String, headers: [Header], body: Data) -> HttpResult { answer }
  func opened(method: String, path: String, status: UInt16) {}
}

extension Friends {
  /// Who can be in a group: known by user id, not blocked, not gone.
  var addable: [GroupPerson] {
    all.compactMap { friend in
      guard let user = friend.user, friend.group == nil, !friend.blocked, !friend.gone else { return nil }
      return GroupPerson(user: user, name: friend.name)
    }
  }
}

/// The hub's limit (GroupSize), asked as a sheet that adds some opens.
extension GroupSize {
  static let waiting = "More than 20 of them haven’t answered you yet. 20 get the group now, the others about one an hour."

  /// The one the client has, from the hub's last answer: what a sheet begins with.
  static func known(_ client: YoClient?) async -> Int {
    guard let client else { return usual }
    return (try? await Hub.run { Int(try client.groupSize()) }) ?? usual
  }

  /// The hub's, given to the client too, by the core as on Android (a hub that names none: 20); not answered: the one
  /// the client has.
  static func load(_ client: YoClient?) async -> Int {
    guard let client else { return usual }
    // Asked beside the account's requests, as `Devices.check`: no answer is no "Offline", nor a report.
    let request = URLRequest(url: Hub.url.appending(path: ".well-known/yo-hub"), timeoutInterval: 8)
    guard let (data, response) = try? await HubTransport.publicData(for: request) else { return await known(client) }
    let status = UInt16((response as? HTTPURLResponse)?.statusCode ?? 0)
    let answer = Answered(answer: HttpResult(status: status, body: data, error: nil, headers: []))
    let asked = try? await Hub.run(reportErrors: false) { try hubGroupSize(transport: answer) }
    if let asked { try? await Hub.run { try client.setGroupSize(size: asked) } }
    return await known(client)
  }
}

struct GroupMemberRow: View {
  let name: String
  let selected: Bool
  var body: some View {
    HStack(spacing: 12) {
      Avatar(name: name, size: 36)
      Text(name).font(.body).foregroundStyle(.primary).lineLimit(1)
      Spacer()
      Image(systemName: selected ? "checkmark.circle.fill" : "circle")
        .font(.title2)
        .foregroundStyle(selected ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.tertiary))
    }
    .contentShape(Rectangle())
    .accessibilityAddTraits(selected ? [.isSelected] : [])
  }
}
