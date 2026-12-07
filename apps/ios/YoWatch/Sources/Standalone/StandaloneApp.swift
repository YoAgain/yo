// The watch as a device of its own (#31), a target apart (YoWatchStandalone in project.yml): built and tested, never
// shipped. The shipped watch app (YoWatch) stays the iPhone's companion and does not compile this folder.
import SwiftUI

@main struct YoWatchStandaloneApp: App {
  var body: some Scene {
    WindowGroup { StandaloneRootView().tint(.amethyst) }
  }
}
