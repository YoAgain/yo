// A file encrypted piece by piece (ChaCha20-Poly1305), however large, under a key of its own that nothing else is ever
// encrypted with: so the pieces' numbers are their nonces, and the last one is marked, or a file cut short would pass
// for whole.
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation

enum SealedCopy {
  private static let piece = 1 << 20
  private static let tag = 16

  static func key() -> Data { SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) } }

  /// On the disk for good once this returns. `to` is there, empty.
  static func write(_ source: Makings.Source, to: URL, key: Data) throws {
    let key = SymmetricKey(data: key)
    let out = try FileHandle(forWritingTo: to)
    defer { try? out.close() }
    let read: (Int) throws -> Data
    var file: FileHandle?
    defer { try? file?.close() }
    switch source {
    case .file(let url):
      let open = try FileHandle(forReadingFrom: url)
      file = open
      read = { try full(open, $0) }
    case .data(let data):
      var rest = data[...]
      read = { count in
        defer { rest = rest.dropFirst(count) }
        return Data(rest.prefix(count))
      }
    }
    try pieces(of: piece, read) { part, number, last in
      let box = try ChaChaPoly.seal(part, using: key, nonce: nonce(number, last))
      try out.write(contentsOf: box.ciphertext + box.tag)
    }
    try out.synchronize()
  }

  /// Throws where a byte of it is not as it was written.
  static func read(_ sealed: URL, to: URL, key: Data) throws {
    let key = SymmetricKey(data: key)
    let from = try FileHandle(forReadingFrom: sealed)
    defer { try? from.close() }
    guard FileManager.default.createFile(atPath: to.path, contents: nil, attributes: MediaStorage.kept) else {
      throw CocoaError(.fileWriteUnknown)
    }
    let out = try FileHandle(forWritingTo: to)
    defer { try? out.close() }
    try pieces(of: piece + tag, { try full(from, $0) }) { part, number, last in
      guard part.count >= tag else { throw CocoaError(.fileReadCorruptFile) }
      let box = try ChaChaPoly.SealedBox(
        nonce: nonce(number, last), ciphertext: part.dropLast(tag), tag: part.suffix(tag))
      try out.write(contentsOf: ChaChaPoly.open(box, using: key))
    }
  }

  private static func nonce(_ number: UInt64, _ last: Bool) throws -> ChaChaPoly.Nonce {
    try ChaChaPoly.Nonce(data: Data([last ? 1 : 0, 0, 0, 0]) + withUnsafeBytes(of: number.bigEndian) { Data($0) })
  }

  private static func pieces(
    of size: Int, _ read: (Int) throws -> Data, _ each: (Data, UInt64, Bool) throws -> Void
  ) throws {
    var part = try read(size)
    var number: UInt64 = 0
    while true {
      let next = part.count < size ? Data() : try read(size)
      try each(part, number, next.isEmpty)
      if next.isEmpty { return }
      (part, number) = (next, number + 1)
    }
  }

  /// `count` bytes; fewer only at the end.
  private static func full(_ file: FileHandle, _ count: Int) throws -> Data {
    var all = Data()
    while all.count < count, let more = try file.read(upToCount: count - all.count), !more.isEmpty { all += more }
    return all
  }
}
