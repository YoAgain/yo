import SwiftUI
import UIKit
import YoCore

/// The one red dot, of an account without a way back and of an unread support reply (a dot, not a count: the way there
/// is the same). iOS's system red with a thin white ring, as on Android. A picture in its own colours: on the Yo button the
/// bar's glass shines through anything drawn. `label`: what VoiceOver says; nil on the Yo button, which says it itself.
struct RedDot: View {
  var label: String?

  private static let picture = UIGraphicsImageRenderer(size: CGSize(width: 12, height: 12)).image { _ in
    UIColor.white.setFill()
    UIBezierPath(ovalIn: CGRect(x: 0, y: 0, width: 12, height: 12)).fill()
    UIColor(red: 1, green: 0x3B / 255, blue: 0x30 / 255, alpha: 1).setFill()
    UIBezierPath(ovalIn: CGRect(x: 1.5, y: 1.5, width: 9, height: 9)).fill()
  }

  var body: some View {
    Image(uiImage: Self.picture).renderingMode(.original)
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
