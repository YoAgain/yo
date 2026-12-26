import SwiftUI

/// Bounds come from the actual row subtree: scrolling, expansion and reordering have one layout.
struct ListColorEntry {
  let id: UUID
  let bounds: Anchor<CGRect>
  let color: Color
  let opacity: Double
  /// Under the finger in camera mode: the picture shows through it clearer.
  var pressed = false
  var clips: [Anchor<CGRect>] = []
}

struct ListColorKey: PreferenceKey {
  static var defaultValue: [ListColorEntry] { [] }
  static func reduce(value: inout [ListColorEntry], nextValue: () -> [ListColorEntry]) {
    value.append(contentsOf: nextValue())
  }
}

/// Carry local clipping into the shared colour plane during expanding action rows.
struct ListColorClip: ViewModifier {
  func body(content: Content) -> some View {
    content.transformAnchorPreference(key: ListColorKey.self, value: .bounds) { entries, bounds in
      for index in entries.indices { entries[index].clips.append(bounds) }
    }
  }
}

extension EnvironmentValues {
  @Entry var sharedListColors = false
}

struct ListColor: ViewModifier {
  @Environment(\.sharedListColors) private var shared
  @State private var id = UUID()
  let color: Color
  var opacity: Double = 1
  var pressed = false

  func body(content: Content) -> some View {
    if shared {
      content.anchorPreference(key: ListColorKey.self, value: .bounds) {
        [ListColorEntry(id: id, bounds: $0, color: color, opacity: opacity, pressed: pressed)]
      }
    } else {
      content.background(color.opacity(pressed ? opacity * 0.45 : opacity))
    }
  }
}

/// Amethyst and the rows' colours over it.
struct ListColorPlane: View {
  let entries: [ListColorEntry]
  let place: (ListColorEntry) -> CGRect

  var body: some View {
    ZStack(alignment: .topLeading) {
      Color.amethyst
      ForEach(entries, id: \.id) { entry in
        entry.color.opacity(entry.opacity)
          .animation(nil, value: entry.opacity)  // at once, in one frame
          .modifier(Placed(bounds: place(entry)))
          .transition(.opacity)
      }
    }
  }
}

/// How much of the camera shows through the colours: see-through bars, a pressed bar clearer still (its flash).
struct ListColorHoles: View {
  let entries: [ListColorEntry]
  let place: (ListColorEntry) -> CGRect

  var body: some View {
    ZStack(alignment: .topLeading) {
      Color.black.opacity(0.55)
      ForEach(entries, id: \.id) { entry in
        Color.black.opacity(entry.pressed ? 0.85 : 0)
          .animation(nil, value: entry.pressed)  // see-through at once and back at once, no fade
          .modifier(Placed(bounds: place(entry)))
      }
    }
  }
}

private struct Placed: ViewModifier {
  let bounds: CGRect
  func body(content: Content) -> some View {
    content
      .frame(width: max(0, bounds.width), height: max(0, bounds.height))
      .offset(x: bounds.isNull ? 0 : bounds.minX, y: bounds.isNull ? 0 : bounds.minY)
  }
}

/// The list's colours, and in camera mode the live picture or the picked photo through them.
///
/// The camera lies under the colours, not over them behind a mask: a mask as large as the screen was composed anew with
/// every frame of the camera. The colours with their holes are one picture instead, drawn only when they change
/// themselves. Under the camera they lie once more: until its first frame it is clear.
struct CameraPlane<Colors: View, Clear: View, Live: View>: View, Animatable {
  /// How far the camera is open, 0 to 1. Animated here, so the picture over the camera is there as long as the wipe runs.
  var progress: Double
  let left: Bool
  let colors: Colors
  let clear: Clear
  let camera: Live

  nonisolated var animatableData: Double {
    get { progress }
    set { progress = newValue }
  }

  var body: some View {
    ZStack(alignment: .topLeading) {
      colors
      camera.opacity(progress > 0 ? 1 : 0).animation(nil, value: progress > 0)
      if progress > 0 {
        ZStack(alignment: .topLeading) {
          colors
          clear
            .compositingGroup()
            .clipShape(CameraWipeShape(progress: progress, left: left))
            .blendMode(.destinationOut)
        }
        .drawingGroup()
        .transition(.identity)
      }
    }
  }
}

/// How far the camera is open: outside of it the colours have no holes.
struct CameraWipeShape: Shape {
  var progress: Double
  var left: Bool
  var animatableData: Double {
    get { progress }
    set { progress = newValue }
  }
  func path(in rect: CGRect) -> Path {
    let width = rect.width * progress
    return Path(CGRect(x: left ? 0 : rect.width - width, y: 0,
                       width: max(0, width), height: rect.height))
  }
}
