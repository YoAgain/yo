// "Account Recovery" (spec 2.4), one full-height screen each, without cards: the symbol, title and line, then at the
// bottom the step as a small line over one big white button and quiet links beneath.
// The recovery key (from the red badge and the account page's Recovery Key row): save it through the share sheet,
// or show it; either keeps it, and only then the button becomes Done. The passkey (from its row): create it, then try
// it once for its PRF output, as not every password manager gives one and asking up front isn't reliable.
import LocalAuthentication
import SwiftUI
import YoCore

/// The two recovery screens: full-height Amethyst assistants, the symbol, title and line centred in the screen; at
/// the bottom the step (a green check once done), the problem if any, the one big white button and its quiet links.
/// The content scrolls only when it does not fit; the close button leaves at any time.
private struct RecoveryScreen<Content: View, Links: View>: View {
  let symbol: String
  let title: String
  let line: String
  let step: String
  let stepDone: Bool
  let problem: String?
  let busy: Bool
  let button: String
  var buttonSymbol: String? = nil
  var close: (() -> Void)?
  let action: () -> Void
  @ViewBuilder let content: Content
  @ViewBuilder let links: Links

  @ScaledMetric(relativeTo: .largeTitle) private var symbolSize: CGFloat = 56
  @ScaledMetric(relativeTo: .footnote) private var check: CGFloat = 16

  var body: some View {
    ZStack {
      Color.amethyst.ignoresSafeArea()
      GeometryReader { geometry in
        ScrollView {
          VStack(spacing: 0) {
            Spacer(minLength: 56)
            Image(systemName: symbol)
              .font(.system(size: symbolSize))
              .accessibilityHidden(true)
            Text(title)
              .font(.yo(34))  // a setup screen's large title
              .multilineTextAlignment(.center)
              // One line in every language (#39): a longer title ("Ключ восстановления") gets smaller, never wraps.
              .lineLimit(1)
              .minimumScaleFactor(0.5)
              .accessibilityAddTraits(.isHeader)
              .padding(.top, 20)
            Text(line)
              .font(.subheadline.weight(.medium))  // 15 pt, with Dynamic Type
              .multilineTextAlignment(.center)
              .opacity(0.85)
              .padding(.top, 8)
            content
              .padding(.top, 24)
            Spacer(minLength: 32)
            HStack(spacing: 6) {
              if stepDone {
                Image(systemName: "checkmark")
                  .font(.system(size: check * 0.6, weight: .heavy))
                  .frame(width: check, height: check)
                  .background(Color.green, in: .circle)
                  .accessibilityHidden(true)
                  .transition(.scale.combined(with: .opacity))
              }
              Text(step.isEmpty ? " " : step)  // nothing to say yet: the line keeps its place, the button stays put
                .font(.footnote.weight(.semibold))
                .opacity(stepDone ? 1 : 0.85)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(stepDone ? tr("%@, done", step) : step)
            .accessibilityHidden(step.isEmpty)
            .sensoryFeedback(.success, trigger: stepDone) { _, now in now }
            Note(problem)
              .padding(.top, 8)
            Button(action: action) {
              Group {
                if busy {
                  ProgressView().tint(.black)
                } else if let buttonSymbol {
                  Label(button, systemImage: buttonSymbol)
                } else {
                  Text(button)
                }
              }
              .font(.system(.title3, weight: .semibold))
              .lineLimit(1)
              .minimumScaleFactor(0.7)
              .frame(maxWidth: .infinity, minHeight: 40)
            }
            .buttonStyle(.glassProminent)
            .tint(.white)
            .foregroundStyle(.black)
            .disabled(busy)
            .padding(.top, 10)
            HStack(spacing: 10) { links }
              .font(.subheadline.weight(.semibold))
              .buttonStyle(QuietLink())
              .disabled(busy)
              .padding(.top, 14)
          }
          .padding(.horizontal, 24)
          .padding(.bottom, 16)
          .frame(maxWidth: .infinity, minHeight: geometry.size.height)
        }
        .scrollBounceBehavior(.basedOnSize)
        .scrollIndicators(.hidden)
      }
    }
    .overlay(alignment: .topTrailing) { SheetClose(action: close).disabled(busy) }
    .foregroundStyle(.white)
    // Its own full-height sheet over the settings, as the first assistant was.
    .presentationDetents([.large])
    .presentationDragIndicator(.hidden)
    .preferredColorScheme(.dark)
    .interactiveDismissDisabled(busy)
  }
}

struct RecoveryKeySheet: View {
  var close: (() -> Void)? = nil
  /// A key just made elsewhere (removing a passkey), to show now: with the vault no phone keeps it (issue #20).
  var fresh: String? = nil
  /// Done (the key kept), when it leads somewhere else than `close`.
  var done: (() -> Void)? = nil

