// Standalone watchOS spike screens: Loading, Link (with Canvas QR), Friends, and Error.
import Foundation
import SwiftUI
import YoCore

struct StandaloneRootView: View {
  @State private var session = StandaloneSession()
  @Environment(\.scenePhase) private var scenePhase

  var body: some View {
    Group {
      switch session.screen {
      case .loading:
        StandaloneLoadingView()
      case .link(let step):
        StandaloneLinkView(
          step: step,
          onExpire: { session.expireLink() },
          onRetry: { session.retryLink() }
        )
      case .friends:
        StandaloneFriendsView(
          friends: session.friends,
          rowStatus: session.rowStatus,
          lastYoFrom: session.lastYoFrom,
          onSend: { session.sendYo($0) }
        )
      case .error(let message):
        StandaloneErrorView(message: message) { session.retryStartup() }
      }
    }
    .task { session.start() }
    .onChange(of: scenePhase, initial: true) { _, phase in
      session.setSceneActive(phase == .active)
    }
  }
}

private struct StandaloneLoadingView: View {
  var body: some View {
    VStack(spacing: 8) {
      Text("Yo")
        .font(.yo(24))
        .foregroundStyle(Color.amethyst)
      ProgressView()
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
  }
}

private struct StandaloneErrorView: View {
  let message: String
  let onRetry: () -> Void

  var body: some View {
    VStack(spacing: 10) {
      Text(message)
        .font(.footnote)
        .multilineTextAlignment(.center)
      Button("Try Again", action: onRetry)
        .buttonStyle(.borderedProminent)
        .tint(.amethyst)
    }
    .padding()
    .frame(maxWidth: .infinity, maxHeight: .infinity)
  }
}

private struct StandaloneLinkView: View {
  let step: StandaloneLinkStep
  let onExpire: () -> Void
  let onRetry: () -> Void

  var body: some View {
    switch step {
    case .starting:
      VStack(spacing: 8) {
        Text("Link This Watch")
          .font(.headline)
          .multilineTextAlignment(.center)
        ProgressView()
        Text("Starting…")
          .font(.footnote)
          .foregroundStyle(.secondary)
      }
      .padding()
      .frame(maxWidth: .infinity, maxHeight: .infinity)

    case .waiting(let text, let deadline):
      GeometryReader { geometry in
        // Fit title, QR, and countdown on the initial screen; instructions scroll below.
        let qrSide = max(80, min(geometry.size.width - 12, geometry.size.height - 48))
        ScrollView {
          VStack(spacing: 4) {
            Text("Link This Watch")
              .font(.caption.bold())
              .foregroundStyle(.white)
              .lineLimit(1)
              .minimumScaleFactor(0.8)
            WatchQRCodeView(text: text)
              .frame(width: qrSide, height: qrSide)
            CountdownLabel(deadline: deadline, onExpire: onExpire)
            Text("On your iPhone, open Yo, tap the camera and point it at this code.")
              .font(.caption2)
              .foregroundStyle(.secondary)
              .multilineTextAlignment(.center)
              .padding(.top, 4)
          }
          .padding(.horizontal, 6)
          .padding(.bottom, 12)
          .frame(maxWidth: .infinity)
        }
      }

    case .registering:
      VStack(spacing: 8) {
        Text("Linking…")
          .font(.headline)
        ProgressView()
        Text("Getting your account…")
          .font(.footnote)
          .foregroundStyle(.secondary)
          .multilineTextAlignment(.center)
      }
      .padding()
      .frame(maxWidth: .infinity, maxHeight: .infinity)

    case .error(let message, _):
      StandaloneErrorView(message: message, onRetry: onRetry)
    }
  }
}

private struct CountdownLabel: View {
  let deadline: Date
  let onExpire: () -> Void

