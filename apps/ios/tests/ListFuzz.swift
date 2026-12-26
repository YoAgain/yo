// The list's way of a Yo (list-send.sh) through whatever may happen, in random order: only the hub with the core's saved
// state, the clock, the disk and the client are stand-ins. Each tapped Yo ends once, at its friend or told why not; none
// twice, none after the sign-out; offline there is no loop; and with all well again none waits.
import Foundation

struct Dice: RandomNumberGenerator {
  var state: UInt64
  mutating func next() -> UInt64 {
    state &+= 0x9E37_79B9_7F4A_7C15
    var z = state
    z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
    z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
    return z ^ (z >> 31)
  }
}

@MainActor final class Fuzz {
  enum Says: CaseIterable { case takes, refuses, notOnYo, blocked, busy, limit }
  struct Wrong: Error { let what: String }

  var dice: Dice
  var network = true, hub = Says.takes, full = false, clockWrong = false, replaced = false, reopens = true
  /// Which of the coming writes ends Yo; -1: none.
  var endsIn = -1
  var cores: [Int: Core] = [:]
  var arrived: [(account: Int, number: String)] = [], refused: Set<String> = []
  var wrong: String?
  var trail: [String] = []

  let friends = Friends([
    Friend(name: "ANN", user: "a1", group: nil), Friend(name: "TYPED", user: nil, group: nil),
    Friend(name: "#FAMILY", user: nil, group: "ab"),
  ])
  var account: Int? = 1, last = 1
  var inbox = Inbox(), accounts = AccountStore(YoClient())
  var signedOutAt: Double?
  /// Taps of the account in now, and those that may be gone.
  var tapped = 0, gone = 0
  var recent: [Double] = []
  /// Told to go by themselves.
  var promised: Set<String> = []
  func told(_ friend: Friend, _ words: String?) {
    guard !Hub.ended else { return }
    note("\(friend.name) \(words ?? "sent")")
    let kept = Set(inbox.keptNow.filter { $0.bar == friend.key }.map(\.number))
    // "Waiting to Send" of one the core has says nothing of those kept here that ask for a tap.
    let wait = words == Inbox.requestWaiting && inbox.waitsNow.contains(friend.key)
    if wait { promised.formUnion(kept) } else { promised.subtract(kept) }
  }

  init(_ seed: UInt64) {
    dice = Dice(state: seed)
    Disk.wipe()
    Time.endAll()
    (Time.now, Time.off) = (1e9, 0)
    Hub.ended = false
    Disk.alive = { [self] in mayEnd() }
    Hub.way = { [self] in
      (pick(settling && network ? [0.005, 0.08, 0.9] : network ? [0.005, 0.08, 0.9, 9] : [0.001, 0.3, 15, 70]), pick([0, 0, 0, 0.2]))
    }
    start()
  }
  func pick<T>(_ from: [T]) -> T { from.randomElement(using: &dice)! }
  func note(_ what: String) { trail.append("\(Int(Time.now * 1000) % 1_000_000_000): \(what)") }

  func mayEnd() -> Bool {
    if Hub.ended { return false }
    if endsIn >= 0 {
      endsIn -= 1
      if endsIn < 0 { Hub.ended = true }
    }
    return !Hub.ended
  }

  func core(_ account: Int) -> Core {
    if let core = cores[account] { return core }
    let core = Core()
    core.hub = { [self] target, number in
      if let out = signedOutAt, Hub.started > out { wrong = "sent after the sign-out" }
      if full { throw YoError.Save(message: "Full") }
      if clockWrong { throw YoError.Clock }
      guard network else {
        if Int.random(in: 0..<3, using: &dice) == 0 {
          guard mayEnd() else { throw YoError.Closed }
          return false
        }
        throw YoError.Network
      }
      if replaced { throw YoError.Replaced }
      switch hub {
      case .refuses: throw YoError.Refused(status: 400)
      case .busy: throw YoError.Refused(status: 503)
      case .limit: throw YoError.Refused(status: 429)
      case .notOnYo, .blocked:
        if case .contact = target { refused.insert(number) }  // a group's is kept for a tap
        throw hub == .blocked ? YoError.Blocked : YoError.NotOnYo
      case .takes: break
      }
      guard mayEnd() else { throw YoError.Closed }
      arrived.append((account, number))
      note("arrived \(number.prefix(4))")
      _ = mayEnd()
      return true
    }
    core.delivers = { [self, unowned core] in
      guard network, hub == .takes, !clockWrong, !full else { return }
      if replaced { throw YoError.Replaced }
      arrived += core.outbox.map { (account, $0) }
      core.outbox = []
      _ = mayEnd()
    }
    cores[account] = core
    return core
  }

