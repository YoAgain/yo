import LinkPresentation
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import YoCore

/// The invite as a picture and a text, from the code page's Share and a tap on its code: the card in the page's own
/// look and "Yo me on Yo: https://justyo.co/NAME". The link goes inside the string, not as a URL item: some apps
/// posted a URL's archived property list ("bplist00…https://justyo.co/NAME…").
@MainActor
enum InviteShare {
  static func text(name: String) -> String { "Yo me on Yo: \(Invite.link(for: name).absoluteString)" }

  static func present(name: String, client: YoClient?, completion: @escaping @MainActor () -> Void = {}) async {
    let card = await ContactCodeExport.render(name: name, client: client)?.image
    let header = InviteHeader(name: name, card: card, icon: AppIconPicture.current)
    // Both items bring the header, so the text's link is never looked up on the web (#42).
    var items: [Any] = [InviteItem(text(name: name), header: header)]
    if let card { items.insert(InviteItem(card, header: header), at: 0) }
    Share.present(items) { _ in completion() }
  }
}

/// The share sheet's header: "NAME wants to Yo", the invite link (justyo.co) and Yo's icon as on the Home Screen. Without
/// the link in it, iOS took the text's link for a web page and showed a browser's compass (#42).
private struct InviteHeader {
  let name: String
  let card: UIImage?
  let icon: UIImage?

  var metadata: LPLinkMetadata {
    let link = Invite.link(for: name)
    let metadata = LPLinkMetadata()
    metadata.originalURL = link
    metadata.url = link
    metadata.title = "\(name) wants to Yo"
    if let card { metadata.imageProvider = NSItemProvider(object: card) }
    if let icon = icon ?? card { metadata.iconProvider = NSItemProvider(object: icon) }
    return metadata
  }
}

/// One of the invite's items (the card or the text) as it is, with the header.
private final class InviteItem: NSObject, UIActivityItemSource {
  let item: Any
  let header: InviteHeader

  init(_ item: Any, header: InviteHeader) {
    self.item = item
    self.header = header
  }

  func activityViewControllerPlaceholderItem(_ controller: UIActivityViewController) -> Any { item }

  func activityViewController(_ controller: UIActivityViewController, itemForActivityType type: UIActivity.ActivityType?)
    -> Any?
  { item }

  func activityViewController(_ controller: UIActivityViewController, subjectForActivityType type: UIActivity.ActivityType?)
    -> String
  { "\(header.name) wants to Yo" }

  func activityViewControllerLinkMetadata(_ controller: UIActivityViewController) -> LPLinkMetadata? { header.metadata }
}

/// The code as the page draws it: its modules and whether its centre is cleared for "Yo".
struct InviteCode: Equatable {
  let matrix: QRMatrix
  let cleared: Bool
}

@MainActor
private struct ContactCodeExport {
  let image: UIImage
  let code: InviteCode
  private static var cached: (name: String, export: Self)?

  static func cachedImage(name: String) -> UIImage? {
    cached.flatMap { $0.name == name ? $0.export.image : nil }
  }

  /// The render under way, shared by another request for the same name.
  private static var making: (name: String, task: Task<Self?, Never>)?

  /// QR codes and the read-back check run off the main thread (a quarter of a second there as the list first showed).
  /// With the mark of the account key once the account is open; without it the picture is not kept.
  static func render(name: String, client: YoClient?) async -> Self? {
    if let cached, cached.name == name { return cached.export }
    if let making, making.name == name { return await making.task.value }
    let task = Task { () -> Self? in
      var mark: String?
      if let client { mark = await Diagnostics.attempt { try await Hub.run { try client.codeMark() } } }
      let export = await make(name: name, mark: mark)
      if mark != nil, let export { cached = (name, export) }
      return export
    }
    making = (name, task)
    let result = await task.value
    if making?.name == name { making = nil }
    return result
  }

  /// The picture is read back before it is used; should "Yo" in the centre keep a code from reading, it goes without.
  private static func make(name: String, mark: String?) async -> Self? {
    let url = Invite.link(for: name, mark: mark)
    guard let matrix = await Task.detached(priority: .utility, operation: { RecoveryQR.contactMatrix(text: url) }).value
    else { return nil }
    for cleared in [true, false] {
      let code = InviteCode(matrix: matrix, cleared: cleared)
      let renderer = ImageRenderer(content: InvitePicture(name: name, code: code))
      renderer.scale = 4  // sharp on the page at a Pro Max's width too
      renderer.isOpaque = true
      guard let image = renderer.uiImage else { continue }
      if await Task.detached(priority: .utility, operation: { RecoveryQR.read(image) == url }).value {
        return Self(image: image, code: code)
      }
    }
    return nil
  }
}

/// The page's look, shared with the picture so the two never drift: the name's row, "wants to Yo", the code's card.
@MainActor
enum InviteLayout {
  /// The website's palette (the bars' colours without wisteria), picked by the name's bytes: a name keeps its colour.
  static func color(_ name: String) -> Color { Color.rows[name.utf8.reduce(0) { $0 + Int($1) } % 7] }

