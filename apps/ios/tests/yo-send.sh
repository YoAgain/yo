#!/usr/bin/env bash
# A Yo from outside the app (YoSend in YoIntents.swift, LateYo, LateYoNotice) on Linux: what the island shows, what is
# told and what is sent when iOS ends the time in the middle of it, or the process. iOS's own parts are stubbed.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
shared="$here/../YoApp/Sources/YoApp/Shared"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cat > "$tmp/YoCore.swift" <<'SWIFT'
public protocol OneSend: AnyObject, Sendable {
  func take() -> Bool
  func putBack()
  func queued()
}
SWIFT
cat > "$tmp/UserNotifications.swift" <<'SWIFT'
import Foundation
public class UNMutableNotificationContent { public var title = "", body = "", sound: UNNotificationSound?; public init() {} }
public struct UNNotificationSound: Sendable { public static let `default` = UNNotificationSound() }
public class UNTimeIntervalNotificationTrigger { public init(timeInterval: TimeInterval, repeats: Bool) {} }
public struct UNNotificationRequest: @unchecked Sendable {
  public let identifier: String, content: UNMutableNotificationContent, trigger: UNTimeIntervalNotificationTrigger?
  public init(identifier: String, content: UNMutableNotificationContent, trigger: UNTimeIntervalNotificationTrigger?) {
    (self.identifier, self.content, self.trigger) = (identifier, content, trigger)
  }
}
public final class UNUserNotificationCenter: @unchecked Sendable {
  private static let center = UNUserNotificationCenter()
  public static func current() -> UNUserNotificationCenter { center }
  private let lock = NSLock()
  private var all: [String: UNNotificationRequest] = [:]
  public var requests: [UNNotificationRequest] { lock.withLock { Array(all.values) } }
  public func add(_ request: UNNotificationRequest) async throws { lock.withLock { all[request.identifier] = request } }
  public func removePendingNotificationRequests(withIdentifiers ids: [String]) { lock.withLock { ids.forEach { all[$0] = nil } } }
  public func removeDeliveredNotifications(withIdentifiers ids: [String]) {}
}
SWIFT
for module in YoCore UserNotifications; do
  swiftc -module-cache-path "$tmp/modules" -swift-version 6 -emit-library -emit-module -module-name $module "$tmp/$module.swift" -o "$tmp/lib$module.so"
done
python3 -I - "$shared/YoIntents.swift" "$tmp/send.swift" <<'PY'
from pathlib import Path
import sys
source = Path(sys.argv[1]).read_text()
error = source.index('enum YoIntentError:')
Path(sys.argv[2]).write_text('import Foundation\nimport YoCore\n' + source[error:source.index('\n}\n', error) + 3]
  + source[source.index('enum YoSend {'):])
PY
cat > "$tmp/stubs.swift" <<'SWIFT'
import Foundation
import YoCore

