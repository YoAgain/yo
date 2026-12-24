import Foundation

/// The waits between tries to open the account's state (`AccountStore.open`): 1 s, doubling to 30 s. `wake` (back in
/// front, "Offline" tapped) ends the wait under way; during a try, the wait after it is left out if that try fails, else
/// Yo stood in front with "Offline" for a wait grown in the background. After a wake they grow from 1 s again.
/// tests/open-retry.sh checks it on Linux.
@MainActor
final class OpenRetry {
  private var pause = 1.0
  private var woken = false
  private var sleeping: Task<Void, Never>?

  /// A new round of tries.
  func start() { (pause, woken) = (1, false) }

  func wake() {
    woken = true
    sleeping?.cancel()
  }

  /// How long the next wait is, in seconds; 0 after a wake during the try.
  var next: Double { woken ? 0 : pause }

  /// `most`: sooner than the wait has grown to (the storage full: a try asks the disk alone).
  func wait(most: Double = 30) async {
    let seconds = min(next, most)
    if seconds > 0 {
      let wait = Task<Void, Never> { try? await Task.sleep(for: .seconds(seconds)) }
      sleeping = wait
      await wait.value
      sleeping = nil
    }
    pause = woken ? 1 : min(pause * 2, 30)
    woken = false
  }
}
