// A Yo notification as a message from its sender (communication notification, look "E" of 2026-11-23): the sender's
// name as title, an Amethyst circle with their initial (a group's: its own), so Focus, Siri announce and CarPlay see a
// person. Made from the notification's userInfo (ShareBridge.yo), so any place that hands one to iOS can apply it. The
// picture is drawn here, nothing is fetched; the donation stays on the phone.
import CoreGraphics
import CoreText
import Foundation
import Intents
import UserNotifications

enum CommunicationNotification {
  static var me: INPerson {
    INPerson(personHandle: INPersonHandle(value: "me", type: .unknown), nameComponents: nil, displayName: nil,
      image: nil, contactIdentifier: nil, customIdentifier: nil, isMe: true)
  }

  static func sender(userInfo: [AnyHashable: Any]) -> INPerson? {
    guard let user = userInfo["senderUser"] as? String, let name = userInfo["senderName"] as? String else { return nil }
    return INPerson(personHandle: INPersonHandle(value: user, type: .unknown), nameComponents: nil, displayName: name,
      image: YoAvatar.image(for: name, group: false), contactIdentifier: nil, customIdentifier: user)
  }

  static func intent(userInfo: [AnyHashable: Any], body: String) -> INSendMessageIntent? {
    guard let sender = sender(userInfo: userInfo) else { return nil }
    let group = userInfo["group"] as? String
    let intent = INSendMessageIntent(recipients: group == nil ? [me] : [me, sender],
      outgoingMessageType: .outgoingMessageText, content: body, speakableGroupName: group.map { INSpeakableString(spokenPhrase: $0) },
      conversationIdentifier: userInfo["user"] as? String, serviceName: nil, sender: sender, attachments: nil)
    if let group { intent.setImage(YoAvatar.image(for: group, group: true), forParameterNamed: \.speakableGroupName) }
    return intent
  }

  /// The plain title and body still work if iOS can't decorate the notification.
  static func updated(_ content: UNNotificationContent) -> UNNotificationContent {
    guard let intent = intent(userInfo: content.userInfo, body: content.body) else { return content }
    let interaction = INInteraction(intent: intent, response: nil)
    interaction.direction = .incoming
    let donated = DispatchSemaphore(value: 0)
    interaction.donate { _ in donated.signal() }
    _ = donated.wait(timeout: .now() + 0.5)
    do {
      return try content.updating(from: intent)
    } catch {
      Diagnostics.record(error)
      return content
    }
  }
}

enum YoAvatar {
  static func initial(of name: String, group: Bool) -> String {
    name.first { $0.isLetter || $0.isNumber }?.uppercased() ?? (group ? "#" : "Y")
  }

  private final class Cache: @unchecked Sendable {
    let lock = NSLock()
    var images: [String: Data] = [:]
  }
  private static let cache = Cache()

  static func image(for name: String, group: Bool) -> INImage? {
    let letter = initial(of: name, group: group)
    let data: Data? = cache.lock.withLock {
      if let data = cache.images[letter] { return data }
      guard let data = render(letter) else { return nil }
      if cache.images.count >= 64 { cache.images.removeAll(keepingCapacity: true) }
      cache.images[letter] = data
      return data
    }
    return data.map { INImage(imageData: $0) }
  }

  private static func font() -> CTFont {
    if let url = Bundle.main.url(forResource: "Montserrat-Bold", withExtension: "ttf"),
      let found = CTFontManagerCreateFontDescriptorsFromURL(url as CFURL) as? [CTFontDescriptor], let montserrat = found.first
    {
      return CTFontCreateWithFontDescriptor(montserrat, 100, nil)
    }
    return CTFontCreateUIFontForLanguage(.emphasizedSystem, 100, nil) ?? CTFontCreateWithName("Helvetica-Bold" as CFString, 100, nil)
  }

  /// Core Graphics and Core Text alone: UIKit's renderer took 5 MB, the notification service's most (it has 24 in all;
  /// #54).
  private static func render(_ letter: String) -> Data? {
    let side = 192
    guard let space = CGColorSpace(name: CGColorSpace.sRGB),
      let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4, space: space,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { return nil }
    context.setFillColor(CGColor(srgbRed: 0x9B / 255, green: 0x59 / 255, blue: 0xB6 / 255, alpha: 1))
    context.fillEllipse(in: CGRect(x: 0, y: 0, width: side, height: side))
    let line = CTLineCreateWithAttributedString(NSAttributedString(string: letter, attributes: [
      NSAttributedString.Key(kCTFontAttributeName as String): font(),
      NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1),
    ]))
    // Centre the ink, including accents.
    context.textPosition = .zero
    let ink = CTLineGetImageBounds(line, context)
    context.textPosition = CGPoint(x: CGFloat(side) / 2 - ink.midX, y: CGFloat(side) / 2 - ink.midY)
    CTLineDraw(line, context)
    return png(of: context)
  }

  /// `context`'s picture as a PNG: its rows, deflated. ImageIO's encoder takes 1.6 MB for the same few KB.
  private static func png(of context: CGContext) -> Data? {
    guard let pixels = context.data else { return nil }
    let (width, height) = (context.width, context.height)
    var rows = Data(capacity: height * (width * 4 + 1))
    for y in 0..<height {
      rows.append(0)  // the row as it is, no filter
      let row = pixels.advanced(by: y * context.bytesPerRow).assumingMemoryBound(to: UInt8.self)
      for pixel in stride(from: 0, to: width * 4, by: 4) {
        // The context's colours are multiplied by their alpha, a PNG's are not.
        let alpha = Int(row[pixel + 3])
        for part in 0..<3 { rows.append(alpha == 0 ? 0 : UInt8(min(255, (Int(row[pixel + part]) * 255 + alpha / 2) / alpha))) }
        rows.append(UInt8(alpha))
      }
    }
    guard let deflated = try? (rows as NSData).compressed(using: .zlib) as Data else { return nil }
    func big(_ value: UInt32) -> Data { withUnsafeBytes(of: value.bigEndian) { Data($0) } }
    func chunk(_ name: String, _ body: Data) -> Data {
      let named = Data(name.utf8) + body
      return big(UInt32(body.count)) + named + big(crc32(named))
    }
    let header = big(UInt32(width)) + big(UInt32(height)) + Data([8, 6, 0, 0, 0])  // 8 bits each of red, green, blue, alpha
    return Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) + chunk("IHDR", header)
      + chunk("IDAT", Data([0x78, 0x9C]) + deflated + big(adler32(rows))) + chunk("IEND", Data())
  }

  private static func crc32(_ data: Data) -> UInt32 {
    ~data.reduce(UInt32.max) { crc, byte in
      (0..<8).reduce(crc ^ UInt32(byte)) { crc, _ in crc & 1 == 1 ? (crc >> 1) ^ 0xEDB8_8320 : crc >> 1 }
    }
  }

  private static func adler32(_ data: Data) -> UInt32 {
    var (a, b) = (UInt32(1), UInt32(0))
    for byte in data {
      a = (a + UInt32(byte)) % 65521
      b = (b + a) % 65521
    }
    return b << 16 | a
  }
}