  @Environment(AccountStore.self) private var accounts
  @Environment(\.dismiss) private var dismiss
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.scenePhase) private var phase
  @State private var initialized = false
  @State private var words = ""
  @State private var busy = false
  @State private var showingKey = false
  @State private var copiedKey = false
  /// Kept this time by showing it, not through the share sheet: the step says "Shown".
  @State private var keptByShowing = false
  /// Face ID passed once on this screen; showing then saving does not ask again.
  @State private var authorized = false
  @State private var problem: String?

  @State private var confirmingNew = false
  /// The key the account has, typed: it counts from then on, and none is made.
  @State private var typingKey = false
  @State private var typed = ""
  /// The key would take another's place: asked, then the step it was for goes on.
  @State private var replacing: Replacing?
  /// A step begun in one turn of the screen ends with it: left or gone, nothing is shown or handed over any more.
  @State private var turn = 0

  @MainActor static var createNew: String { tr("Create New Recovery Key") }

  /// The account has a recovery key, and the one on this screen is not a new one still to be saved. With the vault its
  /// door says so: `secured` may be a passkey alone.
  private var hasKey: Bool { !accounts.isUnsaved(words) && accountHasKey }
  private var accountHasKey: Bool {
    accounts.hasVault ? accounts.vaultHasRecoveryKey : accounts.account?.secured == true
  }
  private var saved: Bool {
    hasKey
      && RecoveryRules.keySaved(
        vault: accounts.hasVault, confirmed: accounts.vaultRecoveryKeyConfirmed, saved: accounts.wordsSaved,
        onScreen: words.count == 64)
  }
  /// The vault keeps the key on no phone (issue #20), and a passkey may have brought the account back without it: it
  /// cannot be shown again, only replaced by a new one, shown once.
  private var onlyNew: Bool { hasKey && words.count != 64 }

