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
  static let radius: CGFloat = 10
  static let radiusSmall: CGFloat = 6
  static let radiusLarge: CGFloat = 14

  /// `--chat-content-max-width` (46rem): the transcript and composer lane.
  static let chatContentMaxWidth: CGFloat = 736
  /// `--chat-composer-outline`: black 8% in light, white 5% in dark.
  static let composerOutline = Color(nsColor: NSColor(name: nil) { appearance in
    appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
      ? NSColor(white: 1, alpha: 0.05) : NSColor(white: 0, alpha: 0.08)
  })

  /// Tailwind text sizes the web uses (`text-xs` … `text-base`).
  enum Text {
    static let xxs = Font.system(size: 11)
    static let xs = Font.system(size: 12)
    static let sm = Font.system(size: 13)
    static let base = Font.system(size: 14)
    static let mono = Font.system(size: 12, design: .monospaced)
  }

  static func adaptive(light: UInt32, dark: UInt32) -> Color {
    Color(nsColor: NSColor(name: nil) { appearance in
      appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? NSColor(hex: dark) : NSColor(hex: light)
    })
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
