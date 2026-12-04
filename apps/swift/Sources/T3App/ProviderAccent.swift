import AppKit
import SwiftUI
import T3Core

/// ProviderAccentColorPicker.tsx: a color well, its hex, and "Clear color".
/// Drags in the color panel commit after `delay`, so one drag is one write.
struct ProviderAccentColorControl: View {
  /// A normalized `#rrggbb`, or `nil` for none.
  let value: String?
  var delay: Duration = .zero
  let commit: (String?) -> Void
  @State private var draft: String?
  @State private var pending: Task<Void, Never>?
  @State private var adding = false

  var body: some View {
    let current = draft ?? value
    HStack(spacing: 6) {
      // No color yet: a plus, as the web shows, instead of a well with a made-up color.
      if current == nil && !adding {
        SettingsIconButton(icon: "plus", label: "Add accent color") { adding = true }
      } else {
        ColorPicker(
          "Accent color",
          selection: Binding(
            get: { providerAccentColor(current) ?? Color(hex: 0x2563EB) },
            set: { schedule(hexString($0)) }),
          supportsOpacity: false
        )
        .labelsHidden()
        .help("Change accent color")
        SettingsTextField(value: current ?? "", placeholder: "#rrggbb", width: 84, mono: true) { text in
          guard let hex = SettingsPatch.normalizedAccentColor(text) ?? (text.isEmpty ? "" : nil) else { return }
          schedule(hex.isEmpty ? nil : hex, now: true)
        }
        SettingsIconButton(icon: "xmark", label: "Clear color") {
          adding = false
          schedule(nil, now: true)
        }
      }
    }
    .onChange(of: value) { if pending == nil { draft = nil } }
    .onDisappear {
      // A drag still waiting for its delay is saved, as the web does on unmount.
      guard let pending else { return }
      pending.cancel()
      commit(draft)
    }
  }

  private func schedule(_ hex: String?, now: Bool = false) {
    draft = hex
    pending?.cancel()
    pending = nil
    if now || delay == .zero {
      commit(hex)
      return
    }
    pending = Task {
      try? await Task.sleep(for: delay)
      guard !Task.isCancelled else { return }
      pending = nil
      commit(hex)
    }
  }
}

func providerAccentColor(_ hex: String?) -> Color? {
  guard let hex = SettingsPatch.normalizedAccentColor(hex), let value = UInt32(hex.dropFirst(), radix: 16) else { return nil }
  return Color(hex: value)
}

private func hexString(_ color: Color) -> String {
  let rgb = NSColor(color).usingColorSpace(.sRGB) ?? .black
  let channel = { (value: CGFloat) in Int((min(max(value, 0), 1) * 255).rounded()) }
  return String(format: "#%02x%02x%02x", channel(rgb.redComponent), channel(rgb.greenComponent), channel(rgb.blueComponent))
}

/// providerInstanceDisplay.ts `providerInstanceInitials`.
func providerInitials(_ label: String) -> String {
  let words = label.replacing(/[_-]+/, with: " ").split(whereSeparator: \.isWhitespace)
  guard let first = words.first else { return "" }
  if words.count == 1 { return String(first.prefix(2)).uppercased() }
  return words.prefix(2).compactMap { $0.first.map { String($0).uppercased() } }.joined()
}

/// The initials badge on a provider mark with an accent color (ProviderInstanceIcon.tsx).
struct ProviderAccentBadge: View {
  let name: String
  let hex: String

  var body: some View {
    if let color = providerAccentColor(hex), let value = UInt32(hex.dropFirst(), radix: 16) {
      Text(providerInitials(name))
        .font(.system(size: 7, weight: .semibold))
        .foregroundStyle(Self.prefersBlack(value) ? Color.black : Color.white)
        .padding(.horizontal, 2)
        .frame(minWidth: 12, minHeight: 12)
        .background(color, in: Capsule())
        .overlay { Capsule().strokeBorder(Theme.card, lineWidth: 1) }
        .offset(x: 5, y: 5)
    }
  }

  /// `providerAccentForegroundColor`: black or white, whichever contrasts more.
  static func prefersBlack(_ rgb: UInt32) -> Bool {
    let linear = { (shift: UInt32) -> Double in
      let value = Double((rgb >> shift) & 0xFF) / 255
      return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
    }
    let luminance = 0.2126 * linear(16) + 0.7152 * linear(8) + 0.0722 * linear(0)
    return (luminance + 0.05) / 0.05 >= 1.05 / (luminance + 0.05)
  }
}

/// A local ACP command's `commandArgs` (ProviderSettingsForm.tsx `ProviderCommandArguments`).
struct CommandArgumentsEditor: View {
  let args: [String]
  let onChange: ([String]) -> Void
  @State private var rows: [Row] = []
  @State private var published: [String]?

  struct Row: Identifiable {
    var id = UUID()
    var value: String
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      SettingsRow("Arguments", description: "One literal argument per row, in launch order.") {
        Button {
          update(rows + [Row(value: "")])
        } label: {
          Label("Add argument", systemImage: "plus").font(Theme.Text.xs)
        }
        .controlSize(.small)
      }
      if !rows.isEmpty {
        VStack(alignment: .leading, spacing: 8) {
          ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
            HStack(spacing: 6) {
              SettingsTextField(value: row.value, width: nil, mono: true) { next in
                update(rows.map { $0.id == row.id ? Row(id: $0.id, value: next) : $0 })
              }
              .accessibilityLabel("Argument \(index + 1)")
              SettingsIconButton(icon: "xmark", label: "Remove argument \(index + 1)", destructive: true) {
                update(rows.filter { $0.id != row.id })
              }
            }
          }
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 12)
      }
    }
    .onAppear { rows = args.map { Row(value: $0) } }
    .onChange(of: args) { _, now in
      // Our own write echoing back keeps the rows (and their ids) as they are.
      if now != published { rows = now.map { Row(value: $0) } }
      published = nil
    }
  }

  private func update(_ next: [Row]) {
    rows = next
    published = next.map(\.value)
    onChange(next.map(\.value))
  }
}
