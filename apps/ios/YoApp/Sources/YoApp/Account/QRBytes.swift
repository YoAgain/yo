// The bytes a QR code holds, from its error corrected codewords: iOS hands a code out as text, which a binary one (a
// safety number's) does not survive.
import Foundation

enum QRBytes {
  /// The byte segments joined (Android writes an encoding before them, which says nothing here); nil for a code with
  /// any other kind of segment, or cut off.
  static func payload(codewords: Data, version: Int) -> Data? {
    let codewords = [UInt8](codewords)
    var at = 0
    func read(_ count: Int) -> Int? {
      guard at + count <= codewords.count * 8 else { return nil }
      var value = 0
      for _ in 0..<count {
        value = value << 1 | Int(codewords[at / 8] >> (7 - at % 8) & 1)
        at += 1
      }
      return value
    }
    var bytes = Data()
    // Fewer than four bits left end it as the end mark does.
    while let mode = read(4), mode != 0 {
      switch mode {
      case 4:
        guard let count = read(version < 10 ? 8 : 16) else { return nil }
        for _ in 0..<count {
          guard let byte = read(8) else { return nil }
          bytes.append(UInt8(byte))
        }
      case 7:
        // The encoding's number: one byte, or two or three, as its first bits say.
        guard let first = read(8) else { return nil }
        if first & 0x80 != 0, read(first & 0x40 == 0 ? 8 : 16) == nil { return nil }
      default: return nil
      }
    }
    return bytes.isEmpty ? nil : bytes
  }
}
