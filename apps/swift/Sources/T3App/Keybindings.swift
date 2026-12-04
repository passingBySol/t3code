import AppKit
import SwiftUI
import T3Core

/// The server's resolved keybindings (`config.keybindings`), applied to the
/// app's menu commands. `mod` is ⌘ on macOS, as in the web client.
struct Keybinding: Identifiable, Equatable {
  let command: String
  let key: String
  let command_: Bool
  let control: Bool
  let option: Bool
  let shift: Bool
  /// The rule's `when` clause, rebuilt from the parsed form the server returns.
  let when: String?
  var conditional: Bool { when != nil }
  var id: String { command + value }

  init?(_ rule: JSON) {
    guard let command = rule["command"]?.string, let shortcut = rule["shortcut"], let key = shortcut["key"]?.string
    else { return nil }
    self.command = command
    self.key = key
    command_ = shortcut["modKey"]?.bool == true || shortcut["metaKey"]?.bool == true
    control = shortcut["ctrlKey"]?.bool == true
    option = shortcut["altKey"]?.bool == true
    shift = shortcut["shiftKey"]?.bool == true
    when = rule["whenAst"].flatMap(Self.when)
  }

  /// `whenAst` back to its source form: identifiers, `!`, `&&`, `||`.
  static func when(_ node: JSON) -> String? {
    switch node["type"]?.string {
    case "identifier": return node["name"]?.string
    case "not": return node["node"].flatMap(when).map { "!\(wrap($0))" }
    case "and", "or":
      guard let left = node["left"].flatMap(when), let right = node["right"].flatMap(when) else { return nil }
      return "\(left) \(node["type"]?.string == "and" ? "&&" : "||") \(right)"
    default: return nil
    }
  }

  private static func wrap(_ text: String) -> String { text.contains(" ") ? "(\(text))" : text }

  /// The stored string form (`mod+shift+k`).
  var value: String {
    var parts: [String] = []
    if command_ { parts.append("mod") }
    if control { parts.append("ctrl") }
    if option { parts.append("alt") }
    if shift { parts.append("shift") }
    parts.append(key)
    return parts.joined(separator: "+")
  }

  var label: String {
    (control ? "⌃" : "") + (option ? "⌥" : "") + (shift ? "⇧" : "") + (command_ ? "⌘" : "") + key.uppercased()
  }

  var shortcut: KeyboardShortcut? {
    let equivalent: KeyEquivalent
    switch key {
    case "enter": equivalent = .return
    case "escape": equivalent = .escape
    case "tab": equivalent = .tab
    case "arrowup": equivalent = .upArrow
    case "arrowdown": equivalent = .downArrow
    case "arrowleft": equivalent = .leftArrow
    case "arrowright": equivalent = .rightArrow
    default:
      guard key.count == 1, let character = key.first else { return nil }
      equivalent = KeyEquivalent(character)
    }
    var modifiers: EventModifiers = []
    if command_ { modifiers.insert(.command) }
    if control { modifiers.insert(.control) }
    if option { modifiers.insert(.option) }
    if shift { modifiers.insert(.shift) }
    return KeyboardShortcut(equivalent, modifiers: modifiers)
  }

  static func from(_ config: JSON) -> [Keybinding] { (config["keybindings"]?.array ?? []).compactMap(Keybinding.init) }
}

extension View {
  /// The user's binding for `command`, else `fallback`.
  func shortcut(_ command: String, _ bindings: [Keybinding], fallback: KeyboardShortcut?) -> some View {
    // Conditions name web focus contexts (terminal, preview) with no equivalent
    // here, so a conditional binding applies everywhere.
    keyboardShortcut(
      (bindings.first { $0.command == command && !$0.conditional } ?? bindings.first { $0.command == command })?.shortcut
        ?? fallback)
  }
}

/// Settings → Keybindings: every binding, re-recordable and removable.
struct KeybindingsSettingsView: View {
  let model: AppModel
  @State private var recording: Keybinding?
  @State private var error: String?

  var body: some View {
    SettingsSection("Keybindings") {
      if let recording {
        Text("Press the new shortcut for \(recording.command)… (Esc cancels)").font(Theme.Text.xs).foregroundStyle(Theme.warning)
      }
    } content: {
      ForEach(model.keybindings) { binding in
        SettingsRow(binding.command, description: binding.when.map { "When \($0)" }) {
          Text(binding.label).font(Theme.Text.mono)
            .padding(.horizontal, 6).frame(height: 20)
            .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Theme.border))
          SettingsIconButton(icon: "record.circle", label: "Change shortcut") { recording = binding }
          SettingsIconButton(icon: "trash", label: "Remove", destructive: true) { Task { await remove(binding) } }
        }
      }
    }
    .background(KeyRecorder(active: recording != nil) { value in
      guard let binding = recording else { return }
      recording = nil
      if let value { Task { await change(binding, to: value) } }
    })
    if let error { Text(error).font(Theme.Text.xs).foregroundStyle(Theme.error).padding(.horizontal, 16) }
  }

  private func change(_ binding: Keybinding, to value: String) async {
    guard let connection = model.viewConnection else { return }
    do {
      _ = try await connection.call(
        "server.upsertKeybinding",
        payload: .object(
          ([
            "key": .string(value), "command": .string(binding.command), "when": binding.when.map(JSON.string) ?? .null,
            "replace": Self.target(binding),
          ] as [String: JSON]).filter { $0.value != .null }))
      error = nil
      await model.reloadConfig()
    } catch {
      self.error = "\(error)"
    }
  }

  static func target(_ binding: Keybinding) -> JSON {
    var target: [String: JSON] = ["key": .string(binding.value), "command": .string(binding.command)]
    if let when = binding.when { target["when"] = .string(when) }
    return .object(target)
  }

  private func remove(_ binding: Keybinding) async {
    guard let connection = model.viewConnection else { return }
    do {
      _ = try await connection.call(
        "server.removeKeybinding", payload: Self.target(binding))
      error = nil
      await model.reloadConfig()
    } catch {
      self.error = "\(error)"
    }
  }
}

/// Captures the next key press as a binding value while active.
private struct KeyRecorder: NSViewRepresentable {
  let active: Bool
  let captured: (String?) -> Void

  func makeNSView(context: Context) -> NSView { NSView() }

  func updateNSView(_ view: NSView, context: Context) {
    context.coordinator.update(active: active, captured: captured)
  }

  func makeCoordinator() -> Coordinator { Coordinator() }

  final class Coordinator {
    private var monitor: Any?

    func update(active: Bool, captured: @escaping (String?) -> Void) {
      if let monitor { NSEvent.removeMonitor(monitor) }
      monitor = nil
      guard active else { return }
      monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
        if event.keyCode == 53 {
          captured(nil)
          return nil
        }
        guard let key = event.charactersIgnoringModifiers?.lowercased(), !key.isEmpty else { return event }
        var parts: [String] = []
        let flags = event.modifierFlags
        if flags.contains(.command) { parts.append("mod") }
        if flags.contains(.control) { parts.append("ctrl") }
        if flags.contains(.option) { parts.append("alt") }
        if flags.contains(.shift) { parts.append("shift") }
        parts.append(key == " " ? "space" : key)
        captured(parts.joined(separator: "+"))
        return nil
      }
    }
  }
}
