// Passkeys with the PRF extension (spec 2.4) for justyo.app: make one, or ask one for its PRF output on a salt.
import AuthenticationServices
import CryptoKit

@MainActor
final class Passkeys: NSObject {
  /// The relying party: the domain whose apple-app-site-association names this app (YoApp/Entitlements.plist).
  static let domain = "justyo.app"

  struct Answer {
    let credentialID: Data
    let userID: Data
    let prf: Data?
  }

  /// A passkey just made: what it is asked by afterwards. Kept until it was (`AccountStore.pendingPasskey`).
  struct Made: Codable, Equatable {
    let credential: Data
    let securityKey: Bool
  }

  /// The request under way and who waits for it. A new one cancels it (its caller gets a cancellation), so an
  /// answer never reaches the wrong caller and no caller waits forever.
  private var pending: (controller: ASAuthorizationController, continuation: CheckedContinuation<ASAuthorization, Error>)?

  /// A new passkey. Only checks PRF support: asking for an output here (`.inputValues`) makes
  /// some password managers fail to save the passkey. The output comes from `ask` afterwards (spec 2.4).
  /// `securityKeys`: also offer a security key (YubiKey; PRF from iOS 26.4), for the vault's passkeys.
  func make(name: String, userID: Data, excluding: [Data] = [], securityKeys: Bool = false) async throws -> Made {
    let challenge = Self.random(32)
    let platform = ASAuthorizationPlatformPublicKeyCredentialProvider(relyingPartyIdentifier: Self.domain)
      .createCredentialRegistrationRequest(challenge: challenge, name: name, userID: userID)
    platform.displayName = name
    platform.prf = .checkForSupport
    if !excluding.isEmpty {
      platform.excludedCredentials = excluding.map { ASAuthorizationPlatformPublicKeyCredentialDescriptor(credentialID: $0) }
    }
    var requests: [ASAuthorizationRequest] = [platform]
    if securityKeys, #available(iOS 26.4, *) {
      let securityKey = ASAuthorizationSecurityKeyPublicKeyCredentialProvider(relyingPartyIdentifier: Self.domain)
        .createCredentialRegistrationRequest(challenge: challenge, displayName: name, name: name, userID: userID)
      securityKey.credentialParameters = [ASAuthorizationPublicKeyCredentialParameters(algorithm: .ES256)]
      securityKey.residentKeyPreference = .required
      securityKey.userVerificationPreference = .required
      securityKey.prf = .checkForSupport
      if !excluding.isEmpty {
        securityKey.excludedCredentials = excluding.map {
          ASAuthorizationSecurityKeyPublicKeyCredentialDescriptor(
            credentialID: $0, transports: ASAuthorizationSecurityKeyPublicKeyCredentialDescriptor.Transport.allSupported)
        }
      }
      requests.append(securityKey)
    }
    let credential = try await perform(requests).credential
    if let made = credential as? ASAuthorizationPlatformPublicKeyCredentialRegistration {
      return Made(credential: made.credentialID, securityKey: false)
    }
    if let made = credential as? ASAuthorizationSecurityKeyPublicKeyCredentialRegistration {
      return Made(credential: made.credentialID, securityKey: true)
    }
    throw Diagnostics.failure(PasskeyError.unexpected)
  }

  /// Asks a passkey (`only` that one, or any of this domain the person picks) for its PRF output on `salt`.
  /// `securityKeys` (default: when any may answer, as signing in): a security key may answer too (iOS 26.4). With `only`
  /// it says which of the two that one is, and the other is not asked: with both, iOS offers a QR code and a security
  /// key first, for a passkey that is on this phone.
  func ask(salt: Data, only: Data? = nil, securityKeys: Bool? = nil) async throws -> Answer {
    let challenge = Self.random(32)
    let platform = ASAuthorizationPlatformPublicKeyCredentialProvider(relyingPartyIdentifier: Self.domain)
      .createCredentialAssertionRequest(challenge: challenge)
    if let only { platform.allowedCredentials = [ASAuthorizationPlatformPublicKeyCredentialDescriptor(credentialID: only)] }
    platform.prf = .inputValues(.init(saltInput1: salt))
    var requests: [ASAuthorizationRequest] = [platform]
    if securityKeys ?? (only == nil), #available(iOS 26.4, *) {
      if only != nil { requests = [] }
      let securityKey = ASAuthorizationSecurityKeyPublicKeyCredentialProvider(relyingPartyIdentifier: Self.domain)
        .createCredentialAssertionRequest(challenge: challenge)
      if let only {
        securityKey.allowedCredentials = [
          ASAuthorizationSecurityKeyPublicKeyCredentialDescriptor(
            credentialID: only, transports: ASAuthorizationSecurityKeyPublicKeyCredentialDescriptor.Transport.allSupported)
        ]
      }
      securityKey.userVerificationPreference = .required
      securityKey.prf = .inputValues(.init(saltInput1: salt))
      requests.append(securityKey)
    }
    let credential = try await perform(requests).credential
    if let asserted = credential as? ASAuthorizationPlatformPublicKeyCredentialAssertion {
      let prf = asserted.prf?.first.withUnsafeBytes { Data($0) }
      return Answer(credentialID: asserted.credentialID, userID: asserted.userID, prf: prf)
    }
    if #available(iOS 26.4, *),
       let asserted = credential as? ASAuthorizationSecurityKeyPublicKeyCredentialAssertion
    {
      let prf = asserted.prf?.first.withUnsafeBytes { Data($0) }
      return Answer(credentialID: asserted.credentialID, userID: asserted.userID, prf: prf)
    }
    throw Diagnostics.failure(PasskeyError.unexpected)
  }

  private func perform(_ requests: [ASAuthorizationRequest]) async throws -> ASAuthorization {
    if let old = pending {
      pending = nil
      old.controller.cancel()
      old.continuation.resume(throwing: CancellationError())
    }
    return try await withCheckedThrowingContinuation { continuation in
      let controller = ASAuthorizationController(authorizationRequests: requests)
      pending = (controller, continuation)
      controller.delegate = self
      controller.presentationContextProvider = self
      controller.performRequests()
    }
  }

  nonisolated static func random(_ count: Int) -> Data {
    Data((0..<count).map { _ in UInt8.random(in: .min ... .max) })
  }

  /// Cancelled by the person in the system sheet, or by a newer request.
  nonisolated static func isCancellation(_ error: Error) -> Bool {
    if error is CancellationError { return true }
    let error = error as NSError
    return error.domain == ASAuthorizationError.errorDomain && error.code == ASAuthorizationError.Code.canceled.rawValue
  }

  /// Matched one of `excludedCredentials`: that password manager or security key already holds a passkey.
  nonisolated static func isExcluded(_ error: Error) -> Bool {
    let error = error as NSError
    return error.domain == ASAuthorizationError.errorDomain
      && error.code == ASAuthorizationError.Code.matchedExcludedCredential.rawValue
  }
}