  /// The name as large as its row allows, measured once in Montserrat at 100 pt (as justyo.co/NAME does).
  static func nameSize(_ name: String, width: CGFloat, max: CGFloat) -> CGFloat {
    let font = UIFont(name: "Montserrat-Bold", size: 100) ?? .boldSystemFont(ofSize: 100)
    let measured = (name as NSString).size(withAttributes: [.font: font]).width
    guard measured > 0 else { return max }
    return Swift.max(14, Swift.min(max, (width * 100 / measured).rounded(.down)))
  }

  static func wantsSize(nameSize: CGFloat) -> CGFloat { Swift.min(28, Swift.max(20, (nameSize * 0.34).rounded())) }

  /// The white around the code, 18 pt for a 260 pt code.
  static func padding(side: CGFloat) -> CGFloat { (side * 18 / 260).rounded() }
}

/// The name as a full-width coloured row, white Montserrat on one line.
struct InviteNameRow: View {
  let name: String
  let size: CGFloat
  let height: CGFloat

  var body: some View {
    Text(name)
      .font(.custom("Montserrat-Bold", fixedSize: size))
      .lineLimit(1)
      .minimumScaleFactor(0.5)
      .foregroundStyle(.white)
      .padding(.horizontal, 16)
      .frame(maxWidth: .infinity)
      .frame(height: height)
      .background(InviteLayout.color(name))
  }
}

struct InviteWants: View {
  let size: CGFloat

  var body: some View {
    Text("wants to Yo")
      .font(.custom("Montserrat-Bold", fixedSize: size))
      .lineLimit(1)
      .foregroundStyle(.white)
  }
}

/// The link as it is typed, under the code: a screenshot or the picture without its message still says it.
struct InviteAddress: View {
  let name: String
  let size: CGFloat

  var body: some View {
    Text(verbatim: "justyo.co/\(name)")
      .font(.custom("Montserrat-Bold", fixedSize: size))
      .lineLimit(1)
      .minimumScaleFactor(0.5)
      .foregroundStyle(.white)
  }
}

/// Square amethyst modules and finder eyes on a white square card, "Yo" in the cleared centre (justyo.co/NAME's).
struct QRCard: View {
  let code: InviteCode
  let side: CGFloat

  var body: some View {
    Canvas { context, size in
      let matrix = code.matrix
      let count = matrix.count
      let module = size.width / CGFloat(count)
      let mid = Double(count - 1) / 2
      func eye(_ row: Int, _ column: Int) -> Bool {
        (row < 7 && column < 7) || (row < 7 && column >= count - 7) || (row >= count - 7 && column < 7)
      }
      func clear(_ row: Int, _ column: Int) -> Bool {
        code.cleared && abs(Double(row) - mid) < Double(count) * 0.13 && abs(Double(column) - mid) < Double(count) * 0.19
      }
      var fill = Path()
      for row in 0..<count {
        for column in 0..<count where matrix[row, column] && !eye(row, column) && !clear(row, column) {
          fill.addRect(CGRect(
            x: CGFloat(column) * module + module * 0.06, y: CGFloat(row) * module + module * 0.06,
            width: module * 0.88, height: module * 0.88))
        }
      }
      var rings = Path()
      for (row, column) in [(0, 0), (0, count - 7), (count - 7, 0)] {
        let x = CGFloat(column) * module
        let y = CGFloat(row) * module
        rings.addRect(CGRect(x: x + module / 2, y: y + module / 2, width: module * 6, height: module * 6))
        fill.addRect(CGRect(x: x + module * 2, y: y + module * 2, width: module * 3, height: module * 3))
      }
      context.fill(fill, with: .color(.amethyst))
      context.stroke(rings, with: .color(.amethyst), lineWidth: module)
      if code.cleared {
        context.draw(
          Text("Yo").font(.custom("Montserrat-Bold", fixedSize: module * 6.4)).foregroundStyle(Color.amethyst),
          at: CGPoint(x: size.width / 2, y: size.height / 2))
      }
    }
    .frame(width: side, height: side)
    .padding(InviteLayout.padding(side: side))
    .background(.white)
    .environment(\.layoutDirection, .leftToRight)
  }
}

/// The shared picture, and the page shows this very bitmap above its buttons: the name's row, "wants to Yo", the code,
/// the address, on amethyst; 1124 × 1600 at 4×.
@MainActor
private struct InvitePicture: View {
  let name: String
  let code: InviteCode

  var body: some View {
    let size = InviteLayout.nameSize(name, width: 281 - 32, max: 36)
    VStack(spacing: 0) {
      InviteNameRow(name: name, size: size, height: 64)
      InviteWants(size: InviteLayout.wantsSize(nameSize: size)).padding(.top, 10)
      QRCard(code: code, side: 200).padding(.top, 14)
      InviteAddress(name: name, size: 16).padding(.top, 12).padding(.horizontal, 16)
    }
    .frame(width: 281, height: 400)
    .background(Color.amethyst)
    .environment(\.layoutDirection, .leftToRight)
  }
}

