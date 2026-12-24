import SwiftUI
import UIKit
import YoCore

/// Backup status; a tap backs up now.
struct AccountSyncRow: View {
  let client: YoClient?
  @Environment(Inbox.self) private var inbox
  @Environment(AccountStore.self) private var accounts
  @Environment(Friends.self) private var friends
  @State private var savedAt: Date?
  @State private var unavailable = true
  @State private var saving = false
  @Binding var failed: Bool
  @State private var savedNow = false
  @State private var justSaved = false
  @State private var savedTime = trKey("Not Saved")
  /// This device waits for another one of the account (`YoClient.waitsForDevice`): said under the row's name.
  @State private var waits = false

  private var hint: String {
    if ProcessInfo.processInfo.isiOSAppOnMac {
      return tr("Open Yo on one of your other devices. Until then, friends you add here stay on this Mac.")
    }
    return UIDevice.current.userInterfaceIdiom == .pad
      ? tr("Open Yo on one of your other devices. Until then, friends you add here stay on this iPad.")
      : tr("Open Yo on one of your other devices. Until then, friends you add here stay on this iPhone.")
  }

  var body: some View {
    Button { Task { await save() } } label: {
      LabeledContent {
        HStack(spacing: 8) {
          if failed {
            Text(tr("Failed")).foregroundStyle(.orange)
          } else {
            Text(unavailable ? tr("Unavailable") : justSaved ? tr("Just now") : tr(savedTime))
              .foregroundStyle(.secondary)
          }
          let check = unavailable || savedAt == nil || failed ? Check.waiting : Check.ok
          Image(systemName: check.symbol).foregroundStyle(check.color).accessibilityHidden(true)
          if saving { ProgressView().controlSize(.small) }
        }
      } label: {
        Label {
          VStack(alignment: .leading, spacing: 2) {
            Text(tr("Account Backup"))
            if waits { Text(hint).font(.footnote).foregroundStyle(.secondary) }
          }
        } icon: {
          Image(systemName: "icloud.fill")
        }
        .labelStyle(Tile(.blue))
      }
    }
    .foregroundStyle(.primary)
    .disabled(client == nil || saving || savedNow)
    .accessibilityHint(tr("Backs up your account now"))
    .sensoryFeedback(.success, trigger: savedNow) { _, now in now }
    .sensoryFeedback(.error, trigger: failed) { _, now in now }
    .task(id: justSaved) {
      guard justSaved else { return }
      do { try await Task.sleep(for: .seconds(60)) } catch { return }
      justSaved = false
    }
    // A write from elsewhere (the inbox's sync) shows up.
    .task(id: client.map(ObjectIdentifier.init)) {
      while !Task.isCancelled {
        if UIApplication.shared.applicationState != .background { await load() }
        do { try await Task.sleep(for: .seconds(5)) } catch { return }
      }
    }
  }

  private func load() async {
    guard let client else {
      unavailable = true
      return
    }
    do {
      let (ms, waiting) = try await Hub.run { (try client.storageSavedAt(), client.waitsForDevice() != nil) }
      waits = waiting
      savedAt = ms.map { Date(timeIntervalSince1970: Double($0) / 1000) }
      savedTime =
        savedAt.map { date in
          if Calendar.current.isDateInToday(date) {
            return date.formatted(Date.FormatStyle(date: .omitted, time: .shortened).locale(SettingsLanguage.shared.locale))
          }
          if Calendar.current.isDateInYesterday(date) { return trKey("Yesterday") }
          return date.formatted(.dateTime.day().month(.abbreviated).locale(SettingsLanguage.shared.locale))
        } ?? trKey("Pending")
      unavailable = false
    } catch { unavailable = true }
  }

  private func save() async {
    guard client != nil, !saving else { return }
    saving = true
    failed = false
    savedNow = false
    let before = savedAt
    let succeeded = await inbox.maintain(accounts: accounts, friends: friends)
    await load()
    failed = !succeeded || unavailable || savedAt == nil
    savedNow = !failed
    // "Just now" only when a newer backup really landed.
    justSaved = !failed && savedAt != before
    saving = false
    if savedNow {
      do { try await Task.sleep(for: .seconds(1.5)) } catch { return }
      savedNow = false
    }
  }
}
