import AppKit
import SwiftUI

/// The web client's default theme tokens (apps/web/src/index.css), light and
/// dark, so the native views match the web and desktop apps.
enum Theme {
  static var background: Color { ThemeStore.shared.tokens.background }
  static var foreground: Color { ThemeStore.shared.tokens.foreground }
  static var card: Color { ThemeStore.shared.tokens.card }
  static var sidebar: Color { ThemeStore.shared.tokens.sidebar }
  static var muted: Color { ThemeStore.shared.tokens.muted }
  static var mutedForeground: Color { ThemeStore.shared.tokens.mutedForeground }
  static var accent: Color { ThemeStore.shared.tokens.accent }
  static var border: Color { ThemeStore.shared.tokens.border }
  static var input: Color { ThemeStore.shared.tokens.input }
  static var primary: Color { ThemeStore.shared.tokens.primary }
  static let success = Color(hex: 0x10B981)
  static var warning: Color { ThemeStore.shared.tokens.warning }
  static let info = Color(hex: 0x3B82F6)
  static var error: Color { ThemeStore.shared.tokens.error }
  static var sidebarRowHover: Color { ThemeStore.shared.tokens.sidebarRowHover }
  static var sidebarRowSelected: Color { ThemeStore.shared.tokens.sidebarRowSelected }

  /// `--radius` and the derived `rounded-*` sizes.
  static var radius: CGFloat { Zoom.px(10) }
  static var radiusSmall: CGFloat { Zoom.px(6) }
  static var radiusLarge: CGFloat { Zoom.px(14) }

  /// `--chat-content-max-width` (46rem): the transcript and composer lane.
  static var chatContentMaxWidth: CGFloat { Zoom.px(ThemeStore.shared.chatContentMaxWidth) }
  /// `--chat-composer-outline`: black 8% in light, white 5% in dark.
  static let composerOutline = Color(nsColor: NSColor(name: nil) { appearance in
    appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
      ? NSColor(white: 1, alpha: 0.05) : NSColor(white: 0, alpha: 0.08)
  })

  /// Tailwind text sizes the web uses (`text-xs` … `text-base`).
  enum Text {
    static var xxs: Font { .scaled(11) }
    static var xs: Font { .scaled(12) }
    static var sm: Font { .scaled(13) }
    static var base: Font { .scaled(14) }
    static var mono: Font { .scaled(12, design: .monospaced) }
  }

  static func adaptive(light: UInt32, dark: UInt32) -> Color {
    Color(nsColor: NSColor(name: nil) { appearance in
      appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? NSColor(hex: dark) : NSColor(hex: light)
    })
  }
}

/// View → Zoom In / Out / Actual Size, as in the Electron app: Chromium zoom
/// levels in ±0.5 steps, factor 1.2^level, kept across launches. Fonts and
/// metrics multiply the factor, so text re-lays out crisply instead of being
/// scaled as a bitmap. Views that read it re-render when it changes.
@Observable final class Zoom: @unchecked Sendable {
  static let shared = Zoom()
  /// 53%–207% (Chromium allows 300%, but past about 200% the sidebar and
  /// the chat lane no longer fit a laptop window side by side).
  static let levels: ClosedRange<Double> = -3.5...4

  private(set) var level = UserDefaults.standard.double(forKey: "zoomLevel") {
    didSet {
      UserDefaults.standard.set(level, forKey: "zoomLevel")
      guard Debug.tracing else { return }
      // `T3_TRACE`: time from the change to the end of the first commit that renders it.
      let start = CACurrentMediaTime()
      let pressed = NSApp.currentEvent.map { ProcessInfo.processInfo.systemUptime - $0.timestamp } ?? 0
      CATransaction.setCompletionBlock {
        Debug.trace(String(format: "zoom %.2f rendered after %.0fms (+%.0fms from key press)",
          pow(1.2, self.level), (CACurrentMediaTime() - start) * 1000, pressed * 1000))
      }
    }
  }

  var factor: CGFloat { pow(1.2, level) }

  /// `T3_ZOOM_LEVEL` overrides the saved level, for scripted snapshots.
  private init() {
    if let forced = Double(Debug.environment["T3_ZOOM_LEVEL"] ?? "") { level = forced }
    level = min(max(level, Self.levels.lowerBound), Self.levels.upperBound)
  }

  @MainActor func zoomIn() { step(to: (target ?? level) + 0.5) }
  @MainActor func zoomOut() { step(to: (target ?? level) - 0.5) }
  @MainActor func reset() { step(to: 0) }

  /// A zoom step re-renders the whole window, so presses typed during one queue
  /// up. While more key presses wait, a press only moves the target; the last
  /// applies it, so ⌘= ⌘= ⌘= costs one re-render and a single press none extra.
  @ObservationIgnored private var target: Double?

  @MainActor private func step(to next: Double) {
    target = min(max(next, Self.levels.lowerBound), Self.levels.upperBound)
    let pending = NSApp.nextEvent(matching: .keyDown, until: .distantPast, inMode: .default, dequeue: false)
    guard pending == nil, let target else { return }
    self.target = nil
    if target != level { level = target }
  }

  static func px(_ value: CGFloat) -> CGFloat { (value * shared.factor).rounded() }
}

extension Font {
  /// `Font.system(size:)` at the current zoom.
  static func scaled(_ size: CGFloat, weight: Font.Weight = .regular, design: Font.Design = .default) -> Font {
    .system(size: size * Zoom.shared.factor, weight: weight, design: design)
  }

  /// A macOS text style at the current zoom; plain `.body` or `.caption` ignore it.
  static func ui(_ style: Font.TextStyle) -> Font {
    switch style {
    case .largeTitle: .scaled(26)
    case .title: .scaled(22)
    case .title2: .scaled(17)
    case .title3: .scaled(15)
    case .headline: .scaled(13, weight: .bold)
    case .subheadline: .scaled(11)
    case .callout: .scaled(12)
    case .footnote, .caption, .caption2: .scaled(10)
    default: .scaled(13)
    }
  }
}

extension Color {
  init(hex: UInt32) { self.init(nsColor: NSColor(hex: hex)) }
}

extension NSColor {
  convenience init(hex: UInt32) {
    self.init(
      srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
      blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
  }
}

/// Liquid Glass for surfaces floating over the window on macOS 26, as the
/// composer and the thread card; a card with an outline and soft shadow before.
struct GlassCard: ViewModifier {
  let cornerRadius: CGFloat

  func body(content: Content) -> some View {
    let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
    if #available(macOS 26, *) {
      // Glass as a background layer, so the content keeps its own layout and alignment guides.
      content.background { Color.clear.glassEffect(.regular, in: shape) }.contentShape(shape)
    } else {
      content.background(Theme.card, in: shape).overlay(shape.strokeBorder(Theme.border)).contentShape(shape)
        .shadow(color: .black.opacity(0.08), radius: 12, y: 4)
    }
  }
}

extension View {
  func glassCard(cornerRadius: CGFloat) -> some View { modifier(GlassCard(cornerRadius: cornerRadius)) }
}
