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

  /// Passkeys the page lets an account add: a short list one can tell apart (the core takes up to `maxPasskeys()`).
  static let limit = 5

  private var passkeys: [VaultPasskey] { accounts.vaultPasskeys }
  private var atLimit: Bool { passkeys.count >= min(Self.limit, Int(maxPasskeys())) }

  var body: some View {
    Form {
      Section {
        Button { Task { await add() } } label: {
          HStack {
            Label("Add Passkey", systemImage: "plus").labelStyle(Tile(.amethyst))
            Spacer(minLength: 0)
            if adding { ProgressView() }
          }
        }
        .tint(Color(.label))
        .disabled(busy || atLimit)
        .accessibilityIdentifier("passkeys.add")
      } header: {
        Text(
          "Each passkey can bring your account back on a new phone. Add one on each security key or password manager you use."
        )
        .textCase(nil)
      } footer: {
        if atLimit {
          Text("You can have up to \(Self.limit) passkeys. Remove one to add another.")
        }
      }
      if !passkeys.isEmpty {
        Section {
          ForEach(passkeys) { passkey in
            HStack {
              Label {
                VStack(alignment: .leading, spacing: 2) {
                  Text(passkey.displayName)
                  Text("Added \(passkey.addedText)")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                }
              } icon: {
                Image(systemName: "person.badge.key.fill")
              }
              .labelStyle(Tile(.amethyst))
              Spacer(minLength: 0)
              Menu {
                Button("Rename", systemImage: "pencil") {
                  newName = passkey.name ?? ""
                  renaming = passkey
                }
                Button("Remove", systemImage: "trash", role: .destructive) {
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
              .accessibilityLabel("Actions for \(passkey.displayName)")
            }
          }
        }
      }
    }
    .navigationTitle("Passkeys")
    .navigationBarTitleDisplayMode(.inline)
    .toolbar(.visible, for: .navigationBar)
    .listSectionSpacing(.compact)
    .scrollBounceBehavior(.basedOnSize)
    .accessibilityIdentifier("passkeys.page")
    .task { await accounts.refreshVault(sync: true) }
    .refreshable { await accounts.refreshVault(sync: true) }
    .alert("Rename Passkey", isPresented: $renaming.isPresent) {
      TextField("Name", text: $newName)
      Button("Save") {
        if let passkey = renaming {
          let name = String(newName.prefix(32))
          Task { await rename(passkey, to: name) }
        }
      }
      Button("Cancel", role: .cancel) { renaming = nil }
    } message: {
      Text("Only your devices can read it.")
    }
    .onChange(of: newName) { _, value in
      if value.count > 32 { newName = String(value.prefix(32)) }
    }
    .alert("Remove \(removing?.displayName ?? "")?", isPresented: $removing.isPresent) {
      Button("Remove", role: .destructive) {
        if let passkey = removing { Task { await remove(passkey) } }
      }
      Button("Remove and New Recovery Key", role: .destructive) {
        if let passkey = removing { Task { await remove(passkey, newRecoveryKey: true) } }
      }
      Button("Cancel", role: .cancel) { removing = nil }
    } message: {
      Text(removeMessage)
    }
    .sheet(isPresented: $showingRecoveryKey) {
      RecoveryKeySheet(close: { showingRecoveryKey = false }).systemAppearance().appObjects()
    }
    .problemAlert($problem)
  }

  /// Whoever opened the vault through a passkey may know what it holds, the recovery key too: removing the passkey
  /// stops it from now on, a new recovery key stops what it may have seen.
  private var removeMessage: String {
    let suspicion = "If someone might have used it: also make a new Recovery Key."
    if passkeys.count == 1 && !accounts.vaultRecoveryKeyConfirmed {
      return "Without a passkey or a saved recovery key, your account may be lost with this phone. Save your recovery key first. \(suspicion)"
    }
    return "It can’t bring your account back any more. Delete it in your password manager or on the security key too. \(suspicion)"
  }

  private func add() async {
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
      try await accounts.addVaultPasskey()
    } catch {
      if Passkeys.isCancellation(error) { return }
      if Passkeys.isExcluded(error) {
        problem = "This password manager or key already has a passkey for your account."
      } else if error is AccountError || error is YoError || (error as NSError).domain == NSURLErrorDomain {
        problem = Problems.words(for: error)
      } else if (error as NSError).domain == ASAuthorizationError.errorDomain {
        problem = "Couldn’t add passkey. Try again."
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
      _ = try await accounts.newRecoveryKey()
      showingRecoveryKey = true
    } catch {
      // The passkey is out already: said so, and where the new key is made by hand.
      problem = "The passkey is removed, but no new recovery key was made: \(Problems.words(for: error)) "
        + "Turn the recovery key off and on again in Security to make one."
    }
  }
}
