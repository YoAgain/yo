import Foundation

// What the core throws, without the Rust FFI.
enum YoError: Error, Equatable { case Refused(status: UInt16), Network, Replaced, Protocol(message: String) }

func check(_ ok: Bool, _ what: String) {
  if !ok {
    print("FAILED: \(what)")
    exit(1)
  }
}

// A new device in place of another: nothing goes for a code that is over or cannot be asked about.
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
