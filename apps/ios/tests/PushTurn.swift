// The push token at the hub (PushTurn.swift): whatever runs at once, the hub ends with the last valid one, and a
// renewal says whether it registered.

func check(_ ok: Bool, _ what: String) { if !ok { fatalError(what) } }

struct Offline: Error {}

/// APNs and a hub that answers when it is let: what it is sent counts as taken when it answers.
@MainActor final class World {
  var token: String? = "t1"
  var hub: String?
  var asked: [String] = []
  var open: Set<String> = []
  var refuses = false
  let turn = PushTurn()

  func put(_ token: String) async throws {
    asked.append(token)
    while !open.contains(token) { await Task.yield() }
    if refuses { throw Offline() }
    hub = token
  }

  func until(_ what: () -> Bool) async { while !what() { await Task.yield() } }
  func settle() async { for _ in 0..<200 { await Task.yield() } }
}

@main struct Checks {
  @MainActor static func main() async throws {
    // A send of the token of before still under way when APNs gives a new one, sent as well (a renewal, the app's own).
    var w = World()
    let old = Task { [w] in try await w.turn.deliver({ w.token }, w.put) }
    await w.until { w.asked == ["t1"] }
    w.token = "t2"
    w.open = ["t2"]
    let new = Task { [w] in try await w.turn.deliver({ w.token }, w.put) }
    await w.settle()
    w.open = ["t1", "t2"]
    let took = try await old.value
    _ = try await new.value
    check(w.hub == "t2", "the token of before must not end at the hub: \(w.asked)")
    check(took == "t2", "the send goes on with the token there is now")

    // Waiting for its turn, a send reads the token when it comes, not before.
    w = World()
    let first = Task { [w] in try await w.turn.deliver({ w.token }, w.put) }
    await w.until { !w.asked.isEmpty }
    let second = Task { [w] in try await w.turn.deliver({ w.token == w.hub ? nil : w.token }, w.put) }
    await w.settle()
    check(w.asked == ["t1"], "one at a time")
    w.open = ["t1"]
    _ = try await first.value
    let nothing = try await second.value
    check(nothing == nil && w.asked == ["t1"], "taken meanwhile: not sent again")

    // One that fails lets the next go.
    w = World()
    w.open = ["t1"]
    w.refuses = true
    do { _ = try await w.turn.deliver({ w.token }, w.put); check(false, "must throw") } catch is Offline {}
    w.refuses = false
    let after = try await w.turn.deliver({ w.token }, w.put)
    check(after == "t1" && w.hub == "t1", "the turn is free after a failure")

    // A second renewal while one runs registers nothing and says so.
    w = World()
    let renewal = Task { [w] in try await w.turn.renew { try await w.turn.deliver({ w.token }, w.put) != nil } }
    await w.until { !w.asked.isEmpty }
    check(w.turn.renewing, "renewing")
    let twice = try await w.turn.renew { try await w.turn.deliver({ w.token }, w.put) != nil }
    check(!twice, "a second tap is not Done")
    w.open = ["t1"]
    let done = try await renewal.value
    check(done && w.asked == ["t1"] && !w.turn.renewing, "the first one is")

    // Without an account or a token it is not done either; a failure ends the renewal.
    let none = try await w.turn.renew { false }
    check(!none, "nothing registered: not Done")
    do { _ = try await w.turn.renew { throw Offline() }; check(false, "must throw") } catch is Offline {}
    check(!w.turn.renewing, "a failed renewal has ended")
    print("PushTurn: one registration at a time, the last valid token ends at the hub, Done only for a registration passed")
  }
}
