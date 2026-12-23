#!/usr/bin/env bash
# "Not Delivered" (List/Undelivered.swift) on Linux: the note stays its account's, however the account goes, and is never
# read or written on the main thread. The core and the app are stubbed.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cat > "$tmp/YoCore.swift" <<'SWIFT'
import Foundation

public enum MessageKind: Sendable { case yo }
public enum YoEvent: Sendable { case notSent(user: String), sent(user: String, sentAtMs: UInt64, kind: MessageKind), other }
public struct QueuedAgain: Sendable {}
public protocol UndeliveredFile: AnyObject, Sendable { func write(kept: Data) -> Bool }
/// Set on the main queue: on Linux the main actor need not be on the thread `Thread.isMainThread` means.
public let onMain = DispatchSpecificKey<Bool>()
func offMain() { precondition(DispatchQueue.getSpecific(key: onMain) == nil, "on the main thread") }
public final class YoClient: Sendable {
  let user: String
  /// Held through a step of the core.
  public let step = NSLock()
  public init(_ user: String) { self.user = user }
  public func userId() -> String {
    offMain()
    return step.withLock { user }
  }
}
/// The core's: its file is the account and the users. `midway` runs once in `took`, before it writes.
public final class YoUndelivered: @unchecked Sendable {
  nonisolated(unsafe) public static var midway: (() -> Void)?
  /// When what is kept was sent, all of it.
  public static let at: UInt64 = 1_000_000
  private let lock = NSLock()
  private var kept: [String]
  private let of: String
  private let file: UndeliveredFile
  public init(saved: Data?, of: String, file: UndeliveredFile, nowMs: UInt64) {
    offMain()
    let parts = String(decoding: saved ?? Data(), as: UTF8.self).split(separator: ":").map(String.init)
    kept = parts.count == 2 && parts[0] == of ? parts[1].split(separator: ",").map(String.init) : []
    (self.of, self.file) = (of, file)
  }
  private func change(_ step: (inout [String]) -> Void) -> Bool {
    offMain()
    return lock.withLock {
      step(&kept)
      return file.write(kept: Data((of + ":" + kept.joined(separator: ",")).utf8))
    }
  }
  public func due() -> Bool { !users().isEmpty }
  public func users() -> [String] {
    offMain()
    return lock.withLock { kept }
  }
  public func took(events: [YoEvent], client: YoClient, nowMs: UInt64) -> Bool {
    if let midway = Self.midway {
      Self.midway = nil
      midway()
    }
    return change { kept in
      for event in events {
        switch event {
        case .notSent(let user): kept.append(user)
        case .sent(let user, let at, _): if at > Self.at { kept.removeAll { $0 == user } }
        case .other: break
        }
      }
    }
  }
  public func sent(user: String) { _ = change { _ in } }
  public func forget(user: String) { _ = change { $0.removeAll { $0 == user } } }
  public func queueAgain(user: String, client: YoClient) -> QueuedAgain? { nil }
}
SWIFT
cat > "$tmp/stubs.swift" <<'SWIFT'
import Foundation
import YoCore

extension URL { static var applicationSupportDirectory: URL { URL(fileURLWithPath: ProcessInfo.processInfo.environment["YO_DATA"]!) } }
enum Hub {
  static func run<T: Sendable>(reportErrors: Bool = true, _ work: @escaping @Sendable () throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { done in Thread { done.resume(with: Result(catching: work)) }.start() }
  }
}
enum SharedAccess { struct Unavailable: Error {}; static let unavailable = Unavailable() }
enum MediaStorage {
  static func directory(_ name: String) -> URL {
    precondition(DispatchQueue.getSpecific(key: onMain) == nil, "on the main thread")
    let dir = URL.applicationSupportDirectory.appending(path: name)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
  }
}
enum ManifestSeal {
  enum Opened { case json(Data, legacy: Bool), notNow, unreadable }
  static func seal(_ json: Data) -> Data? { json }
  static func open(_ data: Data, of: URL) -> Opened { .json(data, legacy: false) }
  static func write(_ data: Data, to file: URL) -> Bool { (try? data.write(to: file)) != nil }
}
SWIFT
swiftc -module-cache-path "$tmp/modules" -swift-version 6 -emit-library -emit-module -module-name YoCore "$tmp/YoCore.swift" -o "$tmp/libYoCore.so"
cp "$here/Undelivered.swift" "$tmp/main.swift"
swiftc -module-cache-path "$tmp/modules" -swift-version 6 -I "$tmp" -L "$tmp" -lYoCore \
  "${YO_SOURCE:-$here/../YoApp/Sources/YoApp/List/Undelivered.swift}" "$tmp/stubs.swift" "$tmp/main.swift" -o "$tmp/check"
YO_DATA="$tmp/data" LD_LIBRARY_PATH="$tmp${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" "$tmp/check"
