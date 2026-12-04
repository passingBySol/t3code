import AppKit
import Foundation
import SwiftUI
import T3Core

/// One theme's colors for the roles the `Theme` tokens read, as sRGB hex per
/// appearance. Built-ins come from packages/shared/src/themePalettes.ts
/// (harness/gen-themes.ts); imported ones from a web theme file.
struct ThemePalette: Codable, Identifiable, Equatable {
  let id: String
  let label: String
  /// canvas, text, surface, sidebar, muted, mutedForeground, accentSurface,
  /// border, input, messageAction, error, warning, sidebarRowHover, sidebarRowSelected.
  let light: [UInt32]
  let dark: [UInt32]
  /// Set when the file had only one appearance: picking it switches to that one.
  var onlyAppearance: String?

  static let roles = [
    "canvas", "text", "surface", "sidebar", "muted", "mutedForeground", "accentSurface", "border", "input",
    "messageAction", "error", "warning", "sidebarRowHover", "sidebarRowSelected",
  ]

  /// The web's stock palette, as index.css paints it without a theme.
  static let standard = ThemePalette(
    id: "default", label: "T3 Code",
    light: [
      0xFCFCFC, 0x27272A, 0xFFFFFF, 0xFAFAFA, 0xFAFAFA, 0x71717A, 0xF4F4F5, 0xE4E4E7, 0xD4D4D8, 0x2D50D6, 0xEF4444,
      0xF59E0B, 0xF4F4F5, 0xFFFFFF,
    ],
    dark: [
      0x0A0A0A, 0xF5F5F5, 0x111111, 0x111111, 0x161616, 0x8A8A8A, 0x1A1A1A, 0x1F1F1F, 0x2A2A2A, 0x3F66E6, 0xF15A5A,
      0xF59E0B, 0x1A1A1A, 0x161616,
    ])

  /// Reads a theme file exported from the web or desktop app
  /// (`serializeThemeFile`: `{id, name, appearance, colors, variants}`).
  /// Missing roles fall back to the stock palette, as `parseThemeFile` does.
  static func parseFile(_ data: Data) -> ThemePalette? {
    guard let file = try? JSON.parse(data), let id = file["id"]?.string,
      let name = file["name"]?.string, let appearance = file["appearance"]?.string,
      appearance == "light" || appearance == "dark"
    else { return nil }
    func half(_ colors: JSON?, _ fallback: [UInt32]) -> [UInt32]? {
      guard let colors = colors?.object else { return nil }
      return roles.enumerated().map { index, role in colors[role]?.string.flatMap(parseColor) ?? fallback[index] }
    }
    let base = half(file["colors"], appearance == "light" ? standard.light : standard.dark)
    guard let base else { return nil }
    let other = appearance == "light" ? "dark" : "light"
    let variant = half(file["variants"]?[other], other == "light" ? standard.light : standard.dark)
    return ThemePalette(
      id: id, label: name,
      light: appearance == "light" ? base : variant ?? standard.light,
      dark: appearance == "dark" ? base : variant ?? standard.dark,
      onlyAppearance: variant == nil ? appearance : nil)
  }

  /// `#rgb`, `#rrggbb`, `#rrggbbaa`, or `oklch(L C h[ / a])` (the canonical
  /// form theme files carry). Alpha is dropped.
  static func parseColor(_ text: String) -> UInt32? {
    let value = text.trimmingCharacters(in: .whitespaces).lowercased()
    if value.hasPrefix("#") {
      var hex = String(value.dropFirst())
      if hex.count == 3 { hex = hex.map { "\($0)\($0)" }.joined() }
      guard hex.count == 6 || hex.count == 8 else { return nil }
      return UInt32(hex.prefix(6), radix: 16)
    }
    guard value.hasPrefix("oklch("), value.hasSuffix(")") else { return nil }
    let body = value.dropFirst(6).dropLast().split(separator: "/")[0]
    let parts = body.split(separator: " ").map(String.init)
    guard parts.count == 3 else { return nil }
    let lightness = parts[0].hasSuffix("%") ? Double(parts[0].dropLast()).map { $0 / 100 } : Double(parts[0])
    guard let lightness, let chroma = Double(parts[1]), let hue = Double(parts[2].replacingOccurrences(of: "deg", with: ""))
    else { return nil }
    return oklchToHex(lightness, chroma, hue)
  }

