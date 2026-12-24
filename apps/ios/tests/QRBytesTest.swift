// See qr-bytes.sh.
import Foundation

func check(_ ok: Bool, _ what: String) {
  guard !ok else { return }
  print("qr-bytes: \(what)")
  exit(1)
}

/// Codewords from bits, filled up as a code is: the end mark, zeros to the byte, then 0xEC 0x11.
struct Bits {
  var bits: [UInt8] = []
  mutating func add(_ value: Int, _ count: Int) { for i in (0..<count).reversed() { bits.append(UInt8(value >> i & 1)) } }
  mutating func bytes(_ data: Data, count: Int) { add(4, 4); add(data.count, count); data.forEach { add(Int($0), 8) } }
  func codewords(_ size: Int) -> Data {
    var all = bits + [0, 0, 0, 0]
    while all.count % 8 != 0 { all.append(0) }
    var out = Data(stride(from: 0, to: all.count, by: 8).map { at in all[at..<at + 8].reduce(0) { $0 << 1 | $1 } })
    var pad = false
    while out.count < size { out.append(pad ? 0x11 : 0xEC); pad.toggle() }
    return out
  }
}

@main enum Main {
  static func main() {
    let safety = Data((0..<74).map { UInt8(truncatingIfNeeded: $0 &* 37 &+ 128) })
    var plain = Bits()
    plain.bytes(safety, count: 8)
    check(QRBytes.payload(codewords: plain.codewords(86), version: 5) == safety, "bytes, as iOS writes them")
    var eci = Bits()
    eci.add(7, 4); eci.add(1, 8); eci.bytes(safety, count: 8)
    check(QRBytes.payload(codewords: eci.codewords(86), version: 5) == safety, "after an encoding, as Android writes them")
    var two = Bits()
    two.bytes(safety.prefix(10), count: 8); two.bytes(safety.dropFirst(10), count: 8)
    check(QRBytes.payload(codewords: two.codewords(108), version: 6) == safety, "two segments")
    var large = Bits()
    large.bytes(safety, count: 16)
    check(QRBytes.payload(codewords: large.codewords(216), version: 10) == safety, "a large code's longer count")
    var full = Bits()
    full.bytes(safety, count: 8)
    check(QRBytes.payload(codewords: full.codewords(76), version: 5) == safety, "no room left after it")
    check(QRBytes.payload(codewords: plain.codewords(86).prefix(40), version: 5) == nil, "cut off")
    var digits = Bits()
    digits.add(1, 4); digits.add(3, 10); digits.add(123, 10)
    check(QRBytes.payload(codewords: digits.codewords(16), version: 1) == nil, "a number is none")
    check(QRBytes.payload(codewords: Data(), version: 1) == nil, "nothing")
    print("qr-bytes: ok")
  }
}
