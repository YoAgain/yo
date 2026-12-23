// The core's part in what a send waits for, for share-send.sh and media-outbox.sh (`product_wait_of` in
// core/bindings/src/product.rs has its own test).
public enum YoError: Error {
  case Network, Save, State, Blocked, GroupEmpty, MediaClosed, Outdated, Held, Unconfirmed, Replaced, Refused(status: UInt16)
}
public protocol OneSend: AnyObject, Sendable {
  func take() -> Bool
  func putBack()
  func queued()
}
public enum ProductText: Sendable { case confirmNewKey, confirmKey, needsUpdate, waitingToSend }
public enum ProductLanguage { case english }
public func productText(text: ProductText, lang: ProductLanguage) -> String { "\(text)" }
public struct ProductWait: Equatable, Sendable { public let text: ProductText, short: ProductText, queued: Bool }
public func productWaitOf(error: YoError) -> ProductWait? {
  switch error {
  case .Held: ProductWait(text: .confirmNewKey, short: .confirmKey, queued: true)
  case .Unconfirmed: ProductWait(text: .confirmNewKey, short: .confirmKey, queued: false)
  case .Outdated: ProductWait(text: .needsUpdate, short: .needsUpdate, queued: true)
  default: nil
  }
}
public func productMediaWaitOf(error: YoError) -> ProductWait? {
  switch error {
  case .Network, .Save, .Refused(429), .Refused(503): ProductWait(text: .waitingToSend, short: .waitingToSend, queued: false)
  default: productWaitOf(error: error)
  }
}
public func retryLater(error: YoError) -> Bool {
  switch error {
  case .Network, .Save, .Refused(429), .Refused(503): true
  default: false
  }
}
