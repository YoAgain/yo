import Foundation

func check(_ ok: Bool, _ what: String, line: Int = #line) {
  guard ok else { print("FAILED line \(line): \(what)"); exit(1) }
}

// The trust's own verdict (SecTrustEvaluateWithError's OSStatus) for the hub's certificate.
let notTrusted = -67843  // errSecNotTrusted: a root this phone does not trust, as a network that intercepts TLS shows
let hostNameMismatch = -67602  // errSecHostNameMismatch: a certificate for another name

check(TLSRefusal(trustCode: notTrusted) == .foreignRoot, "foreign root")
check(TLSRefusal(trustCode: hostNameMismatch) == .wrongName, "wrong name")
check(TLSRefusal(trustCode: -67609) == .other(-67609), "another reason, by its code")
check(TLSRefusal(trustCode: nil) == .other(nil), "no reason given")

// A network's own root (a filter, a school's or company's WLAN, a portal): the phone's place, counted as expected.
// A certificate for another name, or any other reason, stays a problem.
check(TLSRefusal.foreignRoot.expected, "foreign root expected")
check(!TLSRefusal.wrongName.expected && !TLSRefusal.other(-67609).expected && !TLSRefusal.other(nil).expected,
  "the rest a problem")

// Counted by the reason with the URL error's code, the same for every route: one row a day, not one per route.
check(TLSRefusal.foreignRoot.code(NSURLErrorSecureConnectionFailed) == "-1200/foreignRoot", "code foreign root")
check(TLSRefusal.wrongName.code(NSURLErrorSecureConnectionFailed) == "-1200/wrongName", "code wrong name")
check(TLSRefusal.other(-67609).code(NSURLErrorServerCertificateUntrusted) == "-1202/other/-67609", "code other")
check(TLSRefusal.other(nil).code(NSURLErrorSecureConnectionFailed) == "-1200/other", "code other, none")
check(TLSRefusal.place == "HubTransport TLS", "one place for all routes")
print("tls refusal: ok")
