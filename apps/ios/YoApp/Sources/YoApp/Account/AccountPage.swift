import LocalAuthentication
import SwiftUI
import UIKit
import YoCore

@MainActor
struct AccountPage: View {
  let account: Account
  let hasRecoveryKey: Bool
  var dismissSettings: () -> Void
  /// Opens a full page as its own sheet over the half sheet.
  var openSheet: (SettingsView.Page) -> Void
  @Environment(AccountStore.self) private var accounts
  @State private var signingOut: Account?
  @State private var notSaved = false
  @State private var showingRecoveryKey = false
  /// The key kept there with Done: its sheet gone, Account Security opens, where it now shows on.
  @State private var keptKey = false
  @State private var showingSecurity = false
  @State private var deleteTyped = ""
  @State private var deletingAccount = false
  @Binding var showingDelete: Bool
  @State private var deleteProblem: String?

  /// Privacy, then Account Security, then signing out and deleting (App Review 5.1.1(v)).
  var body: some View {
    Form {
      Section {
        // Backup and the ways back on a new phone, on a page of their own; the row says whether they are in place.
        // With the red badge it opens the recovery key's screen itself.
        // Always the Security page (Recovery Key, Passkey); the badge says the account isn't secured yet.
        NavigationLink(value: SettingsView.Page.security) {
          LabeledContent {
            if accounts.recoveryNeedsAttention(hasRecoveryKey: hasRecoveryKey) {
              RecoveryBadge()
            } else {
              Image(systemName: Check.ok.symbol).foregroundStyle(Check.ok.color).accessibilityLabel(tr("Is Set Up"))
            }
          } label: {
            Label(tr("Security"), systemImage: "shield.fill").labelStyle(Tile(.amethyst))
          }
        }
        .accessibilityIdentifier("account.security")
      }
      Section {
        // A full page: only its own sheet, no push into the half sheet.
        Button {
          openSheet(.contacts)
        } label: {
          ChevronRow {
            HStack(spacing: 8) {
              ContactSecurityPage(summaryOnly: true)
              DisclosureChevron()
            }
          } label: {
            Label(tr("Contacts"), systemImage: "person.2.fill").labelStyle(Tile(.green))
          }
        }
        .tint(Color(.label))
        .accessibilityIdentifier("account.contacts")
        NavigationLink {
          BlockedPage()
        } label: {
          Label(tr("Blocked"), systemImage: "hand.raised.fill").labelStyle(Tile(.red))
        }
        .accessibilityIdentifier("account.blocked")
      }
      Section {
        // App Review 5.1.1(v): deleting is easy to find, no page between.
        Button {
          let client = accounts.client
          Task {
            // Friends only this device has, as it waits for another one: told before anything else.
            notSaved = await (try? Hub.run { client?.waitsForDevice() ?? 0 }) ?? 0 > 0
            signingOut = account
          }
        } label: {
          Label(tr("Sign Out"), systemImage: "rectangle.portrait.and.arrow.right").labelStyle(Tile(.gray))
        }
        .tint(Color(.label))
        .disabled(deletingAccount)
        .accessibilityIdentifier("account.signOut")
        // An alert with Cancel on every screen: iOS 26 shows a confirmation dialog as a popover at its row, without
        // Cancel (closed only by a tap beside it), on the iPhone Duo and wide windows as well.
        .alert(tr("Sign Out?"), isPresented: $signingOut.isPresent, presenting: signingOut) { _ in
          Button(tr("Sign Out"), role: .destructive) { reset() }
          Button(tr("Cancel"), role: .cancel) {}
        } message: { account in
          // In a vault its doors say it: a recovery key made there, or on another device, is not in `secured`.
          let safe = account.secured
            || (accounts.hasVault && (!accounts.vaultPasskeys.isEmpty || accounts.vaultHasRecoveryKey))
          if notSaved {
            Text(tr("Friends added on this device haven’t been saved to your account yet. Open Yo on another device first, or they’ll be lost."))
          } else if RecoveryWords.unsaved {
            Text(tr("Your recovery key was not saved. If you shared it, it won’t bring your account back."))
          } else if !safe {
            Text(tr("Your account isn’t secured. Set up recovery methods to access your account."))
          } else if accounts.recoveryNeedsAttention(hasRecoveryKey: hasRecoveryKey) {
            Text(tr("Check that you still have your recovery key."))
          }
        }
      } footer: {
        // A footer link as iOS Settings writes them, still easy to find (App Review 5.1.1(v)).
        Button {
          showingDelete = true
        } label: {
          (Text(tr("Leaving Yo for good?") + " ").foregroundStyle(.secondary)
            + Text(tr("Delete Your Account")).foregroundStyle(Color.amethyst))
            .font(.footnote)
        }
        .buttonStyle(.plain)
        .disabled(deletingAccount)
        .accessibilityLabel(tr("Delete Your Account"))
        .accessibilityIdentifier("account.delete")
      }
    }
    .accessibilityIdentifier("account.page")
    .navigationTitle(account.username)
    .navigationBarTitleDisplayMode(.inline)
    .toolbar {
      ToolbarItem(placement: .principal) {
        RoundTripTitle(name: account.username, dot: true, client: accounts.client)
      }
    }
    // Deleting gets the whole height, its own sheet over the settings.
    .sheet(isPresented: $showingDelete) {
      NavigationStack {
        deletePage(account)
          .toolbar {
            ToolbarItem(placement: .cancellationAction) {
              Button(tr("Cancel"), systemImage: "xmark") { showingDelete = false }
            }
          }
      }
      .presentationDetents([.large])
      .presentationDragIndicator(.hidden)
      .systemAppearance().appObjects()
    }
    .sheet(
      isPresented: $showingRecoveryKey,
      onDismiss: {
        if keptKey {
          keptKey = false
          showingSecurity = true
        }
      }
    ) {
      RecoveryKeySheet(
        close: { showingRecoveryKey = false },
        done: {
          keptKey = true
          showingRecoveryKey = false
        }
      ).systemAppearance().appObjects()
    }
    .navigationDestination(isPresented: $showingSecurity) {
      AccountSecurityPage(account: account, hasRecoveryKey: hasRecoveryKey)
    }
    .task { await accounts.refreshVault() }
  }

