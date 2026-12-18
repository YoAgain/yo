// The phone's storage full as a photo or video is written (MediaStorage.write). Foundation only: tests/storage-full.sh.
import Foundation

struct StorageFullGate: Sendable {
  static func isFull(_ error: Error) -> Bool { false }

  mutating func failed() -> Bool { true }

  mutating func written() -> Bool { false }
}