  var body: some View {
    RecoveryScreen(
      symbol: "key.fill", title: tr(ProductText.recoveryKeyTitle.english), line: tr(ProductText.recoveryKeyLine.english),
      step: saved ? tr((keptByShowing ? ProductText.shown : .saved).english) : "", stepDone: saved,
      problem: problem, busy: busy,
      button: saved ? tr(ProductText.done.english) : onlyNew ? Self.createNew : tr(ProductText.saveRecoveryKey.english),
      buttonSymbol: saved ? nil : onlyNew ? "arrow.triangle.2.circlepath" : "square.and.arrow.up",
      close: close,
      action: {
        if saved { finish() } else if onlyNew { confirmingNew = true } else { Task { await share() } }
      }
    ) {
      if showingKey {
        KeyCard(key: words, copied: copiedKey) {
          UIPasteboard.general.string = RecoveryCode.shown(words)
          copiedKey = true
        }
        // Seen counts as kept, as saved does: the step is ticked and Done opens.
        .onAppear {
          guard !saved else { return }
          authorized = true
          keptByShowing = true
          accounts.markWordsSaved(true)
        }
        .transition(.opacity.combined(with: .move(edge: .top)))
      }
    } links: {
      if onlyNew {
        if saved {
          Button(Self.createNew, systemImage: "arrow.triangle.2.circlepath") { confirmingNew = true }
            .accessibilityIdentifier("recovery.createNew")
        } else if accounts.hasVault {
          Button(tr("Confirm Recovery Key"), systemImage: "checkmark.circle") {
            typed = ""
            typingKey = true
          }
          .disabled(busy)
          .accessibilityIdentifier("recovery.confirm")
        }
      } else {
        if saved {
          Button(tr(ProductText.saveAgain.english), systemImage: "square.and.arrow.up") { Task { await share() } }
            .accessibilityLabel(tr("Save Recovery Key Again"))
          Text("·").accessibilityHidden(true)
        }
        Button(
          tr((showingKey ? ProductText.hideKey : .showKey).english), systemImage: showingKey ? "eye.slash" : "eye"
        ) {
          if showingKey { showingKey = false } else { Task { await showKey() } }
        }
        .accessibilityLabel(showingKey ? tr("Hide Recovery Key") : tr("Show Recovery Key"))
      }
    }
    .alert(tr("Create New Recovery Key?"), isPresented: $confirmingNew) {
      Button(tr("Create"), role: .destructive) { Task { await createNew() } }
      Button(tr("Cancel"), role: .cancel) {}
    } message: {
      Text(tr("Your saved recovery key will stop working. The new one is shown once: save it right away."))
    }
    .replacingAlert($replacing)
    .alert(tr("Confirm Recovery Key"), isPresented: $typingKey) {
      TextField(tr("Recovery Key"), text: $typed)
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
      Button(tr("Confirm")) { Task { await confirmTyped() } }
      Button(tr("Cancel"), role: .cancel) { typed = "" }
    } message: {
      Text(tr("Enter the recovery key you saved."))
    }
    .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: saved)
    .animation(reduceMotion ? nil : .smooth(duration: 0.25), value: showingKey)
    // Hidden again when Yo leaves the screen, so the app switcher's snapshot does not show it.
    .onChange(of: phase) { _, now in
      if now != .active { showingKey = false }
      // Not left yet while only inactive: the passkey's sheet, asked for a new key, makes it so too (`stillHere`).
      if now == .background { turn += 1 }
    }
    .onDisappear { turn += 1 }
    .onAppear {
      guard !initialized else { return }
      initialized = true
      words = fresh ?? (accountHasKey ? RecoveryWords.load() ?? "" : accounts.secureWords())
    }
    // The vault heard from meanwhile: it has no recovery key, so one is made here.
    .onChange(of: accountHasKey) { _, has in
      if !has, words.isEmpty { words = accounts.secureWords() }
    }
  }

  /// The step's turn of the screen goes on; waits while Yo is only inactive (the passkey's sheet still closing, the app
  /// switcher), where a key shown would be in the switcher's picture.
  private func stillHere(_ began: Int) async -> Bool {
    while turn == began, UIApplication.shared.applicationState != .active {
      try? await Task.sleep(for: .milliseconds(100))
    }
    return turn == began
  }

  private func finish() {
    if let done { done() } else if let close { close() } else { dismiss() }
  }

  /// A key already saved shows or goes out again only after Face ID, once per screen.
  private func allowed(_ reason: String) async -> Bool {
    guard saved || onlyNew, !authorized else { return true }
    authorized = (try? await LAContext().evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)) == true
    return authorized
  }

  /// Every way the key leaves this screen: saved at the hub first, and only then `give`; not saved, it stays here.
  private func keepThen(replace: Bool = false, _ give: @escaping @MainActor () -> Void) async {
    guard !busy else { return }
    guard words.count == 64 else {
      problem = tr("Your recovery key isn’t on this device.")
      return
    }
    busy = true
    defer { busy = false }
    let began = turn
    do {
      if !hasKey { try await accounts.keepWords(replace: replace) }
      if await stillHere(began) { give() }
    } catch let asks as RecoveryReplaces {
      replacing = Replacing(sure: asks.sure) { Task { await keepThen(replace: true, give) } }
    } catch {
      problem = tr("Your recovery key was not saved. Try again.")
    }
  }

  private func showKey() async {
    problem = nil
    guard await allowed(tr("Show your recovery key.")) else { return }
    await keepThen { showingKey = true }
  }

  /// A new key in place of the one saved (issue #20: no phone keeps it), shown at once.
  private func createNew() async {
    problem = nil
    guard await allowed(tr("Create a new recovery key.")) else { return }
    busy = true
    defer { busy = false }
    let began = turn
    do {
      words = try await accounts.newRecoveryKey()
      if await stillHere(began) { showingKey = true }
    } catch {
      if !Passkeys.isCancellation(error) { problem = Problems.words(for: error) }
    }
  }

  private func confirmTyped() async {
    problem = nil
    guard !busy else { return }
    busy = true
    defer {
      busy = false
      typed = ""
    }
    do {
      if try await !accounts.confirmRecoveryKey(typed) { problem = tr("That isn’t your current recovery key.") }
    } catch {
      problem = Problems.words(for: error)
    }
  }

  private func share() async {
    problem = nil
    guard await allowed(tr("Save your recovery key.")) else { return }
    await keepThen {
      Share.recoveryKey(name: accounts.account?.username ?? "", key: words) { completed in
        if completed {
          keptByShowing = false
          authorized = true
          accounts.markWordsSaved(true)
        }
      }
    }
  }
}

/// A recovery key would take another's place at the hub.
private struct Replacing {
  let sure: Bool
  let go: () -> Void
}

extension View {
  fileprivate func replacingAlert(_ replacing: Binding<Replacing?>) -> some View {
    alert(tr("Replace Recovery Key?"), isPresented: replacing.isPresent, presenting: replacing.wrappedValue) { asked in
      Button(tr("Replace"), role: .destructive, action: asked.go)
      Button(tr("Cancel"), role: .cancel) {}
    } message: { asked in
      Text(
        asked.sure
          ? tr("You already have a recovery key. A new one replaces it.")
          : tr("If you already have a recovery key, a new one replaces it."))
    }
  }
}

struct PasskeySheet: View {
  var close: (() -> Void)? = nil