  private func deletePage(_ account: Account) -> some View {
    let confirmed = Username.skeleton(deleteTyped) == Username.skeleton(account.username)
    // The button stays in sight above the keyboard while the name is typed, and Return deletes.
    return ScrollViewReader { proxy in
      Form {
        Section {
          VStack(spacing: 16) {
            Image(systemName: "exclamationmark.triangle.fill")
              .font(.system(size: 56))
              .foregroundStyle(Color.red)
              .accessibilityHidden(true)
            Text(tr("Delete Your Account"))
              .font(.largeTitle.bold())
              .multilineTextAlignment(.center)
          }
          .frame(maxWidth: .infinity)
          .padding(.vertical, 16)
          .listRowBackground(Color.clear)
          .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0))
        }
        Section {
          Label(tr("Username “%@” is free again.", account.username), systemImage: "person.crop.circle.badge.xmark")
          Label(tr("Friends can’t reach you anymore."), systemImage: "person.2.slash")
          Label(tr("Can’t be undone."), systemImage: "exclamationmark.triangle")
          if accounts.hasVault ? !accounts.vaultPasskeys.isEmpty : account.byPasskey {
            Label(tr("Delete the passkey yourself."), systemImage: "key")
          }
        }
        Section {
          TextField(tr("Type %@ to confirm.", account.username), text: $deleteTyped)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .submitLabel(.go)
            .onSubmit {
              if confirmed && !deletingAccount { Task { await deleteAccount() } }
            }
        }
        Section {
          Button(role: .destructive) {
            Task { await deleteAccount() }
          } label: {
            if deletingAccount {
              ProgressView().frame(maxWidth: .infinity)
            } else {
              Text(tr("Delete Account")).frame(maxWidth: .infinity)
            }
          }
          .tint(Color.red)
          .disabled(!confirmed || deletingAccount)
          .id(Self.deleteButton)
        }
      }
      // Once the keyboard is up (and the form's bottom inset with it), not on a timer.
      .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidShowNotification)) { _ in
        withAnimation { proxy.scrollTo(Self.deleteButton, anchor: .bottom) }
      }
    }
    .navigationTitle(tr("Delete Account"))
    .navigationBarTitleDisplayMode(.inline)
    .onDisappear { deleteTyped = "" }
    .problemAlert(tr("Unable to Delete Account"), $deleteProblem, ok: tr("OK"))
  }

  private static let deleteButton = "account.deleteButton"

  private func deleteAccount() async {
    guard await authenticated(tr("Delete your account.")) else { return }
    deletingAccount = true
    defer { deletingAccount = false }
    do {
      try await accounts.deleteAccount()
      reset()
    } catch {
      deleteProblem = Problems.words(for: error)
    }
  }

  private func authenticated(_ reason: String) async -> Bool {
    (try? await LAContext().evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)) == true
  }

  private func reset() {
    // Settings' language belongs to this device, not to the account: it stays.
    let language = UserDefaults.standard.string(forKey: SettingsLanguage.key)
    if let domain = Bundle.main.bundleIdentifier {
      UserDefaults.standard.removePersistentDomain(forName: domain)
    }
    UserDefaults.standard.set(language, forKey: SettingsLanguage.key)
    Onboarding.signedOutThisRun = true  // no silent sign-in until the next cold start
    dismissSettings()
    accounts.signOut()
  }
}

