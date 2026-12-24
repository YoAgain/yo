import SwiftUI
import UIKit
import YoCore

extension FriendList {
  func revealAddBlock() {
    withAnimation(.easeOut(duration: keyboardDuration)) {
      position.scrollTo(id: Self.addBlockBottomID, anchor: .bottom)
    }
  }

  /// `showCode`: Yodentity's Add Friends also opens the own code with the share sheet on top (the code shared, or a
  /// name typed after); the field takes the keyboard once the code is closed, not behind it.
  func beginAdding(showCode: Bool = false) {
    submitted += 1
    hint = nil
    newName = ""
    swiped = nil
    adding = true
    revealAddBlock()
    if showCode, let account = accounts.account {
      typing = false
      YourCodePage.prepare(name: account.username, client: accounts.client)
      codeFromAdd = true
      invite = true
    } else {
      typing = true
    }
  }

  /// The own code closed: from "+", the name field it left open gets the keyboard.
  func inviteClosed() {
    guard codeFromAdd else { return }
    codeFromAdd = false
    guard adding else { return }
    typing = true
    revealAddBlock()
  }

  /// No friend yet (bots, groups and requests don't count) once storage is read: Group and Invite show under "+".
  var noFriendYet: Bool {
    !friends.hasFriend && accounts.storageRead
  }

  func addRow(_ rowMetrics: RowMetrics) -> some View {
    let open = adding || noFriendYet
    return VStack(spacing: 0) {
      if adding {
        TextField(hint ?? "Name", text: $newName)
          .font(.yo(rowMetrics.font))
          .foregroundStyle(.white)
          .multilineTextAlignment(.center)
          .textInputAutocapitalization(.words)
          .autocorrectionDisabled()
          .submitLabel(.done)
          .focused($typing)
          .onSubmit(add)
          .onChange(of: newName) { _, value in
            let clean = Username.clean(value)
            if clean != value { newName = clean }
          }
          .frame(height: rowMetrics.height)
          .background { addBackground(Color.row(friends.nextColor)) }
          .onAppear { if !invite { typing = true } }
      } else {
        RowButton("+", color: Color.row(friends.nextColor), cameraOn: cameraOn) { _ in
          beginAdding()
        }
        .accessibilityLabel("Add Friend")
      }
      if open {
        HStack(spacing: 0) {
          Button {
            typing = false
            adding = false
            newGroup = true
          } label: {
            addAction("Group", icon: "person.2.badge.plus", color: Color(hex: 0x3498DB), metrics: rowMetrics)
          }
          if let account = accounts.account {
            // The own code with the share sheet on top: shared away, or scanned once the share sheet is gone.
            Button {
              typing = false
              adding = false
              YourCodePage.prepare(name: account.username, client: accounts.client)
              invite = true
            } label: {
              addAction("Invite", icon: "square.and.arrow.up", color: .amethyst, metrics: rowMetrics)
            }
          }
        }
        .buttonStyle(.plain)
      }
    }
    .transaction { $0.animation = nil }
    .animation(reduceMotion ? nil : ListMotion.expansion) { content in
      content.frame(height: rowMetrics.height + (open ? rowMetrics.baseHeight : 0), alignment: .top).clipped()
        .modifier(ListColorClip())
    }
    .onChange(of: typing) { _, active in
      HitchScene.event("add block", then: "list")
      // Return ends the editing too: while a submitted name's hint shows ("Name…", "No Such User") the field stays,
      // its answer closes it (or brings the keyboard back for another try).
      // Not while the own code is on top of the field ("+" opens both): it gets the keyboard when the code closes.
      if !active && hint == nil && !invite { adding = false }
    }
  }

  func addAction(_ title: String, icon: String, color: Color, metrics: RowMetrics) -> some View {
    Label(title, systemImage: icon)
      .font(.yo(22 * metrics.fontScale))
      // Half a row each: with Dynamic Type's large sizes the words shrink instead of ending in "Gro…".
      .lineLimit(1)
      .minimumScaleFactor(0.5)
      .foregroundStyle(.white)
      .frame(maxWidth: .infinity)
      .frame(height: metrics.baseHeight)
      .background { addBackground(color) }
      .contentShape(Rectangle())
  }