  /// Yo starts, with what the disk has.
  func start() {
    Hub.ended = false
    Problems.shared.standing = nil
    endsIn = -1
    recent = []
    promised = []
    signedOutAt = nil
    Kept.disk.values = Kept.disk.saved
    inbox = Inbox()
    accounts = AccountStore(YoClient(core: core(account ?? 0)))
    if account == nil { (accounts.client, accounts.account) = (nil, nil) } else { accounts.account = .init(userID: Data("\(account!)".utf8)) }
    let (inbox, accounts) = (inbox, accounts)
    inbox.keptEnded = { [self] friend, words in told(friend, words) }
    accounts.opens = { [self] in
      guard let closed = accounts.client else { return false }
      if !closed.closed { return true }
      accounts.client = nil
      let core = closed.core
      try? await Time.sleep(for: .milliseconds(Int.random(in: 1...400, using: &dice)))
      guard accounts.account != nil, accounts.client == nil else { return false }
      if !reopens || Int.random(in: 0..<3, using: &dice) == 0 && !settling {
        accounts.client = closed
        return false
      }
      accounts.client = YoClient(core: core)
      // The app sees it open, or not: it closed and opened within one look.
      if Bool.random(using: &dice) { inbox.resendKept(from: true, accounts: accounts, friends: friends) }
      return true
    }
    accounts.signOut = { [self] client in if client === self.accounts.client { signOut() } }
    if account != nil { inbox.resendKept(from: true, accounts: accounts, friends: friends) }
    note("Yo starts")
  }
  var settling = false

  func signOut() {
    note("signed out")
    let client = accounts.client
    (accounts.client, accounts.account) = (nil, nil)
    signedOutAt = Time.now
    inbox.forgetMedia()
    account = nil
    // The hub is told first: open meanwhile.
    Task {
      try? await Time.sleep(for: .milliseconds(Int.random(in: 1...10_000, using: &dice)))
      client?.closed = true
    }
  }

  /// Yo ends here: what does not ask for a tap is on the disk, but for the last half second.
  func end() throws {
    let young = recent.count { Time.now - $0 <= 0.6 }
    if let account {
      let there = Inbox.numbersOnDisk(of: Data("\(account)".utf8))
      let taken = Set(core(account).taken)
      let lost = inbox.keptNow.filter { !there.contains($0.number) && !taken.contains($0.number) }
      if let lost = lost.first(where: { promised.contains($0.number) }) { throw Wrong(what: "\(lost.number.prefix(4)) waits, and is not on the disk") }
      let missing = tapped - over.union(there).union(core(account).outbox).count - gone
      if missing > young + lost.count { throw Wrong(what: "\(missing) of \(tapped) gone with Yo, \(young) just tapped, \(lost.count) told") }
      gone += max(0, missing)
    }
    note("Yo ended")
    Hub.ended = true
  }
  func ending() async throws {
    try end()
    await Time.calm()
    Time.endAll()
    await Time.calm()
  }
  /// At the friend, or told why not.
  var over: Set<String> { refused.union(arrived.filter { $0.account == account }.map(\.number)) }
  var ended: Int { account == nil ? 0 : over.count }

  func pass(_ seconds: Double) async throws {
    if await Time.pass(seconds, stop: { Hub.ended }) {
      try await ending()
      Time.now += Double.random(in: 0...7200, using: &dice)
      start()
      await Time.calm()
    }
    if let wrong { throw Wrong(what: wrong) }
    let numbers = arrived.map(\.number)
    if Set(numbers).count != numbers.count { throw Wrong(what: "twice") }
    if account != nil, ended > tapped { throw Wrong(what: "\(tapped) tapped, \(ended) ended") }
  }

