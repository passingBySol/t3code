import SwiftUI

/// SidebarChrome.tsx `SidebarChromeHeader` plus the fixed `SidebarTrigger`
/// from AppSidebarLayout.tsx: the toggle and the "T3 Code" wordmark in the
/// traffic-light row. It is drawn under the window toolbar, which is
/// transparent and passes clicks through to it, so the sidebar fill runs to
/// the top of the window as in Electron's `hiddenInset` window.
struct SidebarTitleBar: View {
  /// The unified toolbar's height, which is also the web's `--workspace-topbar-height`.
  static let height: CGFloat = 52
  /// Where the system puts the toggle once the sidebar is hidden (a
  /// `.navigation` toolbar item), so it does not move when toggled. It keeps
  /// the web's 21px gap after the traffic lights, which sit 9pt further right
  /// here than Electron's `trafficLightPosition`.
  static let toggleInset: CGFloat = 100

  let toggle: () -> Void

  var body: some View {
    HStack(spacing: Zoom.px(12)) {
      SidebarBrand()
      Spacer(minLength: 0)
      SidebarToggleButton(open: true, action: toggle)
    }
    .padding(.leading, Self.toggleInset)
    .padding(.trailing, Zoom.px(10))
    .frame(height: Self.height)
    .background(Theme.sidebar)
    // The toolbar no longer drags the window where this row takes the clicks.
    .gesture(WindowDragGesture())
    .allowsWindowActivationEvents(true)
    // Up into the toolbar, without pushing the sidebar's content down.
    .padding(.top, -Self.height)
  }
}

/// `SidebarTrigger`: PanelLeftClose while the sidebar is open, PanelLeft once it is hidden.
struct SidebarToggleButton: View {
  let open: Bool
  let action: () -> Void

  var body: some View {
    SidebarIconButton(
      icon: "", label: "Toggle main sidebar", size: 28, glyph: open ? .panelLeftClose : .panelLeft, action: action)
  }
}

/// `SidebarBrandMark`: the T3 mark one cap-height tall, then "Code" in the muted color.
private struct SidebarBrand: View {
  var body: some View {
    HStack(alignment: .firstTextBaseline, spacing: Zoom.px(4)) {
      // `h-[1cap]` on the text's baseline; SF's cap height is 0.7 of the 14px size.
      T3Wordmark()
        .frame(width: Zoom.px(9.8) * T3Wordmark.aspect, height: Zoom.px(9.8))
        .alignmentGuide(.firstTextBaseline) { $0[.bottom] }
      Text("Code").foregroundStyle(Theme.mutedForeground)
    }
    .font(.scaled(14, weight: .medium))
    .foregroundStyle(Theme.foreground)
    .fixedSize()
    .accessibilityElement(children: .ignore)
    .accessibilityLabel("T3 Code")
  }
}

/// T3Wordmark.tsx, on its 94.39 × 56.96 view box.
struct T3Wordmark: Shape {
  static let aspect = 94.39 / 56.96

  func path(in rect: CGRect) -> Path {
    let scale = min(rect.width / 94.39, rect.height / 56.96)
    func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: rect.minX + x * scale, y: rect.minY + y * scale) }
    var path = Path()
    path.move(to: p(17.92, 56))
    path.addLine(to: p(17.92, 10.56))
    path.addLine(to: p(0, 10.56))
    path.addLine(to: p(0, 0))
    path.addLine(to: p(48.8, 0))
    path.addLine(to: p(48.8, 10.56))
    path.addLine(to: p(30.88, 10.56))
    path.addLine(to: p(30.88, 56))
    path.closeSubpath()
    path.move(to: p(71.19, 56.96))
    path.addCurve(to: p(59.59, 55.44), control1: p(67.3, 56.96), control2: p(63.43, 56.45))
    path.addCurve(to: p(49.83, 50.96), control1: p(55.75, 54.37), control2: p(52.5, 52.88))
    path.addLine(to: p(54.87, 41.04))
    path.addCurve(to: p(62.31, 44.72), control1: p(57.01, 42.59), control2: p(59.49, 43.81))
    path.addCurve(to: p(70.87, 46.08), control1: p(65.14, 45.63), control2: p(67.99, 46.08))
    path.addCurve(to: p(78.55, 44.16), control1: p(74.13, 46.08), control2: p(76.69, 45.44))
    path.addCurve(to: p(81.35, 38.88), control1: p(80.42, 42.88), control2: p(81.35, 41.12))
    path.addCurve(to: p(78.87, 33.84), control1: p(81.35, 36.75), control2: p(80.53, 35.07))
    path.addCurve(to: p(70.87, 32), control1: p(77.22, 32.61), control2: p(74.55, 32))
    path.addLine(to: p(64.95, 32))
    path.addLine(to: p(64.95, 23.44))
    path.addLine(to: p(80.55, 5.76))
    path.addLine(to: p(81.99, 10.4))
    path.addLine(to: p(52.63, 10.4))
    path.addLine(to: p(52.63, 0))
    path.addLine(to: p(91.83, 0))
    path.addLine(to: p(91.83, 8.4))
    path.addLine(to: p(76.31, 26.08))
    path.addLine(to: p(69.75, 22.32))
    path.addLine(to: p(73.51, 22.32))
    path.addCurve(to: p(89.11, 26.96), control1: p(80.39, 22.32), control2: p(85.59, 23.87))
    path.addCurve(to: p(94.39, 38.88), control1: p(92.63, 30.05), control2: p(94.39, 34.03))
    path.addCurve(to: p(91.91, 47.76), control1: p(94.39, 42.03), control2: p(93.57, 44.99))
    path.addCurve(to: p(84.31, 54.4), control1: p(90.26, 50.48), control2: p(87.73, 52.69))
    path.addCurve(to: p(71.19, 56.96), control1: p(80.9, 56.11), control2: p(76.53, 56.96))
    path.closeSubpath()
    return path
  }
}
