import AppKit
import SwiftUI

/// The web client's default theme tokens (apps/web/src/index.css), light and
/// dark, so the native views match the web and desktop apps.
enum Theme {
  static let background = adaptive(light: 0xFCFCFC, dark: 0x0A0A0A)
  static let foreground = adaptive(light: 0x27272A, dark: 0xF5F5F5)
  static let card = adaptive(light: 0xFFFFFF, dark: 0x111111)
  static let sidebar = adaptive(light: 0xFAFAFA, dark: 0x111111)
  static let muted = adaptive(light: 0xFAFAFA, dark: 0x161616)
  static let mutedForeground = adaptive(light: 0x71717A, dark: 0x8A8A8A)
  static let accent = adaptive(light: 0xF4F4F5, dark: 0x1A1A1A)
  static let border = adaptive(light: 0xE4E4E7, dark: 0x1F1F1F)
  static let input = adaptive(light: 0xD4D4D8, dark: 0x2A2A2A)
  static let primary = adaptive(light: 0x2D50D6, dark: 0x3F66E6)
  static let success = Color(hex: 0x10B981)
  static let warning = Color(hex: 0xF59E0B)
  static let info = Color(hex: 0x3B82F6)
  static let error = adaptive(light: 0xEF4444, dark: 0xF15A5A)
  /// `--sidebar-row-hover`. Light uses zinc-100: the web's zinc-25 assumes a
  /// glass sidebar and is invisible on the opaque zinc-50 one.
  static let sidebarRowHover = adaptive(light: 0xF4F4F5, dark: 0x1A1A1A)
  /// `--sidebar-row-selected`: white in light, `--muted` in dark.
  static let sidebarRowSelected = adaptive(light: 0xFFFFFF, dark: 0x161616)

  /// `--radius` and the derived `rounded-*` sizes.
  static var radius: CGFloat { Zoom.px(10) }
  static var radiusSmall: CGFloat { Zoom.px(6) }
  static var radiusLarge: CGFloat { Zoom.px(14) }

  /// `--chat-content-max-width` (46rem): the transcript and composer lane.
  static var chatContentMaxWidth: CGFloat { Zoom.px(736) }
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
    didSet { UserDefaults.standard.set(level, forKey: "zoomLevel") }
  }

  var factor: CGFloat { pow(1.2, level) }

  /// `T3_ZOOM_LEVEL` overrides the saved level, for scripted snapshots.
  private init() {
    if let forced = Double(Debug.environment["T3_ZOOM_LEVEL"] ?? "") { level = forced }
    level = min(max(level, Self.levels.lowerBound), Self.levels.upperBound)
  }

  func zoomIn() { level = min(Self.levels.upperBound, level + 0.5) }
  func zoomOut() { level = max(Self.levels.lowerBound, level - 0.5) }
  func reset() { level = 0 }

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
