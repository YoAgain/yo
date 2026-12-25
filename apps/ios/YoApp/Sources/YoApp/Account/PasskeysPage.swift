// Settings › Account › Security › Passkeys (Oy spec 2.6, vault accounts only): list, add, rename and remove passkey doors.
import AuthenticationServices
import SwiftUI
import YoCore

@MainActor
struct PasskeysPage: View {
  @Environment(AccountStore.self) private var accounts
  @State private var adding = false
  @State private var busy = false
  @State private var renaming: VaultPasskey?
  @State private var newName = ""
  @State private var removing: VaultPasskey?
  @State private var problem: String?
  @State private var showingRecoveryKey = false
  @State private var askingWhich = false
  /// The new key made with a removal, shown once on the key's screen (kept nowhere, issue #20).
  @State private var freshKey: String?

  /// Passkeys the page lets an account add: a short list one can tell apart (the core takes up to `maxPasskeys()`).
  static let limit = 5

  private var passkeys: [VaultPasskey] { accounts.vaultPasskeys }
  private var atLimit: Bool { passkeys.count >= min(Self.limit, Int(maxPasskeys())) }

  var body: some View {
    Form {
      Section {
        Button {
          if accounts.asksForPasskey { askingWhich = true } else { Task { await add() } }
        } label: {
          HStack {
            Label(tr("Add Passkey"), systemImage: "plus").labelStyle(Tile(.amethyst))
            Spacer(minLength: 0)
            if adding { ProgressView() }
          }
        }
        .tint(Color(.label))
        .disabled(busy || atLimit)
        .accessibilityIdentifier("passkeys.add")
      } header: {
        Text(
          tr("Each passkey can bring your account back on a new phone. Add one on each security key or password manager you use.")
        )
        .textCase(nil)
      } footer: {
        if atLimit {
          Text(tr("You can have up to %lld passkeys. Remove one to add another.",
            one: "You can have up to %lld passkey. Remove it to add another.", count: Self.limit))
        }
      }
      if accounts.passkeyToConfirm {
        Section {
          HStack {
            Label {
              VStack(alignment: .leading, spacing: 2) {
                Text(tr("Passkey"))
                Text(tr("Not confirmed"))
                  .font(.footnote)
                  .foregroundStyle(.secondary)
              }
            } icon: {
              Image(systemName: "person.badge.key.fill")
            }
            .labelStyle(Tile(.amethyst))
            Spacer(minLength: 0)
            Button(tr("Confirm")) { Task { await add(confirming: true) } }
              .buttonStyle(.borderless)
              .disabled(busy)
              .accessibilityIdentifier("passkeys.confirm")
          }
        } footer: {
          Text(tr("Confirm it once so it keeps bringing your account back."))
        }
      }
      if !passkeys.isEmpty {
        Section {
          ForEach(passkeys) { passkey in
            HStack {
              Label {
                VStack(alignment: .leading, spacing: 2) {
                  Text(passkey.settingsName)
                  Text(tr("Added %@", passkey.settingsAddedText))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                }
              } icon: {
                Image(systemName: "person.badge.key.fill")
              }
              .labelStyle(Tile(.amethyst))
              Spacer(minLength: 0)
              Menu {
                Button(tr("Rename"), systemImage: "pencil") {
                  newName = passkey.name ?? ""
                  renaming = passkey
                }
                Button(tr("Remove"), systemImage: "trash", role: .destructive) {
                  removing = passkey
                }
              } label: {
                Image(systemName: "ellipsis.circle")
                  .frame(minWidth: 44, minHeight: 44)
                  .contentShape(.rect)
              }
              .buttonStyle(.borderless)
              .tint(.secondary)
              .disabled(busy)
              .accessibilityLabel(tr("Actions for %@", passkey.settingsName))
            }
          }
        }
      }
    }
    .navigationTitle(tr("Passkeys"))
    .navigationBarTitleDisplayMode(.inline)
    .toolbar(.visible, for: .navigationBar)
    .listSectionSpacing(.compact)
    .scrollBounceBehavior(.basedOnSize)
    .accessibilityIdentifier("passkeys.page")
    .task { await accounts.refreshVault(sync: true) }
    .refreshable { await accounts.refreshVault(sync: true) }
    .alert(tr("Do You Already Have a Passkey?"), isPresented: $askingWhich) {
      Button(tr("Confirm")) { Task { await add(confirming: true) } }
      Button(tr("Create New")) { Task { await add() } }
      Button(tr("Cancel"), role: .cancel) {}
    } message: {
      Text(tr("A new one may replace it in your password manager."))
    }
    .alert(tr("Rename Passkey"), isPresented: $renaming.isPresent) {
      TextField(tr("Name"), text: $newName)
      Button(tr("Save")) {
        if let passkey = renaming {
          let name = String(newName.prefix(32))
          Task { await rename(passkey, to: name) }
        }
      }
      Button(tr("Cancel"), role: .cancel) { renaming = nil }
    } message: {
      Text(tr("Only your devices can read it."))
    }
    .onChange(of: newName) { _, value in
      if value.count > 32 { newName = String(value.prefix(32)) }
    }
    .alert(tr("Remove %@?", removing?.settingsName ?? ""), isPresented: $removing.isPresent) {
      Button(tr("Remove"), role: .destructive) {
        if let passkey = removing { Task { await remove(passkey) } }
      }
      Button(tr("Remove and New Recovery Key"), role: .destructive) {
        if let passkey = removing { Task { await remove(passkey, newRecoveryKey: true) } }
      }
      Button(tr("Cancel"), role: .cancel) { removing = nil }
    } message: {
      Text(removeMessage)
    }
    // Swiped away too: the new key is forgotten here (shown once, kept nowhere).
    .sheet(isPresented: $showingRecoveryKey, onDismiss: { freshKey = nil }) {
      RecoveryKeySheet(close: { showingRecoveryKey = false; freshKey = nil }, fresh: freshKey).systemAppearance()
        .appObjects()
    }
    .settingsProblemAlert($problem)
  }

