import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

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

func picture(_ logo: String?) -> String? { ServiceEntry(name: "A", bridge: true, logo: logo).logoURL?.absoluteString }
check(picture("/services/ifttt.png?v=1f7f3249") == "https://api.justyo.app/services/ifttt.png?v=1f7f3249", "its picture")
check(picture("/services/ping.png") == "https://api.justyo.app/services/ping.png", "without a mark")
for bad in [nil, "", "//evil.example/a.png", "https://evil.example/a.png", "/services/../a.png", "/a.png", "/services/a.svg",
  "@evil.example/services/a.png", "/services/a.png?u=1", "/services/a.png\n"]
{ check(picture(bad) == nil, "no picture: \(bad ?? "nil")") }

func page(_ help: String?) -> String { ServiceEntry(name: "IFTTT", bridge: true, help: help).connectURL.absoluteString }
for good in ["https://ifttt.ai/yo", "https://ifttt.com/yo", "https://justyo.co/p/how-to"] { check(page(good) == good, "a partner's page: \(good)") }
for bad in [nil, "", "http://ifttt.ai/yo", "https://evil.example/yo", "https://ifttt.ai.evil.example/yo", "https://ifttt.ai@evil.example/yo",
  "https://evil.example\\@ifttt.ai/yo", "https://ifttt.ai:8443/yo", "https://ifttt.ai/yo?to=evil", "javascript:alert(1)", "yo://services/x/connect",
  "intent://x#Intent;end", "https://ifttt.ai/yo\n"]
{ check(page(bad) == "https://justyo.co/p/services/ifttt", "justyo.co's own page instead: \(bad ?? "nil")") }

// Outside OHTTP: no account, app version or language on the wire.
let request = ServiceCatalog.request(URL(string: ServiceCatalog.base + "/services")!)
check(request.allHTTPHeaderFields == ["User-Agent": "Yo", "Accept-Language": "en"], "the request says nothing of who asks")
check(!request.httpShouldHandleCookies && request.httpMethod == "GET", "no cookies")

let now = Date(timeIntervalSince1970: 1_800_000_000)
check(ServiceCatalog.fresh(now, now: now) && ServiceCatalog.fresh(now - 3599, now: now), "asked at most once an hour")
check(!ServiceCatalog.fresh(now - 3600, now: now) && !ServiceCatalog.fresh(nil, now: now), "then again")
check(!ServiceCatalog.fresh(now + 5, now: now), "the clock set back")
print("service catalog: ok")
