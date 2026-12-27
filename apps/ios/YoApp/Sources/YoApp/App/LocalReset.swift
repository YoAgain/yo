import Foundation

/// Files and preferences only: keychain policy belongs to the caller.
enum LocalReset {
  /// What of the App Group and the app's folders outlasts it.
  static func stays(_ name: String, generation: String) -> Bool {
    if name == "yo-state.lock." + generation { return true }
    // A sign-out's state kept aside until the hub stopped waking this phone (`PushOff`), and its lock.
    if name == PushOff.folderName || name == PushOff.folderName + ".lock" { return true }
    // This install's own device, for its next sign-in to clean up (OwnDeviceCleanup).
    if name == OwnDeviceCleanup.fileName { return true }
    // "Send Crashes" off is this phone's, not the account's: only the person has it on again.
    if name == ReportsOff.fileName { return true }
    if name == "Library" { return true }  // the App Group's Preferences go below
    // The container's own record (.com.apple.mobile_container_manager.metadata.plist): without it iOS took the
    // App Group for gone and gave the app a new, empty one at its next start, so the account signed in after a
    // Sign Out did not open after the app was closed ("Can't Open Your Account", gone: shared, key).
    return name.hasPrefix(".com.apple.")
  }

  static func wipe() {
    // Still without its file (a full phone, a build before)? There may be room for it now, and below again.
    let reportsOff = !Diagnostics.reportsOn
    if reportsOff { try? ReportsOff.keep() }
    // Fence existing turns before removing anything. Preserve this coordination value when clearing defaults.
    SharedStateFile.rotateLock()
    let generation = SharedStateFile.generation
    let files = FileManager.default
    var places: [URL] = []
    if let group = files.containerURL(forSecurityApplicationGroupIdentifier: ShareBridge.group) { places.append(group) }
    for directory in [FileManager.SearchPathDirectory.documentDirectory, .applicationSupportDirectory, .cachesDirectory] {
      if let url = files.urls(for: directory, in: .userDomainMask).first { places.append(url) }
    }
    places.append(files.temporaryDirectory)
    for place in places {
      for item in (try? files.contentsOfDirectory(at: place, includingPropertiesForKeys: nil)) ?? [] {
        if !stays(item.lastPathComponent, generation: generation) { try? files.removeItem(at: item) }
      }
    }
    if let group = files.containerURL(forSecurityApplicationGroupIdentifier: ShareBridge.group) {
      let library = group.appending(path: "Library")
      for item in (try? files.contentsOfDirectory(at: library, includingPropertiesForKeys: nil)) ?? []
      where item.lastPathComponent != "Preferences" { try? files.removeItem(at: item) }
    }
    let defaults = UserDefaults(suiteName: ShareBridge.group)
    defaults?.setPersistentDomain([SharedStateFile.generationKey: generation], forName: ShareBridge.group)
    defaults?.synchronize()
    if let id = Bundle.main.bundleIdentifier { UserDefaults.standard.removePersistentDomain(forName: id) }
    if reportsOff { try? ReportsOff.keep() }
  }
}
