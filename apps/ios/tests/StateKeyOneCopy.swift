// The update from 1.0.3's layout to one State Key copy (StateKeyOneCopy), over a keychain in memory that can fail and
// "kill" the app between any two calls. Run by state-key-one-copy.sh.
import Foundation

struct Killed: Error {}

/// The keychain as 1.0.3 left it, and what the extensions noted. `failAt`: the n-th keychain call throws (the app
/// killed there, or the keychain not answering).
final class Keychain1_0_3: StateKeySlots {
  var groupKey: Data?
  var ownKey: Data?
  var seen: [String: String] = [:]
  var calls = 0
  var failAt: Int?
  var addTakes = true

  init(group: Data?, own: Data?) {
    groupKey = group
    ownKey = own
  }

  private func call() throws {
    calls += 1
    if calls == failAt { throw Killed() }
  }

  func group() throws -> Data? { try call(); return groupKey }
  func own() throws -> Data? { try call(); return ownKey }
  func addGroup(_ key: Data) throws {
    try call()
    if groupKey == nil, addTakes { groupKey = key }
  }
  func deleteOwn() throws { try call(); ownKey = nil }
  func seenByExtensions() -> [String: String] { seen }
}

func fingerprint(_ key: Data) -> String { key.map { String(format: "%02x", $0) }.joined() }
func check(_ ok: Bool, _ what: String, line: Int = #line) {
  if !ok {
    print("FAIL line \(line): \(what)")
    exit(1)
  }
}

let key = Data(repeating: 7, count: 32)
let other = Data(repeating: 9, count: 32)
let run = { (k: Keychain1_0_3) in StateKeyOneCopy.run(k, fingerprint: fingerprint) }

// 1.0.3 as most installs are: the state in the group, its key there, the app's own copy beside it (left by the move
// into the group). Nothing to prepare; no extension has read the group's key yet: nothing goes.
var k = Keychain1_0_3(group: key, own: key)
check(!StateKeyOneCopy.prepare(k), "nothing to copy before opening")
check(run(k) == .waitingForExtension, "waits for the notification service")
check(k.ownKey == key && k.groupKey == key, "both kept while waiting")
// The share sheet or the controls alone do not count: the notification service must have read it.
k.seen = ["YoShare": fingerprint(key), "YoControls": fingerprint(key)]
check(run(k) == .waitingForExtension, "the share sheet alone does not count")
check(k.ownKey == key, "kept")
// The notification service read another key (an older account): not this one, nothing goes.
k.seen = ["YoNotify": fingerprint(other)]
check(run(k) == .waitingForExtension, "another key's read does not count")
check(k.ownKey == key, "kept")
// The notification service opened the state with the group's key: the own copy goes; again changes nothing.
k.seen = ["YoNotify": fingerprint(key)]
check(run(k) == .done, "done once the notification service read it")
check(k.ownKey == nil && k.groupKey == key, "only the group's copy left")
let calls = k.calls
check(run(k) == .done, "idempotent")
check(k.calls == calls + 1, "one keychain read once done")
check(k.groupKey == key, "the group's never touched")

// Killed (or the keychain not answering) at every single call of a run: nothing lost, the next start finishes.
for failAt in 1...4 {
  k = Keychain1_0_3(group: key, own: key)
  k.seen = ["YoNotify": fingerprint(key)]
  k.failAt = failAt
  let first = run(k)
  check(k.groupKey == key, "the group's kept when killed at call \(failAt)")
  check(first == .notNow || first == .done, "killed at call \(failAt): \(first)")
  k.failAt = nil
  check(run(k) == .done, "the next start finishes after call \(failAt)")
  check(k.ownKey == nil && k.groupKey == key, "one copy after call \(failAt)")
}

// A move into the group cut off before it wrote the key there: before the app opens its state, the own copy goes
// into the group (nothing deleted), then the same steps as above.
k = Keychain1_0_3(group: nil, own: key)
check(run(k) == .noGroupCopy, "nothing deleted without a group copy")
check(StateKeyOneCopy.prepare(k), "copied into the group before opening")
check(k.groupKey == key && k.ownKey == key, "both after the copy")
check(!StateKeyOneCopy.prepare(k), "copied once")
check(run(k) == .waitingForExtension, "then waits")
k.seen = ["YoNotify": fingerprint(key)]
check(run(k) == .done, "then done")
check(k.ownKey == nil && k.groupKey == key, "one copy")
// Killed in the middle of the copy: nothing lost, the next start copies.
for failAt in 1...4 {
  k = Keychain1_0_3(group: nil, own: key)
  k.failAt = failAt
  _ = StateKeyOneCopy.prepare(k)
  check(k.ownKey == key, "own kept when the copy was cut at call \(failAt)")
  k.failAt = nil
  _ = StateKeyOneCopy.prepare(k)
  check(k.groupKey == key && k.ownKey == key, "copied at the next start after call \(failAt)")
}
// The keychain did not take the copy: the own copy stays, nothing deleted.
k = Keychain1_0_3(group: nil, own: key)
k.addTakes = false
check(!StateKeyOneCopy.prepare(k), "a copy not taken")
check(run(k) == .noGroupCopy && k.ownKey == key && k.groupKey == nil, "own kept")

// The group holds a key of its own and the app's own copy is another one (it may still open something sealed before
// the group had a key: an old state, media manifests): it stays, whatever the extensions read; the group's is never
// replaced.
k = Keychain1_0_3(group: key, own: other)
k.seen = ["YoNotify": fingerprint(key)]
check(!StateKeyOneCopy.prepare(k), "a group copy is never replaced")
for _ in 0..<2 {
  check(run(k) == .keptAnotherKey, "another key stays")
  check(k.ownKey == other && k.groupKey == key, "both untouched")
}
k.seen = ["YoNotify": fingerprint(other)]
check(run(k) == .keptAnotherKey && k.ownKey == other, "even when an extension noted the own one")

// An install from 1.1 on (or one already done): nothing to do, one read.
k = Keychain1_0_3(group: key, own: nil)
check(!StateKeyOneCopy.prepare(k) && run(k) == .done, "nothing to do")
check(k.calls == 2, "one read each")
k = Keychain1_0_3(group: nil, own: nil)
check(!StateKeyOneCopy.prepare(k) && run(k) == .done, "no key at all")
check(k.groupKey == nil, "no key made")

print("state key one copy: ok")
