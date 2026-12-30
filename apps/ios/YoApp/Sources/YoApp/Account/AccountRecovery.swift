import SwiftUI
import UIKit
import YoCore

/// The one red dot, of an account without a way back and of an unread support reply (a dot, not a count: the way there
/// is the same). `label`: what VoiceOver says; nil on the Yo button, which says it itself.
struct RedDot: View {
  var label: String?
  var body: some View {
    Circle().fill(.red).frame(width: 10, height: 10)
      .accessibilityLabel(label ?? "")
      .accessibilityHidden(label == nil)
  }
}

/// "How Account Recovery Works".
struct RecoveryHelpSheet: View {
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    NavigationStack {
      ScrollView {
        VStack(alignment: .leading, spacing: 24) {
          Text(tr("Your account is protected by an account key that only your devices hold."))
            .foregroundStyle(.secondary)
          item(
            "key.icloud.fill", tr("iCloud Keychain"),
            tr("Yo keeps a key to your account in this device’s keychain. With iCloud Keychain turned on, your other Apple devices can sign in to Yo."))
          item(
            "faceid", tr("Passkey"),
            tr("Optionally, back up your account key with a passkey. Face ID or your password manager unlocks it on a new device."))
          item(
            "key.fill", tr("Recovery Key"),
            tr("Optionally, keep a recovery key. Enter it on another device to get your account back."))
          item(
            "arrow.triangle.2.circlepath.icloud.fill", tr("Account Backup"),
            tr("Your contacts, groups and settings are kept on Yo’s server, encrypted with a key made from your account key, so a new device finds them again. Yos, photos and videos aren’t backed up."))
          Text(
            tr("Account Backup is end-to-end encrypted. Yo’s server stores it but can’t read it.")
          )
          .font(.footnote)
          .foregroundStyle(.secondary)
        }
        .padding(20)
      }
      .background(Color(.systemGroupedBackground))
      .navigationTitle(tr("Account Security"))
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .confirmationAction) {
          Button(tr("Done"), systemImage: "checkmark") { dismiss() }
        }
      }
    }
    .presentationDetents([.large])
    .presentationDragIndicator(.hidden)
  }

  private func item(_ symbol: String, _ title: String, _ text: String) -> some View {
    HStack(alignment: .top, spacing: 14) {
      Image(systemName: symbol)
        .font(.title2)
        .foregroundStyle(Color.amethyst)
        .frame(width: 32)
        .accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 4) {
        Text(title).font(.headline)
        Text(text).foregroundStyle(.secondary)
      }
    }
    .accessibilityElement(children: .combine)
  }
}