  @Environment(AccountStore.self) private var accounts
  @Environment(\.dismiss) private var dismiss
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  /// Saved in the password manager; trying it once is left.
  @State private var created = false
  @State private var busy = false
  @State private var replacing: Replacing?
  @State private var problem: String?

  private var on: Bool { accounts.account?.byPasskey == true && accounts.account?.passkeyAuth == true }

  var body: some View {
    RecoveryScreen(
      symbol: "person.badge.key.fill", title: tr(ProductText.passkey.english),
      line: tr("Sign in with Face ID on a new phone."),
      step: tr((on ? ProductText.passkeyOn : created ? .passkeyStepTry : .passkeyStepCreate).english), stepDone: on,
      problem: problem, busy: busy,
      button: on ? tr(ProductText.done.english) : created ? tr("Try with Face ID") : tr(ProductText.createPasskey.english),
      buttonSymbol: on ? nil : created ? "faceid" : nil, close: close,
      action: {
        if on { finish() } else if created { Task { await checkPasskey() } } else { Task { await createPasskey() } }
      }
    ) {
      EmptyView()
    } links: {
      EmptyView()
    }
    .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: on)
    .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: created)
    .replacingAlert($replacing)
  }

  private func finish() { if let close { close() } else { dismiss() } }

  private func createPasskey() async {
    busy = true
    defer { busy = false }
    problem = nil
    do {
      try await accounts.createPasskey()
      UINotificationFeedbackGenerator().notificationOccurred(.success)
      created = true
    } catch {
      if !Passkeys.isCancellation(error) {
        problem = tr("Couldn’t create passkey. Try again.")
      }
    }
  }

  private func checkPasskey(replace: Bool = false) async {
    busy = true
    defer { busy = false }
    problem = nil
    do {
      try await accounts.checkPasskey(replace: replace)
      created = false
    } catch let asks as RecoveryReplaces {
      replacing = Replacing(sure: asks.sure) { Task { await checkPasskey(replace: true) } }
    } catch AccountError.tooMany {
      problem = tr("Too many tries. Try again later.")
    } catch AccountError.noPRF {
      problem = tr("Your password manager can’t do this. Try iCloud Keychain.")
    } catch {
      if !Passkeys.isCancellation(error) {
        problem = tr("That didn’t work. Try again.")
      }
    }
  }
}

/// A quiet link under the big button, plain as text but 44 pt tall to touch (its text alone was about 20).
private struct QuietLink: ButtonStyle {
  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .frame(minHeight: 44)
      .contentShape(.rect)
      .opacity(configuration.isPressed ? 0.5 : 1)
  }
}

private struct KeyCard: View {
  let key: String
  let copied: Bool
  let copy: () -> Void

  var body: some View {
    VStack(spacing: 12) {
      RecoveryQRView(key: key, size: 120)
      KeyGrid(key: key)
      Button(copied ? tr("Copied") : tr("Copy"), action: copy)
        .buttonStyle(.plain)
        .fontWeight(.semibold)
    }
    .frame(maxWidth: .infinity)
    .padding(16)
    .background(.white.opacity(0.14), in: .rect(cornerRadius: 18))
  }
}

/// The share sheet from whatever is on top, telling whether something was done with the items.
@MainActor enum Share {
  static func present(_ items: [Any], completion: @escaping @MainActor (Bool) -> Void) {
    let controller = UIActivityViewController(activityItems: items, applicationActivities: nil)
    controller.completionWithItemsHandler = { _, completed, _, _ in
      Task { @MainActor in completion(completed) }
    }
    let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
    let scene = scenes.first { $0.activationState == .foregroundActive }
      ?? scenes.first { $0.activationState == .foregroundInactive }
    guard var top = scene?.keyWindow?.rootViewController else { return completion(false) }
    while let presented = top.presentedViewController { top = presented }
    if let popover = controller.popoverPresentationController {
      popover.sourceView = top.view
      popover.sourceRect = .null  // UIKit tracks the source view as its window resizes.
      popover.permittedArrowDirections = []
    }
    // A sheet still sliding up (the list's Invite opens the code with the share sheet on top) takes it once it is up.
    if let transition = top.transitionCoordinator {
      transition.animate(alongsideTransition: nil) { _ in top.present(controller, animated: true) }
    } else {
      top.present(controller, animated: true)
    }
  }

  static func recoveryKey(name: String, key: String, completion: @escaping @MainActor (Bool) -> Void) {
    let renderer = ImageRenderer(content: RecoveryCard(name: name, key: key))
    renderer.scale = 3
    var items: [Any] = ["Yo recovery key for \(name): " + RecoveryCode.shown(key)]  // l10n: core (the saved key)
    if let image = renderer.uiImage { items.insert(image, at: 0) }
    present(items, completion: completion)
  }
}
