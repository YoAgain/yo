import SwiftUI
import UIKit
import YoCore

extension RoundTripProbe {
  static let shared = RoundTripProbe(told: { result in
    UINotificationFeedbackGenerator().notificationOccurred(result == nil ? .warning : .success)
    AccessibilityNotification.Announcement(text(result)).post()
  })

  static func text(_ milliseconds: UInt64?) -> String { milliseconds.map { "\($0) ms" } ?? tr("No answer") }

  var value: String { measured ? Self.text(milliseconds) : "—" }

  func start(client: YoClient?, quiet: Bool = false) {
    start(for: client, quiet: quiet) {
      guard let client else { return nil }
      return (try? await Hub.run { try client.roundTripProbe(target: "PING", timeoutMs: 10_000) }) ?? nil
    }
  }
}

/// A title that measures when tapped: Settings' "Yodentity", and the Account page's name with its status dot. The
/// result shows beside it for two seconds. Only the note and the label read the probe: a tap never lays the title out
/// again, nor makes its dot (`StatusPage`) anew.
struct RoundTripTitle: View {
  let name: String
  var dot = false
  let client: YoClient?

  var body: some View {
    Button { RoundTripProbe.shared.start(client: client) } label: {
      // Equal slots left and right keep the title centred; the result fills the right one.
      HStack(spacing: 8) {
        Color.clear.frame(width: RoundTripNote.width, height: 1)
        Text(verbatim: name).font(.headline)
        if dot { StatusPage(wordOnly: true) }
        RoundTripNote()
      }
      .lineLimit(1)
      .minimumScaleFactor(0.6)
      .frame(minHeight: 44)
      .contentShape(Rectangle())
    }
    .task {
      while !Task.isCancelled {
        await HubTransport.warmAnonymous()
        try? await Task.sleep(for: .seconds(20))
      }
    }
    .buttonStyle(.plain)
    .modifier(RoundTripLabel(name: name))
  }
}

/// What a tap says beside the title, in a slot that never changes its size.
private struct RoundTripNote: View {
  static let width: CGFloat = 72
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    let note = RoundTripProbe.shared.note
    Color.clear
      .frame(width: Self.width, height: 1)
      .overlay(alignment: .leading) {
        ZStack(alignment: .leading) {
          switch note {
          case .waiting(last: nil): ProgressView().controlSize(.small)
          // One view for both: as two, the number was gone for a moment each time a measurement began.
          case .waiting(let value), .result(let value): number(value).opacity(note == .result(value) ? 1 : 0.4)
          case nil: EmptyView()
          }
        }
        .frame(width: Self.width, height: 24, alignment: .leading)
      }
      .animation(reduceMotion ? nil : .smooth(duration: 0.2), value: note == nil)
  }

  private func number(_ milliseconds: UInt64?) -> some View {
    Text(RoundTripProbe.text(milliseconds))
      .font(.subheadline.weight(.semibold))
      .monospacedDigit()
      .foregroundStyle(milliseconds == nil ? Color.orange : Color.green)
  }
}

private struct RoundTripLabel: ViewModifier {
  let name: String

  private var label: String {
    guard case .result(let result) = RoundTripProbe.shared.note else { return tr("%@, test Yo to Yo roundtrip", name) }
    return tr("%@, Yo to Yo roundtrip: %@", name, RoundTripProbe.text(result))
  }

  // One modifier for both: a branch here would make the whole title anew.
  func body(content: Content) -> some View { content.accessibilityLabel(label) }
}

struct RoundTripWaiting: ViewModifier {
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  func body(content: Content) -> some View {
    content.phaseAnimator([false, true]) { view, pulse in
      view.opacity(RoundTripProbe.shared.running && pulse ? 0.55 : 1)
    } animation: { _ in .easeInOut(duration: reduceMotion ? 0.3 : 0.65) }
  }
}
