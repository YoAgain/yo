import Foundation

func check(_ ok: Bool, _ what: String) { if !ok { print("FAILED: " + what); exit(1) } }
let ask = "GET /v1/certificate"
OuterSends.note(ask, node: true, status: 0, failure: "NSURLErrorDomain -1001", seconds: 12, at: 100)
OuterSends.note(ask, node: false, status: 200, failure: nil, seconds: 0.2, at: 100.3)
check(OuterSends.take(ask) == "sends 2: node NSURLErrorDomain -1001 after 10 s or more, hub 200 after under 1 s", "both sends")
check(OuterSends.take(ask).isEmpty, "told once")
OuterSends.note("GET /v1/inbox?wait=25", node: true, status: 200, failure: nil, seconds: 2)
OuterSends.note(ask, node: false, status: 200, failure: nil, seconds: 2)
check(OuterSends.take(ask) == "sends 1: hub 200 after under 10 s", "another request before is not counted")
OuterSends.note("GET /v1/secret-id", node: false, status: 0, failure: nil, seconds: 0)
check(OuterSends.take(ask).isEmpty, "another one is never told")
OuterSends.note(ask, node: true, status: 0, failure: nil, seconds: 1, at: 200)
OuterSends.note(ask, node: false, status: 200, failure: nil, seconds: 1, at: 205)
check(OuterSends.take(ask) == "sends 1: hub 200 after under 10 s", "tried again later: a request of its own")
for _ in 0..<50 { OuterSends.note(ask, node: false, status: 503, failure: nil, seconds: 0) }
let many = OuterSends.take(ask)
check(many.hasPrefix("sends 6") && many.count < 300 && !many.contains("/v1"), "bounded, no path")
print("outer-sends: ok")