  func step() async throws {
    switch Int.random(in: 0..<24, using: &dice) {
    case 0...6:
      guard account != nil else { break }
      for _ in 0..<Int.random(in: 1...3, using: &dice) {
        let friend = pick(friends.all)
        if inbox.unsentBars.contains(friend.key) {  // the list: what waits for a tap goes, no new one
          inbox.resume(accounts: accounts, friends: friends)
          continue
        }
        tapped += 1
        if Stats.lastSent(to: friend.name) != nil { recent.append(Time.now) }  // a first one is on the disk at once
        note("tap \(friend.name)")
        let (inbox, accounts) = (inbox, accounts)
        Task { [self] in
          let words = await inbox.send(to: friend, accounts: accounts, friends: friends)
          told(friend, words)
        }
      }
    case 7: if account != nil { inbox.resume(accounts: accounts, friends: friends) }
    case 8, 9:
      network.toggle()
      if network { inbox.reconnect() }
    case 10: inbox.reconnect()
    case 11: endsIn = Int.random(in: 0..<9, using: &dice)
    case 12:
      try await ending()
      Time.now += pick([0, 5, 7200])
      start()
    case 13, 14: accounts.client?.closed = true
    case 15: if let account { core(account).unreadable.toggle() }
    case 16:
      full.toggle()
      Disk.error = full ? Disk.noRoom : nil
    case 17:
      clockWrong.toggle()
      Time.off = clockWrong ? Double(Int.random(in: -9...9, using: &dice)) * 86_400 : 0
    case 18: hub = pick(Says.allCases)
    case 19: hub = .takes
    case 20:
      guard Int.random(in: 0..<4, using: &dice) == 0 else { break }
      if account == nil {
        // Another one: what Yo's end in the sign-out left on the disk is never its.
        last += 1
        let next = last
        await Time.calm()
        Time.endAll()
        cores[next] = nil
        (account, tapped, gone) = (next, 0, 0)
        arrived = []
        refused = []
        start()
      } else if Bool.random(using: &dice) { signOut() } else { replaced = true }
    case 21: try await pass(Double.random(in: 0.5...20, using: &dice) * 3600)
    default: break
    }
    if account == nil { replaced = false }
    try await pass(pick([0, 0.003, 0.1, 0.7, 5, 40]))
  }

  func settle() async throws {
    // Offline: tried, but never in a loop.
    (network, replaced, endsIn) = (false, false, -1)
    try await pass(200)
    let asked = cores.values.reduce(0) { $0 + $1.asked }
    try await pass(3600)
    let more = cores.values.reduce(0) { $0 + $1.asked } - asked
    if more > 40 * 120 { throw Wrong(what: "\(more) tries in an hour offline") }
    // All is well again.
    (full, clockWrong, hub, network, settling) = (false, false, .takes, true, true)
    Disk.error = nil
    Time.off = 0
    for core in cores.values { core.unreadable = false }
    inbox.reconnect()
    try await pass(200)
    guard let account else {
      if !inbox.keptNow.isEmpty { throw Wrong(what: "kept after the sign-out") }
      return
    }
    if let waits = inbox.keptNow.first(where: { !$0.asks }) { throw Wrong(what: "\(waits.number.prefix(4)) waits still") }
    if !core(account).outbox.isEmpty { throw Wrong(what: "the core has it still") }
    if let said = Problems.shared.standing, Problems.ofPhone(said) { throw Wrong(what: "the banner stays: \(said)") }
    inbox.resume(accounts: accounts, friends: friends)
    try await pass(200)
    if !inbox.keptNow.isEmpty { throw Wrong(what: "\"Not Sent\" tapped, and it does not go") }
    if !(tapped - gone...tapped).contains(ended) { throw Wrong(what: "\(tapped) tapped, \(ended) ended, \(gone) may be gone") }
  }

  /// False: some went wrong.
  static func main() async -> Bool {
    let set = ProcessInfo.processInfo.environment
    let first = set["YO_SEED"].flatMap(UInt64.init) ?? UInt64.random(in: 1...1_000_000_000)
    let runs = set["YO_RUNS"].flatMap(UInt64.init) ?? 400
    print("list-send: random runs, seeds \(first) to \(first + runs - 1)")
    var bad: [String] = []
    // 133147535: one that asks (no room for it) beside one that waits with the core.
    for seed in [133_147_535] + Array(first..<first + runs) {
      let fuzz = Fuzz(seed)
      do {
        for _ in 0..<Int.random(in: 5..<40, using: &fuzz.dice) { try await fuzz.step() }
        try await fuzz.settle()
      } catch {
        bad.append("seed \(seed): \((error as? Wrong)?.what ?? "\(error)")\n   " + fuzz.trail.suffix(set["YO_TRAIL"].flatMap(Int.init) ?? 14).joined(separator: "\n   "))
      }
      await Time.calm()
    }
    guard !bad.isEmpty else { return true }
    print("FAILED \(bad.count) of \(runs), the first:\n" + bad.prefix(3).joined(separator: "\n"))
    return false
  }
}
