import Foundation

@main struct Test {
  @MainActor static func main() async {
    func wait(_ ms: Int) async { try? await Task.sleep(for: .milliseconds(ms)) }
    var over = 0
    let time = SeenTime(.milliseconds(200), seen: true)
    time.start { over += 1 }
    await wait(50)
    time.onScreen(false)
    await wait(500)
    precondition(over == 0 && time.runs, "ran out unseen")
    time.onScreen(true)
    await wait(50)
    precondition(over == 0, "not in full again")
    await wait(500)
    precondition(over == 1 && !time.runs, "never over")

    // Begun behind the home screen: it waits. Stopped: nothing comes any more.
    let hidden = SeenTime(.milliseconds(50), seen: false)
    hidden.start { over += 1 }
    await wait(200)
    precondition(over == 1)
    hidden.stop()
    hidden.onScreen(true)
    await wait(200)
    precondition(over == 1 && !hidden.runs)
    print("ok")
  }
}