/// Account Security: Yo's own backup, then the ways back on a new phone, each with its switch.
@MainActor
struct AccountSecurityPage: View {
  let account: Account
  let hasRecoveryKey: Bool
  @Environment(AccountStore.self) private var accounts
  @Environment(\.scenePhase) private var scenePhase
  @State private var syncFailed = false
  /// `keychainOpens`; not known yet: as the item says.
  @State private var keychainOpens = true
  /// The vault's doors with no row of their own here (another device's cloud copy), and what to add.
  @State private var ways: WaysBack?
  @State private var showingRecoveryKey = false
  @State private var showingPasskey = false
  @State private var showingRecoveryHelp = false
  @State private var turningOffKey = false
  @State private var turningOffPasskey = false
  @State private var busy = false
  @State private var problem: String?

  /// The ways back once the vault as the hub has it is here: another device may have renewed the door.
  private func refresh() async {
    await accounts.refreshVault(sync: true)
    await readWays()
  }

  private func readWays() async {
    keychainOpens = await accounts.keychainOpens()
    ways = await accounts.waysBack()
  }

  var body: some View {
    let keySaved = accounts.recoveryKeyOn(hasRecoveryKey: hasRecoveryKey)
    let passkeyOn = accounts.hasVault ? !accounts.vaultPasskeys.isEmpty : (account.byPasskey && account.passkeyAuth == true)
    Form {
      Section {
        AccountSyncRow(client: accounts.client, failed: $syncFailed)
          .accessibilityIdentifier("security.accountSync")
      }
      Section {
        // On opens the key's screen (saved there through the share sheet); off makes the saved key stop working.
        Toggle(
          isOn: Binding(
            get: { keySaved },
            set: { if $0 { showingRecoveryKey = true } else { turningOffKey = true } })
        ) {
          HStack(spacing: 8) {
            Label {
              VStack(alignment: .leading, spacing: 2) {
                Text(tr(ProductText.recoveryKey.english))
                if RecoveryRules.keyNotConfirmed(vault: accounts.hasVault, door: accounts.vaultHasRecoveryKey, on: keySaved) {
                  Text(tr("Not confirmed")).font(.footnote).foregroundStyle(.secondary)
                }
              }
            } icon: {
              Image(systemName: "key.fill")
            }
            .labelStyle(Tile(.amethyst))
            if accounts.recoveryNeedsAttention(hasRecoveryKey: hasRecoveryKey) { RecoveryBadge() }
            // While on, the eye left of the switch opens the key's screen again, to show or save it. With the vault
            // the key is on no phone (issue #20): the screen makes a new one instead, shown once.
            if keySaved {
              Spacer()
              Button { showingRecoveryKey = true } label: {
                // The eye alone was a 25 × 15 pt target beside the switch.
                Image(systemName: accounts.hasVault ? "arrow.triangle.2.circlepath" : "eye")
                  .frame(minWidth: 44, minHeight: 44).contentShape(.rect)
              }
                .buttonStyle(.borderless)
                .tint(.amethyst)
                .accessibilityLabel(keyAction)
                .accessibilityIdentifier("security.showKey")
            }
          }
        }
        .accessibilityIdentifier("security.recoveryKey")
        .accessibilityActions {
          if keySaved { Button(keyAction) { showingRecoveryKey = true } }
        }
        if accounts.hasVault {
          // Vault accounts hold several passkeys on a page of their own (Oy spec 2.6).
          NavigationLink {
            PasskeysPage()
          } label: {
            LabeledContent {
              Text(
                !accounts.vaultPasskeys.isEmpty
                  ? "\(accounts.vaultPasskeys.count)" : accounts.passkeyToConfirm ? tr("Not confirmed") : tr("Off"))
                .foregroundStyle(.secondary)
            } label: {
              Label(tr("Passkeys"), systemImage: "faceid").labelStyle(Tile(.amethyst))
            }
          }
          .accessibilityIdentifier("security.passkeys")
        } else {
          // On opens the passkey's screen; it is on once tried there.
          Toggle(
            isOn: Binding(
              get: { passkeyOn },
              set: { if $0 { showingPasskey = true } else { turningOffPasskey = true } })
          ) {
            Label(tr(ProductText.passkey.english), systemImage: "faceid").labelStyle(Tile(.amethyst))
          }
          .accessibilityIdentifier("security.passkey")
        }
        // Follows the iCloud Keychain in iOS Settings; Yo has no switch of its own for it.
        Toggle(isOn: .constant(accounts.keychainRecoveryActive && keychainOpens)) {
          Label(tr("iCloud Keychain"), systemImage: "icloud.fill").labelStyle(Tile(.amethyst))
        }
        .disabled(true)
        .accessibilityIdentifier("security.keychainRecovery")
        // Another device's (an Android's Google backup, another iPhone's keychain): nothing here changes it.
        if let cloud = ways?.cloud {
          LabeledContent {
            Text(tr(cloud)).foregroundStyle(.secondary)
          } label: {
            Label {
              VStack(alignment: .leading, spacing: 2) {
                Text(tr("Cloud Backup"))
                Text(tr("On another device")).font(.footnote).foregroundStyle(.secondary)
              }
            } icon: {
              Image(systemName: "cloud.fill")
            }
            .labelStyle(Tile(.amethyst))
          }
          .accessibilityIdentifier("security.cloudBackup")
        }
      } header: {
        HStack {
          Text(tr(ProductText.accountRecovery.english))
          Spacer()
          Button(tr("How Account Recovery Works"), systemImage: "info.circle") { showingRecoveryHelp = true }
            .labelStyle(.iconOnly)
            .contentShape(.rect.inset(by: -13))  // 18 pt drawn, 44 pt to touch, without a taller header
            .accessibilityIdentifier("security.howRecoveryWorks")
        }
      } footer: {
        switch ways?.nudge ?? .none {
        case .none: Text(tr("The recovery key or a passkey brings your account back on a new phone."))
        case .secondWay: Text(tr("Add a second way back: save your recovery key or add a passkey."))
        case .onlyLinkedDevices:
          Text(tr("Only your linked devices can get into your account. Save your recovery key or add a passkey now."))
            .foregroundStyle(.red)
        case .onlyThisDevice:
          Text(tr("Only this device can get into your account. Save your recovery key or add a passkey now."))
            .foregroundStyle(.red)
        }
      }
      .disabled(busy)
    }
    // Fits the half-height sheet without scrolling: compact sections from a small top margin.
    .listSectionSpacing(.compact)
    .contentMargins(.top, 8, for: .scrollContent)
    .scrollBounceBehavior(.basedOnSize)
    .accessibilityIdentifier("security.page")
    .navigationTitle(tr("Security"))
    .task {
      keychainOpens = await accounts.keychainOpens()
      await refresh()
    }
    // A key or a passkey saved, made or turned off, the account moved into its vault, or a device come or gone.
    .onChange(of: accounts.waysKey) { Task { await readWays() } }
    // Back in front: iCloud turned on or off in Settings, another device come or gone.
    .onChange(of: scenePhase) { if scenePhase == .active { Task { await refresh() } } }
    .sheet(isPresented: $showingRecoveryHelp) { RecoveryHelpSheet().systemAppearance().appObjects() }
    .sheet(isPresented: $showingRecoveryKey) { RecoveryKeySheet(close: { showingRecoveryKey = false }).systemAppearance().appObjects() }
    .sheet(isPresented: $showingPasskey) { PasskeySheet(close: { showingPasskey = false }).systemAppearance().appObjects() }
    .alert(tr("Turn Off Recovery Key?"), isPresented: $turningOffKey) {
      // With the vault the new key is shown to nobody (kept nowhere, issue #20): the one saved opens nothing, and no
      // one holds the new one. That is off; turning it on makes a new one, shown once.
      Button(tr("Turn Off"), role: .destructive) { change { _ = try await accounts.newRecoveryKey() } }
      Button(tr("Cancel"), role: .cancel) {}
    } message: {
      Text(
        passkeyOn
          ? tr("Your saved recovery key will stop working.")
          : tr("Your saved recovery key will stop working. Only iCloud Keychain will remain. If you lose access to it, you may lose your account.")
      )
    }
    .alert(tr("Turn Off Passkey?"), isPresented: $turningOffPasskey) {
      Button(tr("Turn Off"), role: .destructive) { change { try await accounts.removePasskey() } }
      Button(tr("Cancel"), role: .cancel) {}
    } message: {
      Text(
        accounts.wordsSaved
          ? tr("Delete the passkey in your password manager too.")
          : tr("Only iCloud Keychain will remain. If you lose access to it, you may lose your account. Delete the passkey in your password manager too.")
      )
    }
    .settingsProblemAlert($problem)
  }