@MainActor
struct YourCodePage: View {
  let name: String
  /// The list's Invite: the share sheet once on top of the page, the code left behind it for scanning.
  var shareOnAppear = false
  @Environment(AccountStore.self) private var accounts
  @State private var autoShared = false
  /// The shared picture itself: what the page shows is what Share sends.
  @State private var picture: UIImage?
  @State private var loaded = false
  @State private var sharing = false
  @State private var copyCount = 0
  @State private var copied = false

  init(name: String, shareOnAppear: Bool = false) {
    self.name = name
    self.shareOnAppear = shareOnAppear
    _picture = State(initialValue: ContactCodeExport.cachedImage(name: name))
  }

  static func prepare(name: String, client: YoClient?) {
    Task { _ = await ContactCodeExport.render(name: name, client: client) }
  }

  private func share() {
    guard !sharing else { return }
    sharing = true
    Task { await InviteShare.present(name: name, client: accounts.client) { sharing = false } }
  }

  var body: some View {
    GeometryReader { proxy in
      let width = proxy.size.width
      let height = proxy.size.height
      // The shared picture (281 × 400) edge to edge, its name's row touching both sides; its own amethyst runs into the
      // page's. Short of height (an iPhone SE) the space around goes first, the width only when even that is not enough.
      let fullHeight = width * 400 / 281
      let gap = max(4, min(28, (height - 50 - 16 - fullHeight) / 2))
      let pictureWidth = min(width, max(160, height - 50 - gap - 16) * 281 / 400)
      VStack(spacing: 0) {
        Group {
          if let picture {
            Button(action: share) {
              Image(uiImage: picture)
                .resizable()
                .interpolation(.high)
                .aspectRatio(281.0 / 400.0, contentMode: .fit)
                .frame(width: pictureWidth)
            }
            .buttonStyle(QRPressStyle())
            .disabled(sharing)
            .accessibilityLabel("\(name) wants to Yo. Share QR code as picture")
          } else if !loaded {
            ProgressView().tint(.white)
          } else {
            ContentUnavailableView(
              "Unable to Create Code", systemImage: "qrcode",
              description: Text("Go back and try again."))
          }
        }
        .frame(maxHeight: .infinity)
        HStack {
          Button {
            let url = Invite.link(for: name)
            UIPasteboard.general.items = [[UTType.url.identifier: url, UTType.utf8PlainText.identifier: url.absoluteString]]
            copied = true
            copyCount += 1
          } label: {
            Label(copied ? "Copied" : "Link", systemImage: copied ? "checkmark" : "doc.on.doc")
              .frame(maxWidth: .infinity)
          }
          Button(action: share) {
            Label("Share", systemImage: "square.and.arrow.up").frame(maxWidth: .infinity)
          }
          .disabled(sharing)
        }
        .buttonStyle(.glassProminent)
        .tint(.white)
        .foregroundStyle(.black)
        .fontWeight(.semibold)
        .controlSize(.large)
        .frame(width: min(width - 32, max(pictureWidth, 260)))
        .padding(.top, gap)
      }
      .foregroundStyle(.white)
      .padding(.vertical, 8)
      .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background(Color.amethyst.ignoresSafeArea())
    .toolbarBackground(.hidden, for: .navigationBar)
    .toolbarColorScheme(.dark, for: .navigationBar)
    .navigationTitle("Your Code")
    .toolbar(removing: .title)  // named for VoiceOver and Back, not shown
    .navigationBarTitleDisplayMode(.inline)
    .toolbar(.visible, for: .navigationBar)
    .sensoryFeedback(.success, trigger: copyCount)
    .task(id: copyCount) {
      guard copied else { return }
      try? await Task.sleep(for: .milliseconds(1500))
      if !Task.isCancelled { copied = false }
    }
    .tint(.white)
    .task(id: name) {
      picture = await ContactCodeExport.render(name: name, client: accounts.client)?.image
      loaded = true
    }
    .onAppear {
      guard shareOnAppear, !autoShared else { return }
      autoShared = true
      share()
    }
  }
}

/// The own code's one sheet, full height with a close button, wherever it opens (Yodentity's code button, Invite, Add
/// Friends): the picture edge to edge and both buttons above the home indicator on every iPhone.
struct YourCodeSheet: View {
  let name: String
  var shareOnAppear = false
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    NavigationStack {
      YourCodePage(name: name, shareOnAppear: shareOnAppear)
        .toolbar {
          ToolbarItem(placement: .topBarLeading) {
            Button(role: .close) { dismiss() }
          }
        }
    }
    .presentationDetents([.large])
    .presentationBackground(Color(.systemGroupedBackground))
  }
}

private struct QRPressStyle: ButtonStyle {
  func makeBody(configuration: Configuration) -> some View {
    configuration.label.scaleEffect(configuration.isPressed ? 0.96 : 1)
  }
}

struct YourCodeButton: View {
  var action: () -> Void

  var body: some View {
    Button(action: action) {
      Image(systemName: "qrcode")
        .font(.system(size: 22))
        .frame(width: 44, height: 44)
        .background(Color(uiColor: .secondarySystemFill), in: .circle)
    }
    .buttonStyle(.borderless)
    .accessibilityLabel("Show Your Code")
  }
}