  @ViewBuilder func addBackground(_ color: Color) -> some View {
    Color.clear.modifier(ListColor(color: color))
  }

  func add() {
    if hint != nil && newName.isEmpty { return }  // the hint stays a moment, then the bar closes
    let name = Username.clean(newName)
    newName = ""
    guard !name.isEmpty else {
      adding = false
      return
    }
    submitted += 1
    let this = submitted
    hint = "\(name)…"
    Task {
      let problem = await addFriend(name)
      guard submitted == this else { return }  // another name came meanwhile: the field is its
      if case .unreachable(let why) = problem {
        // Nothing added, nothing dropped: the banner says why and the name stays in the field for another try.
        Problems.shared.report(why)
        hint = nil
        if newName.isEmpty { newName = name }
        typing = true
        return
      }
      if case .said(let words) = problem { return say(words) }
      hint = nil
      if newName.isEmpty { adding = false }
    }
  }

  /// An invite link's or scanned code's name, once the hub said who it is: an alert asks to add it and send a Yo (only a
  /// Yo, for one already on the list). Never added unverified: without an answer it stays pending (false) for the next
  /// try; what is wrong ("No Such User", "That’s You") the alert says.
  func invited(_ code: String) async -> Bool {
    let name = Invite.name(of: code)
    let mark = Invite.mark(of: code)
    switch await lookUpFriend(name, mark: mark) {
    case .signedOut: return true
    case .problem(let problem):
      inviting = Invitation(name: name.uppercased(), user: nil, known: false, problem: problem)
    case .known(let friend):
      inviting = Invitation(name: friend.name, user: friend.user, known: true)
    case .unreachable(let why):
      Problems.shared.report(why)  // the hub did not answer: said, and asked again later
      return false
    case .new(let spelled, let user, _, let key):
      inviting = Invitation(name: spelled, user: user, known: false, key: mark == nil ? nil : key)
    }
    return true
  }

  private var canAskCode: Bool {
    cameraOn && !selecting && recordingFor == nil && viewing == nil && !sheetUp && inviting == nil
      && linking == nil && Invite.shared.pending == nil && accounts.client != nil
  }

  /// Yo codes in the live camera's view (Camera.codes): friend codes go through `Invite`, device link codes open the
  /// link confirm sheet on hubs that add devices; each asks once while in view (CodeSightings).
  func codesSighted(_ codes: [String]) {
    let me = accounts.account.map { Username.skeleton($0.username) }
    let visible = codes.filter { DeviceLinking.offer(in: $0) != nil || Username.skeleton(Invite.name(of: $0)) != me }
    guard let code = sightings.sighted(visible, at: .now, canAsk: canAskCode) else { return }
    if let offer = DeviceLinking.offer(in: code) {
      if DeviceLinking.on == true {
        linking = offer
      } else {
        Task { if await DeviceLinking.check(), canAskCode { linking = offer } }
      }
    } else {
      Invite.shared.pending = code
    }
  }

  /// "Add & Yo" (or "Yo"): the friend added as `add` puts it, then one Yo as a tap on its bar sends (and lifts it).
  func acceptInvite(_ invitation: Invitation) {
    if !invitation.known {
      withAnimation(.snappy) {
        friends.add(invitation.name, user: invitation.user)
      }
      if let user = invitation.user, let key = invitation.key { matched(user, key: key) }
      syncListFriends()  // the list model has the bar before its Yo is told
    }
    let skeleton = Username.skeleton(invitation.name)
    guard
      let friend = friends.shown.first(where: {
        !$0.gone && $0.group == nil
          && ((invitation.user != nil && $0.user == invitation.user) || Username.skeleton($0.name) == skeleton)
      })
    else { return }
    if invitation.known {
      withAnimation(.snappy) { position.scrollTo(id: friend.key.uuidString, anchor: .center) }
    }
    send(to: friend, origin: nil)
  }

  /// A name to add, once the hub said who it is: added as its owner spells it, at the bottom, and sent a Yo (the first
  /// goes as a request, as "Add & Yo"): "Sent Yo", then it rises; without an answer, not at all. One already on the
  /// list says so on its bar. Returns what to say instead ("That’s You", "No Such User"), or why the hub did not
  /// answer, or nil.
  enum AddProblem { case said(String), unreachable(ProductProblem) }

