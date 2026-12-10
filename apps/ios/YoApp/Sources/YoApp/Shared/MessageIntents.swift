// A Yo notification as a message from its sender (communication notification, look "E" of 2026-11-23): the sender's
// name as title, an Amethyst circle with their initial (a group's: its own), so Focus, Siri announce and CarPlay see a
// person. Made from the notification's userInfo (ShareBridge.yo), so any place that hands one to iOS can apply it. The
// picture is drawn here, nothing is fetched; the donation stays on the phone.
import CoreGraphics
import CoreText
import Foundation
import ImageIO
import Intents
import UniformTypeIdentifiers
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

  /// Core Graphics, Core Text and ImageIO alone: UIKit's renderer took 3 MB more, the notification service's most (it
  /// has 24 in all; #54).
  private static func render(_ letter: String) -> Data? {
    let side = 192
    guard let space = CGColorSpace(name: CGColorSpace.sRGB),
      let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0, space: space,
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
    let png = NSMutableData()
    guard let image = context.makeImage(),
      let file = CGImageDestinationCreateWithData(png, UTType.png.identifier as CFString, 1, nil)
    else { return nil }
    CGImageDestinationAddImage(file, image, nil)
    return CGImageDestinationFinalize(file) ? png as Data : nil
  }
}
