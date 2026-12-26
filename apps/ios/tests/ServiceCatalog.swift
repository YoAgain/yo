import Foundation

func check(_ ok: Bool, _ what: String) { guard ok else { fatalError(what) } }
func read(_ raw: String, tests: Bool = false) -> [ServiceEntry]? { ServiceCatalog.decode(Data(raw.utf8), includeTests: tests) }
func entry(_ name: String, bridge: String = "null", about: String = "x") -> String {
  #"{"name":"\#(name)","about":"\#(about)","bridge":\#(bridge),"logo":null}"#
}
func list(_ entries: String...) -> [ServiceEntry]? { read("[" + entries.joined(separator: ",") + "]") }

// As api.justyo.app answers.
let live = #"""
  [{"about":"Connects Yo with IFTTT.","bridge":{"help_url":"https://ifttt.ai/yo","return_url":"https://ifttt.com/channels/yo/authorize"},"group":"partner","logo":"/services/ifttt.png?v=1f7f3249","name":"IFTTT"},
  {"about":"Sends back what you send.","bridge":null,"group":"yo","logo":null,"name":"PING"},
  {"about":"Sends back what you send (for tests).","bridge":null,"group":"yo","logo":null,"name":"PINGTEST"}]
  """#
check(read(live)?.map(\.name) == ["IFTTT", "PING"], "the live catalog, without the test bot")
check(read(live, tests: true)?.count == 3, "Yo Dev has the test bot")
check(read(live)?.map(\.bridge) == [true, false], "a bridge and a bot")

check(
  list("7", "null", #"{"about":"no name","bridge":null}"#, #"{"name":7,"bridge":null}"#,
    #"{"name":"PING","about":7,"bridge":null,"new":{"a":[1]}}"#) == [ServiceEntry(name: "PING", bridge: false)],
  "one bad entry never takes the others")
check(list(entry("A", bridge: "true"), entry("B", bridge: #""x""#), #"{"name":"C","about":"x"}"#) == nil, "a later kind is no bot")
for raw in ["", "[]", "{}", #"{"services":[]}"#, "<html>", "["] { check(read(raw) == nil, "no catalog: \(raw)") }
check(read("[" + entry("PING") + "," + String(repeating: " ", count: ServiceCatalog.maxBytes) + entry("B") + "]") == nil, "too large")

// The third is with a Cyrillic letter.
check(
  list(entry("PING"), entry("ping"), entry("РING"), entry("P ING"), entry(""), entry(String(repeating: "A", count: 33)))?
    .map(\.name) == ["PING"], "only plain names, once")
check(read("[" + (0..<500).map { entry("BOT\($0)") }.joined(separator: ",") + "]")?.count == ServiceCatalog.maxEntries, "not too many")
check(ServiceCatalog.brief(" a\n\n b\u{202E}\u{0}c ") == "a b c", "one line")
check(ServiceCatalog.brief(String(repeating: "😀", count: 5000)).count == ServiceCatalog.maxAbout, "a short one")

func connected(_ user: String, _ name: String) -> ConnectedService {
  ConnectedService(user: user, name: name, phase: .connected, since: nil)
}
let catalog = [ServiceEntry(name: "IFTTT", bridge: true), ServiceEntry(name: "PING", bridge: false)]
// Two of one name (the service's account made anew), one taken out of the catalog, one a bot there now.
let all = [connected("1", "ifttt"), connected("2", "IFTTT"), connected("3", "GONE"), connected("4", "PING")]
let items = ServiceCatalog.bridgeItems(catalog: catalog, connections: all)
check(items.compactMap(\.connection?.user) == ["1", "2", "3", "4"], "every connection is shown")
check(Set(items.map(\.id)).count == items.count, "each row its own id")
check(ServiceCatalog.bridgeItems(catalog: [], connections: [connected("1", "IFTTT")]).count == 1, "without a catalog")
print("service catalog: ok")