  func addFriend(_ name: String) async -> AddProblem? {
    switch await lookUpFriend(name) {
    case .signedOut: return nil
    case .problem(let problem): return .said(problem)
    case .unreachable(let why): return .unreachable(why)
    case .known(let known):
      withAnimation(.snappy) {
        position.scrollTo(id: known.key.uuidString, anchor: .center)
      }
      showSent(to: known, productText(text: .alreadyAdded, lang: .english))
    case .new(let spelled, let user, let bot, _):
      withAnimation(.snappy) {
        friends.add(spelled, user: user, bot: bot)
      }
      if let bar = friends.all.first(where: { !$0.gone && $0.group == nil && $0.user == user }) {
        Task { await yoNow(bar) }
      }
    }
    return nil
  }

  enum Looked {
    /// Signed out meanwhile: not this account's friend.
    case signedOut
    case problem(String)
    case known(Friend)
    /// Not on the list yet: as its owner spells it, with its user id.
    case new(String, user: String, bot: Bool, key: Data)
    /// The hub did not answer (never added unchecked: the name could be nobody's): why.
    case unreachable(ProductProblem)
  }

  /// Their code named the key the hub names: noted for a friend on the list, on all of this account's devices. The
  /// friend goes into the storage with it, which otherwise follows the list a moment later.
  private func matched(_ user: String, key: Data) {
    guard let client = accounts.client, let friend = friends.all.first(where: { $0.user == user && !$0.gone }) else { return }
    let name = friend.name.utf8.count <= 64 ? friend.name : nil
    let color = UInt8(friend.color % Color.rows.count)
    Task {
      await Diagnostics.attempt {
        try await Hub.run {
          try client.setFriend(user: user, name: name, color: color)
          try client.matchCode(user: user, accountKey: key)
        }
      }
    }
  }

  /// `mark`: what a scanned code says of their account key; the hub naming another is a problem, nobody is added.
  func lookUpFriend(_ name: String, mark: String? = nil) async -> Looked {
    if let me = accounts.account?.username, Username.skeleton(name) == Username.skeleton(me) {
      return .problem(ProductText.thatsYou.english)
    }
    let client = accounts.client
    let answer = await inbox.lookUp(name, accounts: accounts)
    guard client === accounts.client else { return .signedOut }
    var user: String?
    var spelled = name
    var bot = false
    var key = Data()
    var unreachable: ProductProblem?
    switch answer {
    case .noSuchUser: return .problem(ProductText.noSuchUser.english)
    case .found(let found, let owners, let isBot, let named):
      if let mark, !codeMatches(user: found, accountKey: named, mark: mark) {
        return .problem(productCodeMismatch(name: owners ?? name, lang: .english))
      }
      key = named
      user = found
      bot = isBot
      spelled = owners ?? spelled
    case .unknown(let why): unreachable = why
    }
    let skeleton = Username.skeleton(spelled)
    // A person only: a group may carry the same name ("Anna" the group, ANNA the user), and is no friend to add.
    if let known = friends.shown.first(where: {
      !$0.gone && $0.group == nil && (Username.skeleton($0.name) == skeleton || (user != nil && $0.user == user))
    }) {
      // The code says it now, whatever the alert's answer.
      if mark != nil, let user, known.user == user { matched(user, key: key) }
      return .known(known)
    }
    guard let user else { return .unreachable(unreachable ?? .failed) }
    return .new(spelled, user: user, bot: bot, key: key)
  }

  /// A hint in the empty field for a moment; then the bar closes unless something is typed.
  func say(_ text: String) {
    submitted += 1
    let this = submitted
    hint = text
    UIAccessibility.post(notification: .announcement, argument: text)  // a placeholder alone is not read out
    typing = true  // the keyboard stays, to type the name again
    Task {
      try? await Task.sleep(for: .seconds(1.5))
      guard submitted == this else { return }
      hint = nil
      if newName.isEmpty && !typing { adding = false }
    }
  }
}