  /// What the key's screen offers: with the vault a new key (the one saved is on no phone), else showing it again.
  private var keyAction: String {
    accounts.hasVault ? RecoveryKeySheet.createNew : tr(ProductText.showOrSaveKey.english)
  }

  /// One change at a time; the switches wait meanwhile.
  private func change(_ work: @escaping @MainActor () async throws -> Void) {
    guard !busy else { return }
    busy = true
    Task {
      defer { busy = false }
      do { try await work() } catch {
        if !Passkeys.isCancellation(error) { problem = Problems.words(for: error) }
      }
    }
  }
}

extension AccountStore {
  /// Neither a saved recovery key nor the passkey can bring the account back: the badge asks for the key, which
  /// alone is enough.
  func recoveryNeedsAttention(hasRecoveryKey: Bool) -> Bool {
    let passkeyOn = hasVault
      ? !vaultPasskeys.isEmpty
      : (account?.byPasskey == true && account?.passkeyAuth == true)
    return !passkeyOn && !recoveryKeyOn(hasRecoveryKey: hasRecoveryKey)
  }

  /// The recovery key can bring the account back, and the person has it: the switch and the badge alike.
  func recoveryKeyOn(hasRecoveryKey: Bool) -> Bool {
    RecoveryRules.keyOn(
      vault: hasVault, confirmed: vaultRecoveryKeyConfirmed, secured: account?.secured == true, saved: wordsSaved,
      here: hasRecoveryKey)
  }
}
