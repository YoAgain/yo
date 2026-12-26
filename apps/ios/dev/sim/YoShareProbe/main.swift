// The share sheet without another app's "Share": this runs YoShare's own code (the same sources, Yo Dev's App Group) in
// an app of its own, on pictures it holds back as iCloud Photos does (dev/sim.sh share). YO_SHARE has one word for each
// picture: "0" here at once, "12" here after 12 s, "stop" stands still at 30 % and comes when asked again, "never" says
// nothing at all, "fail" cannot be had. Each shows its place, so the one who gets it sees which it is.
// YO_SHARE_REAL=1: iOS's own share sheet with the same pictures instead, where Yo is to be chosen: the extension in its
// own process.
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// How often a picture was asked for.
final class Asked: @unchecked Sendable {
  private let lock = NSLock()
  private var times = 0
  func next() -> Int { lock.withLock { times += 1; return times } }
}

func say(_ words: String) { FileHandle.standardError.write(Data("probe: \(words)\n".utf8)) }

@MainActor func picture(_ place: Int) -> URL {
  let format = UIGraphicsImageRendererFormat()
  format.scale = 1
  let size = CGSize(width: 4032, height: 3024)
  let data = UIGraphicsImageRenderer(size: size, format: format).jpegData(withCompressionQuality: 0.9) { context in
    UIColor(hue: CGFloat(place % 10) / 10, saturation: 0.7, brightness: 0.8, alpha: 1).setFill()
    context.fill(CGRect(origin: .zero, size: size))
    ("\(place)" as NSString).draw(
      at: CGPoint(x: 1500, y: 700), withAttributes: [.font: UIFont.boldSystemFont(ofSize: 1500), .foregroundColor: UIColor.white])
  }
  let url = FileManager.default.temporaryDirectory.appending(path: "share-\(place).jpg")
  try! data.write(to: url)
  return url
}

@MainActor func heldBack(_ word: String, _ place: Int) -> NSItemProvider {
  let (file, asked) = (picture(place), Asked())
  let provider = NSItemProvider()
  provider.registerFileRepresentation(
    forTypeIdentifier: UTType.jpeg.identifier, fileOptions: [], visibility: .all
  ) { done in
    let mine = asked.next()
    say("picture \(place) asked for, time \(mine)")
    let progress = Progress(totalUnitCount: 100)
    Task.detached {
      func steps(_ steps: Int, over seconds: Double) async {
        for step in 1...steps where !progress.isCancelled {
          try? await Task.sleep(for: .seconds(seconds / Double(steps)))
          progress.completedUnitCount = Int64(step)
        }
      }
      switch word {
      case "0": break
      case "never": return
      case "fail":
        try? await Task.sleep(for: .seconds(3))
        return done(nil, false, CocoaError(.fileReadUnknown))
      case "stop":
        if mine == 1 { return await steps(30, over: 3) }
      default: await steps(99, over: Double(word) ?? 5)
      }
      if progress.isCancelled { return done(nil, false, CocoaError(.userCancelled)) }
      progress.completedUnitCount = 100
      done(file, false, nil)
    }
    return progress
  }
  return provider
}

/// What iOS gives an extension: what is shared, and the way to end.
final class ShareContext: NSExtensionContext {
  nonisolated(unsafe) var items: [Any] = []
  nonisolated(unsafe) var ended: @MainActor @Sendable () -> Void = {}
  override var inputItems: [Any] { items }
  override func completeRequest(returningItems items: [Any]?, completionHandler: ((Bool) -> Void)? = nil) {
    say("sheet closed itself")
    let ended = ended
    Task { @MainActor in ended() }
  }
}

final class ProbeDelegate: UIResponder, UIApplicationDelegate {
  func application(_ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]?) -> Bool { true }
  func application(
    _ application: UIApplication, configurationForConnecting session: UISceneSession, options: UIScene.ConnectionOptions
  ) -> UISceneConfiguration {
    let configuration = UISceneConfiguration(name: nil, sessionRole: session.role)
    configuration.delegateClass = ProbeScene.self
    return configuration
  }
}

final class ProbeScene: UIResponder, UIWindowSceneDelegate {
  var window: UIWindow?
  private let context = ShareContext()
  private let state = UILabel()

  // What iOS tells an extension of the app it lies over: here the sheet is that app's own.
  func sceneWillResignActive(_ scene: UIScene) { tell(.NSExtensionHostWillResignActive) }
  func sceneDidBecomeActive(_ scene: UIScene) { tell(.NSExtensionHostDidBecomeActive) }
  func sceneDidEnterBackground(_ scene: UIScene) { tell(.NSExtensionHostDidEnterBackground) }
  private func tell(_ name: Notification.Name) { NotificationCenter.default.post(name: name, object: context) }

  func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
    guard let scene = scene as? UIWindowScene else { return }
    let root = UIViewController()
    root.view.backgroundColor = .darkGray
    state.text = "Sheet open"
    state.textColor = .white
    state.frame = CGRect(x: 20, y: 80, width: 300, height: 40)
    root.view.addSubview(state)
    let window = UIWindow(windowScene: scene)
    window.rootViewController = root
    window.makeKeyAndVisible()
    self.window = window

    let environment = ProcessInfo.processInfo.environment
    let words = (environment["YO_SHARE"] ?? "0").split(separator: ",").map(String.init)
    let providers = words.enumerated().map { heldBack($1, $0 + 1) }
    if environment["YO_SHARE_REAL"] == "1" {
      let sheet = UIActivityViewController(activityItemsConfiguration: UIActivityItemsConfiguration(itemProviders: providers))
      return DispatchQueue.main.async { root.present(sheet, animated: false) }
    }
    let item = NSExtensionItem()
    item.attachments = providers
    context.items = [item]
    context.ended = { [weak self, weak root] in
      root?.dismiss(animated: true)
      self?.state.text = "Sheet closed"
    }
    // Only an extension's controller has a context of iOS's; here the share sheet gets this one.
    let give: @convention(block) (UIViewController) -> NSExtensionContext? = { [context] in $0 is ShareViewController ? context : nil }
    method_setImplementation(
      class_getInstanceMethod(UIViewController.self, #selector(getter: UIViewController.extensionContext))!,
      imp_implementationWithBlock(give))
    let sheet = ShareViewController()
    DispatchQueue.main.async { root.present(sheet, animated: false) }
  }
}

// The extension's own Info.plist names the font.
if let font = Bundle.main.url(forResource: "Montserrat-Bold", withExtension: "ttf") {
  CTFontManagerRegisterFontsForURL(font as CFURL, .process, nil)
}
_ = UIApplicationMain(CommandLine.argc, CommandLine.unsafeArgv, nil, NSStringFromClass(ProbeDelegate.self))
