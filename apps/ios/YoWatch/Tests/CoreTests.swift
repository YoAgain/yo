import Foundation
import Testing
import YoCore

struct CoreTests {
  @Test func usernameValidation() {
    #expect(usernameValid(name: "alice"))
    #expect(!usernameValid(name: "bad name"))
    #expect(!usernameValid(name: ""))
  }

  @Test func qrCodeEncodesLink() throws {
    let text = "yo-link:\(String(repeating: "A", count: 22)).\(String(repeating: "B", count: 43))"
    let code = try #require(qrCode(text: text))
    let width = Int(code.width)
    #expect(width >= 21)
    #expect(code.modules.count == width * width)
    #expect(code.modules.allSatisfy { $0 == 0 || $0 == 1 })
  }

  @Test func qrCodeRejectsOversizedText() {
    #expect(qrCode(text: String(repeating: "a", count: 5000)) == nil)
  }

  @Test func linkOfferRejectsInvalidText() {
    #expect(throws: YoError.self) {
      _ = try linkOffer(text: "not a link")
    }
  }
}