enum PasskeyError: Error {
  case unexpected
}

extension Passkeys: ASAuthorizationControllerDelegate, ASAuthorizationControllerPresentationContextProviding {
  func authorizationController(controller: ASAuthorizationController, didCompleteWithAuthorization authorization: ASAuthorization) {
    finish(controller) { $0.resume(returning: authorization) }
  }

  func authorizationController(controller: ASAuthorizationController, didCompleteWithError error: Error) {
    let nsError = error as NSError
    if Self.isCancellation(error) {
      // The sheet closed by the person (or no passkey to offer): their choice, nothing to learn from; not reported.
    } else if Self.isExcluded(error) {
      // Already registered in that password manager or security key: expected.
      CountedErrors.record(domain: nsError.domain, place: "Passkeys.make", code: String(nsError.code), expected: true)
    } else if nsError.domain.contains("ASCABLE") {
      // A passkey from another device by its QR code: Bluetooth off, the phone out of reach or its side ended.
      CountedErrors.record(domain: nsError.domain, place: "Passkeys", code: String(nsError.code), expected: true)
    } else if nsError.domain == ASAuthorizationError.errorDomain, nsError.code == ASAuthorizationError.Code.failed.rawValue {
      // "Failed" says nothing alone: which step, and the error under it (domain and code only, never its text).
      // Without one it is the sheet given up in a password manager (they answer "failed", not "canceled"): expected.
      let under = nsError.userInfo[NSUnderlyingErrorKey] as? NSError
      let making = controller.authorizationRequests.first is ASAuthorizationPlatformPublicKeyCredentialRegistrationRequest
      CountedErrors.record(domain: nsError.domain, place: making ? "Passkeys.make" : "Passkeys.ask",
        code: "1004" + (under.map { " \($0.domain) \($0.code)" } ?? ""), expected: under == nil)
    } else {
      Diagnostics.record(error)
    }
    finish(controller) { $0.resume(throwing: error) }
  }

  private func finish(_ controller: ASAuthorizationController, _ resume: (CheckedContinuation<ASAuthorization, Error>) -> Void) {
    guard let current = pending, current.controller === controller else { return }
    pending = nil
    resume(current.continuation)
  }

  func presentationAnchor(for controller: ASAuthorizationController) -> ASPresentationAnchor {
    let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
    let windows = scenes.flatMap(\.windows)
    if let window = windows.first(where: \.isKeyWindow) ?? windows.first { return window }
    guard let scene = scenes.first else { preconditionFailure("a passkey sheet with no window to show it in") }
    return ASPresentationAnchor(windowScene: scene)
  }
}