  /// The OKLab → linear sRGB matrices from culori, which the web uses.
  static func oklchToHex(_ lightness: Double, _ chroma: Double, _ hue: Double) -> UInt32 {
    let a = chroma * cos(hue * .pi / 180)
    let b = chroma * sin(hue * .pi / 180)
    let l = pow(lightness + 0.3963377774 * a + 0.2158037573 * b, 3)
    let m = pow(lightness - 0.1055613458 * a - 0.0638541728 * b, 3)
    let s = pow(lightness - 0.0894841775 * a - 1.291485548 * b, 3)
    let linear = [
      4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s,
      -1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s,
      -0.0041960863 * l - 0.7034186147 * m + 1.707614701 * s,
    ]
    return linear.reduce(UInt32(0)) { hex, channel in
      let clamped = min(1, max(0, channel))
      let gamma = clamped <= 0.0031308 ? 12.92 * clamped : 1.055 * pow(clamped, 1 / 2.4) - 0.055
      return hex << 8 | UInt32((gamma * 255).rounded())
    }
  }
}

/// The colors `Theme` hands out, resolved for light and dark.
struct ThemeTokens {
  let background, foreground, card, sidebar, muted, mutedForeground, accent, border, input, primary: Color
  let error, warning, sidebarRowHover, sidebarRowSelected: Color

  init(_ palette: ThemePalette) {
    let colors = zip(palette.light, palette.dark).map { Theme.adaptive(light: $0, dark: $1) }
    (background, foreground, card, sidebar, muted, mutedForeground, accent) =
      (colors[0], colors[1], colors[2], colors[3], colors[4], colors[5], colors[6])
    (border, input, primary, error, warning, sidebarRowHover, sidebarRowSelected) =
      (colors[7], colors[8], colors[9], colors[10], colors[11], colors[12], colors[13])
  }
}

/// The chosen theme, kept on this Mac like the web keeps `t3code:theme` in
/// local storage. Views read tokens through `Theme`, so Observation repaints
/// them when the choice changes. Reads happen anywhere; writes on the main actor.
@Observable
final class ThemeStore: @unchecked Sendable {
  nonisolated(unsafe) static let shared = ThemeStore()

  private(set) var selectedId: String
  private(set) var custom: [ThemePalette]
  private(set) var tokens: ThemeTokens

  /// ClientSettings `chatWidth`: comfortable, wide or full (index.css `data-chat-width`).
  var chatWidth = UserDefaults.standard.string(forKey: "chatWidth") ?? "comfortable" {
    didSet { UserDefaults.standard.set(chatWidth, forKey: "chatWidth") }
  }

  var chatContentMaxWidth: CGFloat {
    switch chatWidth {
    case "wide": 1152
    case "full": .infinity
    default: 736
    }
  }

  var all: [ThemePalette] { [.standard] + ThemePalette.builtIn + custom }

  private init() {
    let defaults = UserDefaults.standard
    custom = defaults.data(forKey: "customThemes").flatMap { try? JSONDecoder().decode([ThemePalette].self, from: $0) } ?? []
    selectedId = defaults.string(forKey: "theme") ?? ThemePalette.standard.id
    tokens = ThemeTokens(.standard)
    tokens = ThemeTokens(palette(selectedId) ?? .standard)
  }

  func palette(_ id: String) -> ThemePalette? { all.first { $0.id == id } }

  @MainActor func select(_ id: String) {
    guard let palette = palette(id) else { return }
    selectedId = id
    tokens = ThemeTokens(palette)
    UserDefaults.standard.set(id, forKey: "theme")
    if let only = palette.onlyAppearance { setAppearance(only) }
  }

  /// Adds or replaces a theme from a web theme file and selects it.
  @MainActor func importFile(_ url: URL) -> Bool {
    guard let data = try? Data(contentsOf: url), let palette = ThemePalette.parseFile(data),
      ThemePalette.builtIn.allSatisfy({ $0.id != palette.id }), palette.id != ThemePalette.standard.id
    else { return false }
    custom.removeAll { $0.id == palette.id }
    custom.append(palette)
    saveCustom()
    select(palette.id)
    return true
  }

  @MainActor func remove(_ id: String) {
    custom.removeAll { $0.id == id }
    saveCustom()
    if selectedId == id { select(ThemePalette.standard.id) }
  }

  @MainActor func setAppearance(_ value: String) {
    UserDefaults.standard.set(value, forKey: "appearance")
    AppearanceSettingsView.apply(value)
  }

  /// useDefaultTheme.ts: an environment's `defaultTheme` applies once per
  /// generation (theme + set time), so a later local choice sticks until the
  /// environment sets a theme again. Ids this Mac cannot resolve wait.
  @MainActor func adoptDefault(settings: JSON, environment: String) {
    guard let theme = settings["defaultTheme"]?.string, !theme.isEmpty, palette(theme) != nil else { return }
    let setAt = settings["defaultThemeSetAt"]?.string ?? ""
    let generation = setAt.isEmpty ? theme : "\(theme)@\(setAt)"
    let key = "defaultThemeApplied.\(environment)"
    guard UserDefaults.standard.string(forKey: key) != generation else { return }
    select(theme)
    UserDefaults.standard.set(generation, forKey: key)
  }

  private func saveCustom() {
    UserDefaults.standard.set(try? JSONEncoder().encode(custom), forKey: "customThemes")
  }
}
