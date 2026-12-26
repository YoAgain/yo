import Foundation

// What the core throws, without the Rust FFI.
enum YoError: Error, Equatable { case Refused(status: UInt16), Network, Replaced, Protocol(message: String) }

func check(_ ok: Bool, _ what: String) {
  if !ok {
    print("FAILED: \(what)")
    exit(1)
  }
}

/// Removes device 2; `after` is what the hub lists when asked anew (nil: it cannot be reached).
@MainActor func removal(_ error: YoError?, after: [UInt8]?) async -> (now: [UInt8]?, error: YoError?, asked: Int) {
  var asked = 0
  do {
    let now = try await deviceRemoved(
      2, remove: { if let error { throw error } },
      reload: { () -> [UInt8] in
        asked += 1
        guard let after else { throw YoError.Network }
        return after
      }, numbers: { $0 })
    return (now, nil, asked)
  } catch { return (nil, error as? YoError, asked) }
}

// 1. Taken out now.
var went = await removal(nil, after: [1])
check(went.now == nil && went.error == nil && went.asked == 0, "taken out: no error")

// 2. Gone already, as after a removal whose answer was lost: taken out, and the list as the hub has it.
went = await removal(.Refused(status: 404), after: [1, 3])
check(went.error == nil, "gone already: no error")
check(went.now == [1, 3], "gone already: the list anew")

// 3. A 404 for something else, the device still there: the error.
went = await removal(.Refused(status: 404), after: [1, 2])
check(went.now == nil && went.error == .Refused(status: 404), "still there: the error")

// 4. A 404, and the list cannot be had: not said to be gone.
went = await removal(.Refused(status: 404), after: nil)
check(went.now == nil && went.error == .Network, "not known: the error")

// 5. Every other error stays one, whatever the hub lists.
let others: [YoError] =
  [400, 401, 403, 409, 410, 426, 429, 500, 503].map { .Refused(status: $0) } + [
    .Network, .Replaced, .Protocol(message: "device number"),
  ]
for error in others {
  went = await removal(error, after: [1])
  check(went.now == nil && went.error == error && went.asked == 0, "\(error): the error")
}

// 6. A new device in place of another: nothing goes for a code that is over or cannot be asked about.
@MainActor final class Link {
  var pick: UInt8? = 2
  var steps: [String] = []
  func tried(check checked: YoError? = nil, remove: YoError? = nil, approve: YoError? = nil) async -> (Bool?, YoError?) {
    steps = []
    func step(_ name: String, _ error: YoError?) throws {
      steps.append(name)
      if let error { throw error }
    }
    do {
      let linked = try await linkedMakingRoom(
        replacing: pick, check: { try step("check", checked) }, remove: { try step("remove \($0)", remove) },
        freed: { pick = nil }, approve: { try step("approve", approve) })
      return (linked, nil)
    } catch { return (nil, error as? YoError) }
  }
}
for status: UInt16 in [404, 409] {
  let link = Link()
  let over = await link.tried(check: .Refused(status: status))
  check(over == (false, nil) && link.steps == ["check"] && link.pick == 2, "\(status): code over, nothing removed")
}
for error in [YoError.Network, .Refused(status: 429), .Refused(status: 503)] {
  let link = Link()
  let unknown = await link.tried(check: error)
  check(unknown == (nil, error) && link.steps == ["check"] && link.pick == 2, "\(error): not known, nothing removed")
}
var link = Link()
var tried = await link.tried()
check(tried == (true, nil) && link.steps == ["check", "remove 2", "approve"], "checked, removed, linked")
link = Link()
tried = await link.tried(remove: .Refused(status: 404))
check(tried == (nil, .Refused(status: 404)) && link.pick == 2, "a removal refused says nothing about the code")
// The code dies between the check and the approval, or the connection does: the next try removes no second one.
for (error, said) in [(YoError.Refused(status: 404), (false, nil)), (.Network, (nil, .Network))] as [(YoError, (Bool?, YoError?))] {
  link = Link()
  tried = await link.tried(approve: error)
  check(tried == said && link.steps == ["check", "remove 2", "approve"] && link.pick == nil, "\(error): gone after the check")
  tried = await link.tried()
  check(tried == (true, nil) && link.steps == ["approve"], "\(error): no second one removed")
}

print("ok")
