import AppKit
import SwiftUI
import T3Core

/// A rule from the server's resolved keybindings (`config.keybindings`), as
/// Settings → Keybindings lists it. `Shortcuts` resolves presses with `rule`.
struct Keybinding: Identifiable, Equatable {
  let command: String
  let key: String
  let command_: Bool
  let control: Bool
  let option: Bool
  let shift: Bool
  /// The rule's `when` clause, rebuilt from the parsed form the server returns.
  let when: String?
  let rule: KeybindingRule?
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
    self.rule = KeybindingRule(resolved: rule)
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

  static func from(_ config: JSON) -> [Keybinding] { (config["keybindings"]?.array ?? []).compactMap(Keybinding.init) }

  private var defaults: [(key: String, command: String, when: String?)] {
    Keybindings.defaultSource.filter { $0.command == command }
  }

  /// KeybindingsSettings.logic.ts `sourceForBinding`: not one of the defaults as is.
  var isCustom: Bool {
    !defaults.contains { KeybindingRule(key: $0.key, command: $0.command, when: $0.when) == rule }
  }

  /// `defaultBindingForBinding`: the default with this `when`, else the command's first.
  var defaultBinding: (key: String, when: String?)? {
    let ownWhen = rule?.when
    let match = defaults.first { $0.when.flatMap(WhenNode.init(parsing:)) == ownWhen } ?? defaults.first
    return match.map { ($0.key, $0.when) }
  }

  /// KeybindingsSettings.logic.ts `commandLabel`: "sidebar.toggle" reads "Sidebar: Toggle".
  static func commandLabel(_ command: String) -> String {
    let named = [
      "composer.sendAlternate": "Composer: Opposite Queue or Steer Action",
      "composer.sendBackground": "Composer: Start in Background",
      "composer.sendAndNewThread": "Composer: Send and Start New Thread",
      "thread.steerQueuedMessage": "Queue: Send First Queued Message as Steer",
      "thread.editQueuedMessage": "Queue: Edit Last Queued Message",
      "thread.copyReference": "Pull Request: Copy Link or Thread ID",
      // usageShortcuts.ts METRIC_OPTIONS and WINDOW_OPTIONS.
      "usage.cost": "Usage: Cost",
      "usage.tokens": "Usage: Tokens",
      "usage.limits": "Usage: Limits",
      "usage.period.day": "Usage: Period: Past 24h",
      "usage.period.week": "Usage: Period: 7 days",
      "usage.period.month": "Usage: Period: 30 days",
      "usage.period.quarter": "Usage: Period: 90 days",
      "view.reopenClosed": "Reopen Closed Tab",
      "preview.focusUrl": "Preview: Focus URL",
    ]
    if let label = named[command] { return label }
    if command.hasPrefix("script."), command.hasSuffix(".run") {
      return "Run Script: " + titleCase(String(command.dropFirst("script.".count).dropLast(".run".count)))
    }
    return command.split(separator: ".", omittingEmptySubsequences: false).map { titleCase(String($0)) }
      .joined(separator: ": ")
  }

  /// `titleCaseCommandSegment`: splits camelCase, dashes, underscores and spaces into capitalized words.
  private static func titleCase(_ segment: String) -> String {
    var spaced = ""
    var previous: Character?
    for character in segment {
      if let previous, previous.isASCII, previous.isLowercase || previous.isNumber, character.isASCII,
        character.isUppercase
      {
        spaced.append(" ")
      }
      spaced.append(character)
      previous = character
    }
    return spaced.split { $0 == "-" || $0 == "_" || $0.isWhitespace }
      .map { $0.prefix(1).uppercased() + $0.dropFirst() }
      .joined(separator: " ")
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
        Text("Press the new shortcut for \(Keybinding.commandLabel(recording.command))… (Esc cancels)").font(Theme.Text.xs).foregroundStyle(Theme.warning)
      }
    } content: {
      ForEach(Self.inDefaultOrder(model.keybindings)) { binding in
        SettingsRow(Keybinding.commandLabel(binding.command), description: binding.when.map { "When \($0)" }) {
          if binding.isCustom {
            Text("Custom").font(Theme.Text.xxs).foregroundStyle(Theme.mutedForeground)
          }
          Text(binding.label).font(Theme.Text.mono)
            .padding(.horizontal, 6).frame(height: 20)
            .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Theme.border))
          SettingsIconButton(icon: "record.circle", label: "Change shortcut") { recording = binding }
          if binding.isCustom, let fallback = binding.defaultBinding {
            SettingsIconButton(icon: "arrow.uturn.backward", label: "Reset to default") {
              Task { await change(binding, to: fallback.key, when: fallback.when) }
            }
          }
          SettingsIconButton(icon: "trash", label: "Remove", destructive: true) { Task { await remove(binding) } }
        }
      }
    }
    .background(KeyRecorder(active: recording != nil) { value in
      guard let binding = recording else { return }
      recording = nil
      if let value { Task { await change(binding, to: value, when: binding.when) } }
    })
    if let error { Text(error).font(Theme.Text.xs).foregroundStyle(Theme.error).padding(.horizontal, 16) }
  }

  private func change(_ binding: Keybinding, to value: String, when: String?) async {
    guard let connection = model.viewConnection else { return }
    do {
      _ = try await connection.call(
        "server.upsertKeybinding",
        payload: .object(
          ([
            "key": .string(value), "command": .string(binding.command), "when": when.map(JSON.string) ?? .null,
            "replace": Self.target(binding),
          ] as [String: JSON]).filter { $0.value != .null }))
      error = nil
      await model.reloadConfig()
    } catch {
      self.error = "\(error)"
    }
  }

  /// The server appends a rebound rule; keep it where its command's default sits.
  static func inDefaultOrder(_ bindings: [Keybinding]) -> [Keybinding] {
    let commands = Keybindings.defaultSource.map(\.command)
    let rank = Dictionary(commands.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
    return bindings.enumerated().sorted {
      let (left, right) = (rank[$0.element.command] ?? Int.max, rank[$1.element.command] ?? Int.max)
      return left != right ? left < right : $0.offset < $1.offset
    }.map(\.element)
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

  static func dismantleNSView(_ view: NSView, coordinator: Coordinator) {
    coordinator.update(active: false) { _ in }
  }

  @MainActor final class Coordinator {
    private var monitor: Any?

    func update(active: Bool, captured: @escaping (String?) -> Void) {
      if let monitor { NSEvent.removeMonitor(monitor) }
      monitor = nil
      Shortcuts.shared.recording = active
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
