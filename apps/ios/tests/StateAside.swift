// Run by state-aside.sh. A database here is a file that names its key.
import Foundation

enum Fail: Error { case state, busy, noTurn }
struct Phone {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent("state-aside-" + UUID().uuidString)
  var folder: URL { root.appendingPathComponent("yo-state-v3", isDirectory: true) }
  var aside: URL { root.appendingPathComponent("yo-state-aside", isDirectory: true) }
  var file: URL { folder.appendingPathComponent("tables.sqlite") }
  var kept: [URL] { (try? FileManager.default.contentsOfDirectory(at: aside, includingPropertiesForKeys: nil)) ?? [] }
  init(_ key: String?) throws {
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    guard let key else { return }
    try key.write(to: file, atomically: true, encoding: .utf8)
    try "log".write(to: folder.appendingPathComponent("tables.sqlite-wal"), atomically: true, encoding: .utf8)
  }
  func open(_ key: String) throws -> String {
    guard let made = try? String(contentsOf: file, encoding: .utf8) else {
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      try key.write(to: file, atomically: true, encoding: .utf8)
      return "new"
    }
    guard made == key else { throw Fail.state }
    return "old"
  }
  func register(
    _ key: String, stands: Bool = true, otherwise: Bool = false, turn: Bool = true, meanwhile: @escaping () throws -> Void = {},
    fails: Fail? = nil
  ) -> Result<String, any Error> {
    Result {
      try StateAside.open(
        folder, aside: aside, misfit: { if case Fail.state = $0 { true } else { false } }, keyStands: { stands },
        opensOtherwise: { otherwise },
        turn: { work in
          guard turn else { throw Fail.noTurn }
          try meanwhile()
          try work()
        },
        open: {
          if let fails { throw fails }
          return try open(key)
        })
    }
  }
}
func check(_ ok: Bool, _ what: String, line: Int = #line) {
  if !ok { print("FAIL line \(line): \(what)"); exit(1) }
}
func failed(_ result: Result<String, any Error>, _ why: Fail) -> Bool {
  if case .failure(let error as Fail) = result { error == why } else { false }
}

var p = try Phone("old key")
check((try? p.register("new key").get()) == "new", "a registration goes on with a new database")
check(p.kept.count == 1, "the old one is kept")
check((try? String(contentsOf: p.kept[0].appendingPathComponent("tables.sqlite"), encoding: .utf8)) == "old key", "as it was")
check(FileManager.default.fileExists(atPath: p.kept[0].appendingPathComponent("tables.sqlite-wal").path), "with its log")
check(!FileManager.default.fileExists(atPath: p.folder.appendingPathComponent("tables.sqlite-wal").path), "none left for the new one")
check((try? p.register("new key").get()) == "old" && p.kept.count == 1, "the new one stays")

p = try Phone("my key")
check((try? p.register("my key").get()) == "old" && p.kept.isEmpty, "one that opens is used")
p = try Phone(nil)
check((try? p.register("my key").get()) == "new" && p.kept.isEmpty, "none there")

for (what, result) in [
  ("the keychain does not give the same key again", { (p: Phone) in p.register("new key", stands: false) }),
  ("another key opens it, or that is not known", { $0.register("new key", otherwise: true) }),
] {
  p = try Phone("old key")
  check(failed(result(p), .state) && p.kept.isEmpty && (try? p.open("old key")) == "old", what)
}
p = try Phone("old key")
check(failed(p.register("new key", turn: false), .noTurn) && p.kept.isEmpty && (try? p.open("old key")) == "old", "no turn: later")
p = try Phone("old key")
check(failed(p.register("new key", fails: .busy), .busy) && p.kept.isEmpty && (try? p.open("old key")) == "old", "not readable now: later")
p = try Phone("old key")
let now = p
check((try? p.register("new key", meanwhile: { try "new key".write(to: now.file, atomically: true, encoding: .utf8) }).get()) == "old"
  && p.kept.isEmpty, "another process made the new one meanwhile: that one")
print("state-aside: ok")
