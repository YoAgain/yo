// Invite links: https://justyo.co/NAME (universal link; justyo.co's association file sends one path part, not its own
// pages, to the app) and yo://NAME (the website's "Open in Yo", where a universal link does not fire) add NAME as a
// friend. The name is persisted until the list can add it, also
// through onboarding; a link to one's own name is dropped.
import Foundation
import Observation
import YoCore

@MainActor @Observable
final class Invite {
  static let shared = Invite()

  private static let key = "invite.pending"

  var pending: String? = UserDefaults.standard.string(forKey: key) {
    didSet { UserDefaults.standard.set(pending, forKey: Self.key) }
  }

  func open(_ url: URL) {
    if let code = Self.code(in: url) { pending = code }
  }

  func signedIn(as username: String) {
    if let pending, Username.skeleton(Self.name(of: pending)) == Username.skeleton(username) { self.pending = nil }
  }

  /// The name in yo://NAME or justyo.co/NAME, cleaned as a username; nil for other sites and justyo.co's own pages.
  /// justyo.co's own one-part pages, never an invite (as the site's apple-app-site-association excludes them).
  nonisolated static let sitePages: Set<String> = ["privacy", "security", "terms", "legal", "faq", "support", "services", "cli"]

  nonisolated static func name(in url: URL) -> String? {
    let parts = url.pathComponents.filter { $0 != "/" }  // percent-decoded
    let host = url.host()?.lowercased()
    if Connect.link(url) { return nil }
    let raw: String?
    switch url.scheme?.lowercased() {
    case "yo": raw = url.host(percentEncoded: false)
    case "https", "http": raw = host == "justyo.co" || host == "www.justyo.co" ? parts.first : nil
    default: raw = nil
    }
    guard let raw, !sitePages.contains(raw.lowercased()) else { return nil }
    let name = Username.clean(raw)
    return usernameValid(name: name) ? name : nil  // "1abc" is a name, "404" none
  }

  /// An invite as kept and handed on: the name, and the mark of its account key if its code has one ("Anna#k=…", Oy
  /// spec 2.3; no name has a "#"). A code of before is the name alone.
  nonisolated static func code(in url: URL) -> String? {
    guard let name = name(in: url) else { return nil }
    guard let mark = url.fragment(percentEncoded: false).flatMap(mark(in:)) else { return name }
    return "\(name)#k=\(mark)"
  }

  nonisolated static func name(of code: String) -> String { String(code.prefix { $0 != "#" }) }

  nonisolated static func mark(of code: String) -> String? {
    code.firstIndex(of: "#").flatMap { mark(in: String(code[code.index(after: $0)...])) }
  }

  private nonisolated static func mark(in fragment: String) -> String? {
    guard fragment.hasPrefix("k=") else { return nil }
    let mark = fragment.dropFirst(2)
    let isMark = mark.utf8.count == 22 && mark.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
    return isMark ? String(mark) : nil
  }

  /// The own code's link: with the mark of the account key, which a browser never sends and a Yo of before skips.
  nonisolated static func link(for username: String, mark: String?) -> String {
    link(for: username).absoluteString + (mark.map { "#k=\($0)" } ?? "")
  }

  nonisolated static func link(for username: String) -> URL {
    let path = username.addingPercentEncoding(withAllowedCharacters: CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")) ?? ""
    return URL(string: "https://justyo.co/\(path)") ?? URL(string: "https://justyo.co")!
  }
}