  /// Whoever opened the vault through a passkey may know what it holds, the recovery key too: removing the passkey
  /// stops it from now on, a new recovery key stops what it may have seen.
  private var removeMessage: String {
    let suspicion = tr("If someone might have used it: also make a new Recovery Key.")
    if passkeys.count == 1 && !accounts.vaultRecoveryKeyConfirmed {
      return tr("Without a passkey or a saved recovery key, your account may be lost with this phone. Save your recovery key first.") + " " + suspicion
    }
    return tr("It can’t bring your account back any more. Delete it in your password manager or on the security key too.") + " " + suspicion
  }

  /// `confirming`: the passkey the account has already, instead of a new one.
  private func add(confirming: Bool = false) async {
    guard !busy, !atLimit else { return }
    busy = true
    adding = true
    defer {
      busy = false
      adding = false
    }
    do {
      // Another device may have added some meanwhile.
      await accounts.refreshVault(sync: true)
      guard !atLimit else { return }
      if confirming { try await accounts.confirmVaultPasskey() } else { try await accounts.addVaultPasskey() }
    } catch {
      if Passkeys.isCancellation(error) { return }
      if Passkeys.isExcluded(error) {
        problem = tr("This password manager or key already has a passkey for your account.")
      } else if error is AccountError || error is YoError || (error as NSError).domain == NSURLErrorDomain {
        problem = Problems.words(for: error)
      } else if (error as NSError).domain == ASAuthorizationError.errorDomain {
        problem = tr("Couldn’t add passkey. Try again.")
      } else {
        problem = Problems.words(for: error)
      }
    }
  }

  private func rename(_ passkey: VaultPasskey, to name: String) async {
    guard !busy else { return }
    busy = true
    defer { busy = false }
    do {
      try await accounts.renameVaultPasskey(passkey.id, name: name)
    } catch {
      problem = Problems.words(for: error)
    }
  }

  /// `newRecoveryKey`: then a new recovery key (the vault re-keys without asking any passkey), shown to be saved.
  private func remove(_ passkey: VaultPasskey, newRecoveryKey: Bool = false) async {
    guard !busy else { return }
    busy = true
    defer { busy = false }
    do {
      try await accounts.removeVaultPasskey(passkey.id)
    } catch {
      problem = Problems.words(for: error)
      return
    }
    guard newRecoveryKey else { return }
    do {
      freshKey = try await accounts.newRecoveryKey()
      showingRecoveryKey = true
    } catch {
      // The passkey is out already: said so, and where the new key is made by hand.
      problem = tr("The passkey is removed, but no new recovery key was made: %@", Problems.words(for: error)) + " "
        + tr("Turn the recovery key off and on again in Security to make one.")
    }
  }
}

extension VaultPasskey {
  /// `displayName` in Settings' language.
  @MainActor var settingsName: String { name ?? tr("Passkey") }

  /// `addedText` in Settings' language.
  @MainActor var settingsAddedText: String {
    created.formatted(Date.FormatStyle(date: .abbreviated, time: .omitted).locale(SettingsLanguage.shared.locale))
  }
}
