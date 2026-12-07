// The brand guide (yo-lore/press-kit): Flat UI colours, white Montserrat Bold; glass only for what floats over the list.
import SwiftUI

/// Usable as `Color.amethyst` and as a shape style (`.background(.amethyst)`), defined once.
extension ShapeStyle where Self == Color {
  static var amethyst: Color { Color(hex: 0x9B59B6) }
  static var alizarin: Color { Color(hex: 0xE74C3C) }
}

extension Color {
  /// The bars' colours, in the order of the 2015 press screens: wild on purpose, the brand's mark.
  static let rows: [Color] = [
    0x1ABC9C,  // turquoise
    0x2ECC71,  // emerald
    0x3498DB,  // peter river
    0x34495E,  // wet asphalt
    0x16A085,  // green sea
    0xF1C40F,  // sunflower
    0x2980B9,  // belize hole
    0x8E44AD,  // wisteria
  ].map(Color.init(hex:))

  static func row(_ index: Int) -> Color { rows[index % rows.count] }

  init(hex: UInt32) {
    self.init(
      red: Double(hex >> 16 & 0xFF) / 255,
      green: Double(hex >> 8 & 0xFF) / 255,
      blue: Double(hex & 0xFF) / 255
    )
  }
}

extension Font {
  /// The brand's typeface, bundled and declared in Info.plist (UIAppFonts).
  static func yo(_ size: CGFloat, relativeTo style: Font.TextStyle = .title) -> Font {
    .custom("Montserrat-Bold", size: size, relativeTo: style)
  }
}

enum Metrics {
  static let rowHeight: CGFloat = 89  // the original's (YoContextView.m)
  static let rowFont: CGFloat = 36  // the original's (YOCell.m)
  /// A group's senders, two lines in one bar: the second, fixed size (Android's too: 24 of 36 in an 89 bar).
  static let rowSmallFont: CGFloat = 24
  /// The title: as tall as the glass buttons beside it, its "Yo" as large as fits.
  static let titleHeight: CGFloat = 44
  static let titleFont: CGFloat = 30
}

/// The bars' sizes on a wider screen (iPad, a Mac window): FriendList measures and hands them down.
struct RowMetrics: Equatable {
  var height: CGFloat
  var font: CGFloat
  var smallFont: CGFloat
  /// The fixed bars' height (notifications, the add row's actions): the list's layout counts them at the width's
  /// scale, not the names'.
  var baseHeight: CGFloat = Metrics.rowHeight
  static let base = RowMetrics(height: Metrics.rowHeight, font: Metrics.rowFont, smallFont: Metrics.rowSmallFont)

  /// Phone widths keep the original sizes; wider windows grow up to 1.35×.
  static func scale(width: CGFloat) -> CGFloat { min(1.35, 1 + max(0, width - 440) * 0.001) }
  /// The names grow further than the bars' minimum: with the bar's own height (an iPad's bars are tall), up to 2×
  /// on the widest windows. Phone widths keep 1×.
  static func fontScale(width: CGFloat, height: CGFloat) -> CGFloat {
    max(scale(width: width), min(1 + max(0, width - 440) * 0.0017, 2, height / base.height))
  }

  var fontScale: CGFloat { font / Self.base.font }
}

extension EnvironmentValues {
  @Entry var rowMetrics: RowMetrics = .base
  /// A compact window whose status bar stands in a column at its side (the closed iPhone Duo's outer display): a
  /// horizontal safe area. Set once at the root (`readsSideStatusBar`).
  @Entry var sideStatusBar = false
}

extension View {
  /// At the root: whether the window keeps its status bar at the side, for every view and sheet under it.
  func readsSideStatusBar() -> some View { modifier(SideStatusBarReader()) }

  /// A sheet's heights. With the status bar at the side every sheet opens at full height, as the system's own sheets
  /// there (Contacts' New Contact): the clock then stands in the sheet's own side column, over its buttons and beside
  /// its rows, never across a lower sheet's top edge.
  func sheetDetents(_ detents: Set<PresentationDetent>) -> some View { modifier(SheetDetents(detents: detents)) }
}

private struct SideStatusBarReader: ViewModifier {
  @Environment(\.horizontalSizeClass) private var sizeClass
  @State private var sideInset = false

  func body(content: Content) -> some View {
    content
      .background {
        Color.clear.onGeometryChange(for: Bool.self) { $0.safeAreaInsets.leading + $0.safeAreaInsets.trailing > 0 } action: {
          sideInset = $0
        }
      }
      .environment(\.sideStatusBar, sideInset && sizeClass == .compact)
  }
}

private struct SheetDetents: ViewModifier {
  @Environment(\.sideStatusBar) private var sideStatusBar
  let detents: Set<PresentationDetent>

  func body(content: Content) -> some View {
    content.presentationDetents(sideStatusBar ? [.large] : detents)
  }
}