enum YoError: Error { case Network(message: String), State, NotOnYo, Blocked, GroupEmpty, Outdated, Held, Unconfirmed, Replaced, Refused(status: Int) }
func retryLater(error: YoError) -> Bool { if case .Network = error { true } else { false } }
struct YoEvent: Sendable {}
enum Kind { case yo }
func sendTarget(to: String) -> String { to }
final class YoClient: @unchecked Sendable {
  /// What the core does with a tap.
  nonisolated(unsafe) static var once: (OneSend) throws -> [YoEvent]? = { _ in [] }
  func userId() -> String { "me" }
  func sendOnce(target: String, kind: Kind, once: OneSend) throws -> [YoEvent]? { try Self.once(once) }
  nonisolated(unsafe) static var plain: () throws -> Void = {}
  func send(target: String, kind: Kind) throws -> [YoEvent] { try Self.plain(); return [] }
  nonisolated(unsafe) static var waits = false
  func sendWaits(target: String) -> ProductWait? {
    Self.waits ? ProductWait(text: .waitingToSend, short: .waitingToSend, queued: true) : nil
  }
  func groups() throws -> [(id: String, name: String)] { [] }
}
enum Hub { static func bytes(_ id: String) -> Data? { Data(id.utf8) } }
let owner = Data("me".utf8).base64EncodedString()
let errSecInteractionNotAllowed: Int32 = -25308
enum Guest {
  enum Failure: Error { case noGroup, keychain(Int32), noAccount, busy, restore(Error) }
  static func opened(within: Double, timeout: Double) -> Result<YoClient, Failure> { .success(YoClient()) }
}
enum SharedAccess {
  nonisolated(unsafe) static var requestEnded = false
  static func isUnavailable(_ error: YoError) -> Bool { false }
  final class Lifetime: Sendable {
    func stop() { SharedAccess.requestEnded = true }
    func run<T>(_ work: () -> T) -> T { SharedAccess.requestEnded = false; return work() }
  }
}
enum CoreThreads {
  static func run<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T { work() }
  static func wait<T: Sendable>(_ work: @escaping @Sendable () -> T) -> T { work() }
}
struct Yos { }
enum ShareBridge {
  nonisolated(unsafe) static var container: URL?
  enum Friend { static func title(_ name: String, to: String) -> String { name } }
  static func yos(in: [YoEvent], name: (String) -> String, group: (String) -> String, requests: Int) -> [Yos] { [] }
  static func name(of: String, client: YoClient) -> String { "" }
  static func requests(of: YoClient, in: [YoEvent]) -> Int { 0 }
  static func noteLast(_: [Yos], client: YoClient) {}
  static func post(_: [Yos]) async {}
}
enum IntentSent {
  nonisolated(unsafe) static var notes: [Bool] = []
  /// When the last one's Yo began, as its note says.
  nonisolated(unsafe) static var began = Date.distantPast
  static func note(to: String, back: Bool, began: Date, at: Date = .now, waits: Bool = false) {
    notes.append(waits)
    self.began = began
  }
}
enum WidgetSent {
  nonisolated(unsafe) static var notes: [Bool] = []
  static func note(to: String, back: Bool, waits: Bool = false) { notes.append(waits) }
}
enum CountedErrors { static func record(domain: String, place: String, code: String, expected: Bool) {} }
enum Diagnostics { static func record(_: Error) {} }
enum YoSentAttributes { enum ContentState { enum Outcome { case sending, sent, failed } } }
enum YoSentActivity {
  final class Timing: Sendable { func mark(_: String) {} }
  struct Box: Sendable { let activity: Int?; init(_ activity: Int?) { self.activity = activity } }
  nonisolated(unsafe) static var allowed = true
  nonisolated(unsafe) static var shown: [YoSentAttributes.ContentState.Outcome] = []
  /// Runs as the island is first settled.
  nonisolated(unsafe) static var settling: (() -> Void)?
  static func start(name: String, color: Int?, back: Bool) async -> Int? { allowed ? 1 : nil }
  static func finish(_ activity: Int?, as outcome: YoSentAttributes.ContentState.Outcome) async { shown.append(outcome) }
  static func finishWaiting(_ activity: Int?, as outcome: YoSentAttributes.ContentState.Outcome) {
    shown.append(outcome)
    let now = settling
    settling = nil
    now?()
  }
}
extension ProcessInfo {
  /// iOS calls the block again, expired, while the first call still runs.
  nonisolated(unsafe) static var expire: () -> Void = {}
  func performExpiringActivity(withReason: String, using block: @escaping @Sendable (Bool) -> Void) {
    Self.expire = { block(true) }
    block(false)
  }
}
struct LocalizedStringResource: ExpressibleByStringInterpolation {
  init(stringLiteral: String) {}
  init(_: String.LocalizationValue) {}
}
extension String { struct LocalizationValue { init(_: String) {} } }
protocol CustomLocalizedStringResourceConvertible { var localizedStringResource: LocalizedStringResource { get } }
enum ProductText { case noAnswerYet, notSent, confirmNewKey, confirmKey, needsUpdate, waitingToSend }
enum ProductLanguage { case english }
func productText(text: ProductText, lang: ProductLanguage) -> String { "\(text)" }
struct ProductWait: Equatable { let text: ProductText, short: ProductText, queued: Bool }
func productWaitToSend() -> ProductWait { ProductWait(text: .waitingToSend, short: .waitingToSend, queued: true) }
/// As the core's (core/bindings/src/product.rs).
func productMediaWaitOf(error: YoError) -> ProductWait? { productWaitOf(error: error) }
func productWaitOf(error: YoError) -> ProductWait? {
  switch error {
  case .Held: ProductWait(text: .confirmNewKey, short: .confirmKey, queued: true)
  case .Unconfirmed: ProductWait(text: .confirmNewKey, short: .confirmKey, queued: false)
  case .Outdated: ProductWait(text: .needsUpdate, short: .needsUpdate, queued: true)
  default: nil
  }
}
SWIFT
cp "$here/YoSend.swift" "$tmp/main.swift"
swiftc -module-cache-path "$tmp/modules" -swift-version 6 -I "$tmp" -L "$tmp" -lYoCore -lUserNotifications \
  "$shared/Waits.swift" "$shared/LateYo.swift" "$shared/LateYoNotice.swift" "$tmp/send.swift" "$tmp/stubs.swift" "$tmp/main.swift" -o "$tmp/check"
LD_LIBRARY_PATH="$tmp${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" "$tmp/check"
