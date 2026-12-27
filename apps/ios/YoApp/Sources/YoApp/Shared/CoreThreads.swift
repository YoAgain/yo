// The threads the core's blocking steps run on (Hub.run; the extensions' and guests' whole sends and receives).
import Foundation

/// Threads for the core's blocking steps, each with a 4 MiB stack, as a main thread has: GCD's and Swift's shared
/// threads have 512 KiB, which the vault's post-quantum keys (ML-DSA-87: making one overran it, signing and checking
/// come close) do not fit in. At most `most` at once, as GCD's own pool; more wait in line, first come first. A thread
/// ends when the line is empty.
enum CoreThreads {
  static let stackSize = 4 << 20
  static let most = 64
  private static let name = "app.justyo.core"
  private static let gate = NSLock()
  nonisolated(unsafe) private static var line: [@Sendable () -> Void] = []
  nonisolated(unsafe) private static var running = 0

  static func start(_ work: @escaping @Sendable () -> Void) {
    let more = gate.withLock {
      line.append(work)
      guard running < most else { return false }
      running += 1
      return true
    }
    guard more else { return }
    let thread = Thread {
      while let next = gate.withLock({ () -> (@Sendable () -> Void)? in
        guard !line.isEmpty else {
          running -= 1
          return nil
        }
        return line.removeFirst()
      }) {
        // GCD drains one per step; a thread of its own does not by itself.
        autoreleasepool { next() }
      }
    }
    thread.name = name
    thread.qualityOfService = .userInitiated
    thread.stackSize = stackSize
    thread.start()
  }

  /// `work` on a core thread, its result awaited.
  static func run<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
    await withCheckedContinuation { done in start { done.resume(returning: work()) } }
  }

  /// `work` on a core thread while this one waits: for a caller that must stay until the step is done (an expiring
  /// activity's block ends the activity when it returns). Never from a core thread: all of them waiting so would wait
  /// for good.
  static func wait<T: Sendable>(_ work: @escaping @Sendable () -> T) -> T {
    assert(Thread.current.name != name, "CoreThreads.wait on a core thread")
    let done = DispatchSemaphore(value: 0)
    let result = Box<T>()
    start {
      result.value = work()
      done.signal()
    }
    done.wait()
    return result.value!
  }

  private final class Box<T>: @unchecked Sendable { var value: T? }
}

/// Told as an upload has left the phone and only its answer is still to come: for the next one the line is free. The core
/// asks the transport (`Hub.request`) on the thread it is called on, so that is how the two find each other.
enum UploadSent {
  private static let key = "app.justyo.upload-sent"
  static var current: (@Sendable () -> Void)? { Thread.current.threadDictionary[key] as? @Sendable () -> Void }
  static func during<T>(_ told: @escaping @Sendable () -> Void, _ work: () throws -> T) rethrows -> T {
    Thread.current.threadDictionary[key] = told
    defer { Thread.current.threadDictionary.removeObject(forKey: key) }
    return try work()
  }
}