  var body: some View {
    TimelineView(.periodic(from: .now, by: 1)) { context in
      let remaining = max(0, Int(ceil(deadline.timeIntervalSince(context.date))))
      Text(String(format: "%d:%02d", remaining / 60, remaining % 60))
        .font(.caption2.monospacedDigit())
        .foregroundStyle(.secondary)
    }
    .task(id: deadline) {
      let remaining = deadline.timeIntervalSinceNow
      if remaining > 0 {
        do { try await Task.sleep(for: .seconds(remaining)) } catch { return }
      }
      onExpire()
    }
  }
}

/// Draws `qrCode(text:)` modules black-on-white with a 2-module white quiet zone.
private struct WatchQRCodeView: View {
  let text: String
  @Environment(\.displayScale) private var displayScale
  private let width: Int
  private let modules: [UInt8]

  init(text: String) {
    self.text = text
    if let encoded = qrCode(text: text) {
      self.width = Int(encoded.width)
      self.modules = Array(encoded.modules)
    } else {
      self.width = 0
      self.modules = []
    }
  }

  var body: some View {
    Canvas { context, size in
      context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(.white))
      guard width > 0, modules.count == width * width else { return }
      let quiet = 4  // the QR standard's quiet zone, all round
      let total = width + quiet * 2
      let scale = max(displayScale, 1)
      let minSide = min(size.width, size.height)
      let pxPerModule = floor(minSide * scale / CGFloat(total))
      let cell: CGFloat
      let gridSide: CGFloat
      if pxPerModule >= 1 {
        cell = pxPerModule / scale
        gridSide = cell * CGFloat(total)
      } else {
        gridSide = minSide
        cell = gridSide / CGFloat(total)
      }
      let ox = floor(((size.width - gridSide) / 2) * scale) / scale
      let oy = floor(((size.height - gridSide) / 2) * scale) / scale

      var path = Path()
      for row in 0..<width {
        let rowOffset = row * width
        let y = oy + CGFloat(row + quiet) * cell
        for col in 0..<width where modules[rowOffset + col] != 0 {
          let x = ox + CGFloat(col + quiet) * cell
          path.addRect(CGRect(x: x, y: y, width: cell, height: cell))
        }
      }
      context.fill(path, with: .color(.black))
    }
    .clipShape(RoundedRectangle(cornerRadius: 4))
    .accessibilityLabel("Link QR code")
  }
}

private struct StandaloneFriendsView: View {
  let friends: [StandaloneFriend]
  let rowStatus: [String: String]
  let lastYoFrom: String?
  let onSend: (StandaloneFriend) -> Void

  var body: some View {
    NavigationStack {
      GeometryReader { geometry in
        ScrollView {
          LazyVStack(spacing: 0) {
            if let lastYoFrom {
              Text("Yo from \(lastYoFrom)")
                .font(.footnote.bold())
                .foregroundStyle(Color.amethyst)
                .lineLimit(1)
                .truncationMode(.tail)
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity)
            }
            if friends.isEmpty {
              Text("No friends yet")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.top, 24)
                .frame(maxWidth: .infinity)
            } else {
              ForEach(Array(friends.enumerated()), id: \.element.id) { index, friend in
                let status = rowStatus[friend.user]
                Button { onSend(friend) } label: {
                  VStack(spacing: 1) {
                    Text(friend.title)
                      .font(.yo(18))
                      .lineLimit(1)
                      .minimumScaleFactor(0.6)
                    if let status {
                      Text(status)
                        .font(.caption2.bold())
                        .lineLimit(1)
                    }
                  }
                  .foregroundStyle(.white)
                  .padding(.horizontal, 6)
                  .frame(maxWidth: .infinity)
                  .frame(height: max(46, geometry.size.width * 0.28))
                  // A friend's own colour, else the list's (as the shipped app's rows): never one block of the same.
                  .background(Color.row(friend.color ?? index))
                  .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
              }
            }
          }
        }
      }
      .ignoresSafeArea(edges: .horizontal)
      .navigationTitle("Yo")
      .toolbarTitleDisplayMode(.inline)
    }
  }
}
