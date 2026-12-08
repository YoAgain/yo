import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// `Yo-App` on the wire (Shared/OuterApp.swift): never on a wrapped request or a ticket transfer, so the TLS proxy sees
// no app or version there; direct requests, which the hub reads by it, keep it. Checked on the URLRequest as
// Hub.swift's transport builds it: the hints' headers first, then `OuterApp.name`.
let wire = "yo/ios/202612081200 1.1.0"

func outer(_ method: String, _ path: String, headers: [(String, String)] = []) -> URLRequest {
  var request = URLRequest(url: URL(string: "https://hub.example" + path)!)
  request.httpMethod = method
  for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
  OuterApp.name(&request, path: path, wire: wire)
  return request
}

for (method, path) in [("POST", "/v1/ohttp"), ("PUT", "/v1/blobs/t/AAAA"), ("GET", "/v1/blobs/t/AAAA")] {
  precondition(outer(method, path).value(forHTTPHeaderField: "Yo-App") == nil, "outer Yo-App on \(path)")
  // Not even one a caller's headers carried.
  let carried = outer(method, path, headers: [("Yo-App", wire)])
  precondition(carried.value(forHTTPHeaderField: "Yo-App") == nil, "carried Yo-App on \(path)")
  precondition(carried.allHTTPHeaderFields?.keys.contains { $0.lowercased() == "yo-app" } != true, "\(path)")
}
for path in ["/.well-known/yo-hub", "/.well-known/yo-ohttp", "/v1/help/messages", "/v1/help/crash", "/v1/inbox?wait=0",
  "/v1/blobs/AAAA", "/v1/ohttpx"]
{
  precondition(outer("GET", path).value(forHTTPHeaderField: "Yo-App") == wire, "no Yo-App on \(path)")
}
print("outer Yo-App: ok")
