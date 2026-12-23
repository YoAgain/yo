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

print("ok")
