import Foundation
import YoCore

/// A removal that did not happen, for who waits for it (the new device's place, `DeviceLinkSheet`).
struct NotRemoved: LocalizedError {
  let problem: ProductProblem
  var errorDescription: String? { productProblemText(problem: problem, lang: .english) }
}

/// Settings › Devices › Remove: the device is off the list at the tap, its removal goes on here, one after the other,
/// also with the page closed, and with the next start if Yo ended meanwhile. The core has the rules (`DeviceRemovals`):
/// only the hub's own list says that one failed; without a connection it is still under way.
@MainActor @Observable
final class RemovedDevices {
  /// Counts what became of a removal: the pages look again.
  private(set) var changes = 0
  @ObservationIgnored private var removals: DeviceRemovals?
  @ObservationIgnored private var client: () -> YoClient? = { nil }
  @ObservationIgnored private var wentOut: () -> Void = {}
  @ObservationIgnored private var running = false
  @ObservationIgnored private var pause: Task<Void, Never>?
  @ObservationIgnored private var banner: String?

  /// Never in a backup: another phone would take out what this one was asked to.
  private static var file: URL? {
    FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: ShareBridge.group)?
      .appending(path: "device-removals")
  }

  /// The account is open: what was under way goes on, what failed unseen is told. `client`: the account's at each try.
  func open(_ user: String, client: @escaping () -> YoClient?, wentOut: @escaping () -> Void) {
    (self.client, self.wentOut) = (client, wentOut)
    if removals == nil {
      removals = DeviceRemovals.open(user: user, saved: Self.file.flatMap { try? String(contentsOf: $0, encoding: .utf8) })
      changes += 1
    }
    tell()
    go()
  }

  /// Signed out, or this device is out itself.
  func close() {
    removals = nil
    if let file = Self.file { try? FileManager.default.removeItem(at: file) }
    unsay()
    pause?.cancel()
    changes += 1
  }

  func remove(_ device: OwnDevice) {
    guard let removals else { return }
    removals.add(number: device.number, createdAtMs: device.created, name: device.settingsName)
    changed()
    go()
  }

  /// The hub's list without those going.
  func shown(_ devices: [YoDevice]) -> [YoDevice] {
    _ = changes
    return removals?.shown(devices: devices) ?? devices
  }

  func gone(_ device: YoDevice) -> Bool { removals?.gone(number: device.number, createdAtMs: device.createdAtMs) == true }

  func failed(_ device: OwnDevice) -> Bool {
    _ = changes
    return removals?.failed(number: device.number, createdAtMs: device.created) == true
  }

  /// Still under way without a connection.
  var waiting: [String] {
    _ = changes
    return removals?.waiting() ?? []
  }

  /// What failed, for the page that is open: seen with it.
  func seen() -> String? {
    guard let removals, let last = removals.untold().last else { return nil }
    removals.told()
    changed()
    unsay()
    return Self.words(last)
  }

  /// In front again: tried now, and what failed is told again.
  func again() {
    tell()
    if waiting.isEmpty { go() } else { pause?.cancel() }
  }

  /// `banner`: one line; the page has room for what to do.
  private static func words(_ failed: YoRemovalFailed, banner: Bool = false) -> String {
    let what = tr("%@ wasn’t removed", failed.removal.name)
    if failed.problem == .openOtherDevice {
      if banner { return what + ": " + tr(ProductText.openOtherDevice.english) }
      return tr("%1$@ wasn’t removed because this device can’t remove others yet. Open Yo on your other device, then try again. If you no longer have it, sign in on a new device with your passkey or recovery key and remove %1$@ there.", failed.removal.name)
    }
    return failed.problem.map { what + ": " + productProblemText(problem: $0, lang: .english) } ?? what
  }

  /// With the page closed: the banner over the list, until it is tapped (then it is tried again) or the page shows it.
  private func tell() {
    guard let removals, let last = removals.untold().last else { return }
    let text = Self.words(last, banner: true)
    banner = text
    Problems.shared.say(text, stays: true) { [weak self] in
      guard let self, let removals = self.removals else { return }
      for failed in removals.untold() {
        removals.add(number: failed.removal.number, createdAtMs: failed.removal.createdAtMs, name: failed.removal.name)
      }
      self.unsay()
      self.changed()
      self.go()
    }
  }

  private func unsay() {
    if let banner { Problems.shared.unsay(banner) }
    banner = nil
  }

  private func changed() {
    changes += 1
    guard var file = Self.file, let removals else { return }
    guard let saved = removals.saved() else { return _ = try? FileManager.default.removeItem(at: file) }
    Diagnostics.attempt {
      try Data(saved.utf8).write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
      var values = URLResourceValues()
      values.isExcludedFromBackup = true
      try file.setResourceValues(values)
    }
  }

  private func go() {
    guard !running else { return pause?.cancel() ?? () }
    running = true
    Task {
      await work()
      running = false
    }
  }

  private func work() async {
    while let removals, let next = removals.next(), let client = client() {
      let taken: YoTakenOut
      do {
        taken = try await Hub.run(reportErrors: false) {
          try client.takeOutDevice(number: next.number, createdAtMs: next.createdAtMs)
        }
      } catch YoError.Replaced {
        return  // the inbox hears of it as well, and signs this phone out
      } catch {
        taken = .unknown
      }
      guard removals === self.removals else { continue }
      let wait = removals.tried(removal: next, taken: taken)
      changed()
      if taken == .gone { wentOut() }
      tell()
      guard wait > 0 else { continue }
      let pause = Task { _ = try? await Task.sleep(for: .milliseconds(wait)) }
      self.pause = pause
      await pause.value
    }
  }
}
