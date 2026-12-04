import Foundation

/// Port of packages/shared/src/keybindings.ts and the resolution half of
/// apps/web/src/keybindings.ts. Checked by `node harness/check-keybindings.ts`.
public struct KeyShortcut: Equatable, Hashable, Sendable {
  public var key: String
  public var meta = false
  public var ctrl = false
  public var shift = false
  public var alt = false
  /// ⌘ on macOS, Ctrl elsewhere; this client only runs on macOS.
  public var mod = false

  public init(key: String, meta: Bool = false, ctrl: Bool = false, shift: Bool = false, alt: Bool = false, mod: Bool = false) {
    self.key = key
    self.meta = meta
    self.ctrl = ctrl
    self.shift = shift
    self.alt = alt
    self.mod = mod
  }

  public init?(_ json: JSON) {
    guard let key = json["key"]?.string else { return nil }
    self.init(
      key: key, meta: json["metaKey"]?.bool == true, ctrl: json["ctrlKey"]?.bool == true,
      shift: json["shiftKey"]?.bool == true, alt: json["altKey"]?.bool == true, mod: json["modKey"]?.bool == true)
  }

  /// `parseKeybindingShortcut`.
  public init?(parsing value: String) {
    var tokens = value.lowercased().split(separator: "+", omittingEmptySubsequences: false)
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
    var trailingEmpty = 0
    while tokens.last == "" {
      trailingEmpty += 1
      tokens.removeLast()
    }
    if trailingEmpty > 0 { tokens.append("+") }
    guard !tokens.isEmpty, !tokens.contains("") else { return nil }
    var key: String?
    self.init(key: "")
    for token in tokens {
      switch token {
      case "cmd", "meta": meta = true
      case "ctrl", "control": ctrl = true
      case "shift": shift = true
      case "alt", "option": alt = true
      case "mod": mod = true
      default:
        guard key == nil else { return nil }
        key = token == "space" ? " " : token == "esc" ? "escape" : token
      }
    }
    guard let key else { return nil }
    self.key = key
  }

  /// The modifiers an event must carry on macOS, where `mod` is ⌘.
  public var needsMeta: Bool { meta || mod }

  /// `formatShortcutLabel` on macOS: ⌃⌥⇧⌘ then the key.
  public var label: String {
    (ctrl ? "⌃" : "") + (alt ? "⌥" : "") + (shift ? "⇧" : "") + (needsMeta ? "⌘" : "") + Self.keyLabel(key)
  }

  /// `formatShortcutKeyLabel`.
  public static func keyLabel(_ key: String) -> String {
    switch key {
    case " ": return "Space"
    case "escape": return "Esc"
    case "arrowup": return "Up"
    case "arrowdown": return "Down"
    case "arrowleft": return "Left"
    case "arrowright": return "Right"
    default: return key.count == 1 ? key.uppercased() : key.prefix(1).uppercased() + key.dropFirst()
    }
  }

  /// `shortcutConflictKey` on macOS.
  var conflictKey: KeyShortcut { KeyShortcut(key: key, meta: needsMeta, ctrl: ctrl, shift: shift, alt: alt) }
}

public indirect enum WhenNode: Equatable, Sendable {
  case identifier(String)
  case not(WhenNode)
  case and(WhenNode, WhenNode)
  case or(WhenNode, WhenNode)

  /// The server's `whenAst`.
  public init?(_ json: JSON) {
    switch json["type"]?.string {
    case "identifier":
      guard let name = json["name"]?.string else { return nil }
      self = .identifier(name)
    case "not":
      guard let node = json["node"].flatMap(WhenNode.init) else { return nil }
      self = .not(node)
    case "and", "or":
      guard let left = json["left"].flatMap(WhenNode.init), let right = json["right"].flatMap(WhenNode.init) else { return nil }
      self = json["type"]?.string == "and" ? .and(left, right) : .or(left, right)
    default: return nil
    }
  }

  /// `evaluateWhenNode`: unknown identifiers are false.
  public func evaluate(_ context: (String) -> Bool) -> Bool {
    switch self {
    case .identifier("true"): return true
    case .identifier("false"): return false
    case .identifier(let name): return context(name)
    case .not(let node): return !node.evaluate(context)
    case .and(let left, let right): return left.evaluate(context) && right.evaluate(context)
    case .or(let left, let right): return left.evaluate(context) || right.evaluate(context)
    }
  }

  /// `parseKeybindingWhenExpression`.
  public init?(parsing expression: String) {
    guard let tokens = Self.tokenize(expression), !tokens.isEmpty else { return nil }
    var parser = Parser(tokens: tokens)
    guard let node = parser.or(depth: 0), parser.index == tokens.count else { return nil }
    self = node
  }

  static let maxDepth = 64

  enum Token: Equatable { case identifier(String), not, and, or, open, close }

  static func tokenize(_ expression: String) -> [Token]? {
    var tokens: [Token] = []
    let scalars = Array(expression.unicodeScalars)
    var index = 0
    func isStart(_ s: Unicode.Scalar) -> Bool { s.isASCII && (CharacterSet.letters.contains(s) || s == "_") }
    func isPart(_ s: Unicode.Scalar) -> Bool {
      s.isASCII && (CharacterSet.alphanumerics.contains(s) || s == "_" || s == "." || s == "-")
    }
    while index < scalars.count {
      let current = scalars[index]
      let next = index + 1 < scalars.count ? scalars[index + 1] : nil
      if current.properties.isWhitespace {
        index += 1
      } else if current == "&", next == "&" {
        tokens.append(.and)
        index += 2
      } else if current == "|", next == "|" {
        tokens.append(.or)
        index += 2
      } else if current == "!" {
        tokens.append(.not)
        index += 1
      } else if current == "(" {
        tokens.append(.open)
        index += 1
      } else if current == ")" {
        tokens.append(.close)
        index += 1
      } else if isStart(current) {
        var end = index + 1
        while end < scalars.count, isPart(scalars[end]) { end += 1 }
        var name = String.UnicodeScalarView()
        name.append(contentsOf: scalars[index..<end])
        tokens.append(.identifier(String(name)))
        index = end
      } else {
        return nil
      }
    }
    return tokens
  }

  struct Parser {
    let tokens: [Token]
    var index = 0

    mutating func primary(depth: Int) -> WhenNode? {
      guard depth <= WhenNode.maxDepth, index < tokens.count else { return nil }
      switch tokens[index] {
      case .identifier(let name):
        index += 1
        return .identifier(name)
      case .open:
        index += 1
        guard let node = or(depth: depth + 1), index < tokens.count, tokens[index] == .close else { return nil }
        index += 1
        return node
      default: return nil
      }
    }

    mutating func unary(depth: Int) -> WhenNode? {
      var nots = 0
      while index < tokens.count, tokens[index] == .not {
        index += 1
        nots += 1
        if nots > WhenNode.maxDepth { return nil }
      }
      guard var node = primary(depth: depth) else { return nil }
      for _ in 0..<nots { node = .not(node) }
      return node
    }

    mutating func and(depth: Int) -> WhenNode? {
      guard var left = unary(depth: depth) else { return nil }
      while index < tokens.count, tokens[index] == .and {
        index += 1
        guard let right = unary(depth: depth) else { return nil }
        left = .and(left, right)
      }
      return left
    }

    mutating func or(depth: Int) -> WhenNode? {
      guard var left = and(depth: depth) else { return nil }
      while index < tokens.count, tokens[index] == .or {
        index += 1
        guard let right = and(depth: depth) else { return nil }
        left = .or(left, right)
      }
      return left
    }
  }
}

public struct KeybindingRule: Equatable, Sendable {
  public var command: String
  public var shortcut: KeyShortcut
  public var when: WhenNode?

  public init(command: String, shortcut: KeyShortcut, when: WhenNode? = nil) {
    self.command = command
    self.shortcut = shortcut
    self.when = when
  }

  /// `compileResolvedKeybindingRule`: nil when the key or `when` does not parse.
  public init?(key: String, command: String, when: String? = nil) {
    guard let shortcut = KeyShortcut(parsing: key) else { return nil }
    var node: WhenNode?
    if let when {
      guard let parsed = WhenNode(parsing: when) else { return nil }
      node = parsed
    }
    self.init(command: command, shortcut: shortcut, when: node)
  }

  /// A resolved rule from the server's `config.keybindings`.
  public init?(resolved json: JSON) {
    guard let command = json["command"]?.string, let shortcut = json["shortcut"].flatMap(KeyShortcut.init) else { return nil }
    var when: WhenNode?
    if let ast = json["whenAst"], !ast.isNull {
      guard let node = WhenNode(ast) else { return nil }
      when = node
    }
    self.init(command: command, shortcut: shortcut, when: when)
  }
}

/// A key press as the web sees it: `KeyboardEvent.key` and `.code`, plus modifiers.
public struct KeyStroke: Sendable {
  public var key: String
  public var code: String
  public var meta: Bool
  public var ctrl: Bool
  public var shift: Bool
  public var alt: Bool

  public init(key: String, code: String, meta: Bool, ctrl: Bool, shift: Bool, alt: Bool) {
    self.key = key
    self.code = code
    self.meta = meta
    self.ctrl = ctrl
    self.shift = shift
    self.alt = alt
  }

  /// `shortcutKeyFromEvent`'s physical keys (`EVENT_CODE_SHORTCUT_KEYS`).
  static func physicalKey(_ code: String) -> String? {
    switch code {
    case "Backquote": return "`"
    case "Backslash": return "\\"
    case "BracketLeft": return "["
    case "BracketRight": return "]"
    case "Comma": return ","
    case "Equal": return "="
    case "Minus": return "-"
    case "Period": return "."
    case "Quote": return "'"
    case "Semicolon": return ";"
    case "Slash": return "/"
    default:
      guard code.count == 6, code.hasPrefix("Digit"), let digit = code.last, digit.isASCII, digit.isNumber else { return nil }
      return String(digit)
    }
  }

  private static func isLowerLetter(_ key: String) -> Bool {
    key.utf8.count == 1 && (key.utf8.first.map { $0 >= 0x61 && $0 <= 0x7A } ?? false)
  }

  /// `resolveEventKeys(event).has(key)`, without building the set.
  public func produces(_ shortcutKey: String) -> Bool {
    var layout = key.lowercased()
    if layout == "esc" { layout = "escape" }
    if layout == shortcutKey { return true }
    let letter = Self.isLowerLetter(layout)
    if !letter, code.count == 4, code.hasPrefix("Key"), let last = code.last, last.isASCII, last.isUppercase,
      shortcutKey.count == 1, shortcutKey == last.lowercased()
    {
      return true
    }
    // shortcutKeyFromEvent: letters keep the layout key, others prefer the physical key.
    return !letter && Self.physicalKey(code) == shortcutKey
  }

  /// `matchesKeybindingShortcut` on macOS.
  public func matches(_ shortcut: KeyShortcut) -> Bool {
    meta == shortcut.needsMeta && ctrl == shortcut.ctrl && shift == shortcut.shift && alt == shortcut.alt
      && produces(shortcut.key)
  }
}

public enum Keybindings {
  public static let maxCount = 256

  /// `DEFAULT_KEYBINDINGS`, in order.
  public static let defaultSource: [(key: String, command: String, when: String?)] = {
    var rules: [(String, String, String?)] = [
      ("mod+b", "sidebar.toggle", nil),
      ("mod+[", "navigation.back", "!terminalFocus"),
      ("mod+]", "navigation.forward", "!terminalFocus"),
      ("mod+j", "terminal.toggle", nil),
      ("mod+alt+b", "rightPanel.toggle", nil),
      ("mod+shift+b", "threadPanel.toggle", "!terminalFocus"),
      ("mod+t", "rightPanel.new", "rightPanelOpen && !terminalFocus"),
      ("mod+d", "terminal.split", "terminalFocus"),
      ("mod+shift+d", "terminal.splitVertical", "terminalFocus"),
      ("mod+n", "terminal.new", "terminalFocus"),
      ("mod+w", "terminal.close", "terminalFocus"),
      ("mod+w", "rightPanel.close", "!terminalFocus"),
      ("mod+shift+t", "view.reopenClosed", nil),
      ("mod+d", "diff.toggle", "!terminalFocus"),
      ("mod+shift+j", "preview.toggle", nil),
      ("mod+r", "preview.refresh", "previewFocus"),
      ("mod+l", "preview.focusUrl", "previewFocus"),
      ("mod+=", "preview.zoomIn", "previewFocus"),
      ("mod++", "preview.zoomIn", "previewFocus"),
      ("mod+-", "preview.zoomOut", "previewFocus"),
      ("mod+0", "preview.resetZoom", "previewFocus"),
      ("mod+k", "commandPalette.toggle", "!terminalFocus"),
      ("mod+p", "filePicker.toggle", "!terminalFocus"),
      ("mod+shift+f", "projectSearch.toggle", "!terminalFocus"),
      ("mod+u", "usage.open", "!terminalFocus"),
      ("mod+alt+a", "theme.select", "!terminalFocus"),
      ("mod+alt+shift+a", "appearance.cycle", "!terminalFocus"),
      ("mod+alt+shift+t", "themeEditor.toggle", nil),
      ("mod+s", "composer.stash", "!terminalFocus"),
      ("ctrl+r", "composer.searchPromptHistory", "composerFocus"),
      ("mod+shift+enter", "thread.steerQueuedMessage", "!terminalFocus"),
      ("alt+arrowup", "thread.editQueuedMessage", "composerFocus"),
      ("mod+enter", "composer.sendAlternate", "composerFocus && turnRunning"),
      ("mod+enter", "composer.sendBackground", "composerFocus && draftThreadRoute"),
      ("mod+alt+enter", "composer.sendBackground", "composerFocus && draftThreadRoute"),
      ("mod+alt+enter", "composer.sendAndNewThread", "composerFocus && !draftThreadRoute"),
      ("mod+n", "chat.new", "!terminalFocus"),
      ("mod+shift+o", "chat.new", "!terminalFocus"),
      ("mod+shift+n", "chat.newLocal", "!terminalFocus"),
      ("mod+alt+n", "chat.newWithoutProject", "!terminalFocus"),
      ("mod+f", "chat.find", "!terminalFocus && !previewFocus"),
      ("mod+shift+m", "modelPicker.toggle", "!terminalFocus"),
      ("mod+shift+h", "composer.host", "!terminalFocus"),
      ("mod+shift+e", "composer.effort", "!terminalFocus"),
      ("mod+shift+a", "composer.mode", "!terminalFocus"),
      ("mod+shift+x", "composer.workspace", "!terminalFocus"),
      ("mod+shift+g", "composer.branch", "!terminalFocus"),
      ("mod+shift+l", "composer.previousWorktree", "!terminalFocus"),
      ("mod+shift+k", "pullRequest.copyNumber", "!terminalFocus"),
      ("mod+shift+arrowup", "modelPicker.previousProvider", "modelPickerOpen"),
      ("mod+shift+arrowdown", "modelPicker.nextProvider", "modelPickerOpen"),
      ("mod+o", "editor.openFavorite", nil),
      ("mod+shift+[", "thread.previous", nil),
      ("mod+shift+]", "thread.next", nil),
      ("mod+shift+c", "thread.copyReference", "!terminalFocus"),
      ("mod+shift+s", "thread.settle", "!terminalFocus"),
      ("mod+shift+p", "thread.pin", "!terminalFocus"),
      ("mod+z", "thread.undo", "!terminalFocus && !editableFocus"),
    ]
    rules += (1...9).map { ("mod+\($0)", "thread.jump.\($0)", "!modelPickerOpen && isDesktop") }
    rules += (1...9).map { ("mod+\($0)", "modelPicker.jump.\($0)", "modelPickerOpen && isDesktop") }
    rules += [
      ("c", "usage.cost", "usagePageOpen"),
      ("t", "usage.tokens", "usagePageOpen"),
      ("l", "usage.limits", "usagePageOpen"),
      ("mod+shift+1", "usage.period.day", "usagePageOpen"),
      ("mod+shift+2", "usage.period.week", "usagePageOpen"),
      ("mod+shift+3", "usage.period.month", "usagePageOpen"),
      ("mod+shift+4", "usage.period.quarter", "usagePageOpen"),
    ]
    return rules.map { (key: $0.0, command: $0.1, when: $0.2) }
  }()

  public static let defaults: [KeybindingRule] = compile(defaultSource)

  /// `compileResolvedKeybindingsConfig`: drops rules that do not parse, keeps the last 256.
  public static func compile(_ rules: [(key: String, command: String, when: String?)]) -> [KeybindingRule] {
    Array(rules.compactMap { KeybindingRule(key: $0.key, command: $0.command, when: $0.when) }.suffix(maxCount))
  }

  /// `mergeWithDefaultKeybindings`: a command the user bound drops all its defaults.
  public static func merge(_ custom: [KeybindingRule]) -> [KeybindingRule] {
    guard !custom.isEmpty else { return defaults }
    let overridden = Set(custom.map(\.command))
    return Array((defaults.filter { !overridden.contains($0.command) } + custom).suffix(maxCount))
  }

  /// The context identifiers a `when` clause can name, beyond `true` / `false`.
  public typealias Context = (String) -> Bool

  /// `shortcutForContext`: an unmodified Mod+Enter alternate send gains Shift
  /// when the send setting already needs a modifier.
  static func shortcut(for rule: KeybindingRule, _ context: Context) -> KeyShortcut {
    let shortcut = rule.shortcut
    if rule.command == "composer.sendAlternate", shortcut.key == "enter", shortcut.mod, !shortcut.meta, !shortcut.ctrl,
      !shortcut.alt, !shortcut.shift, context("composerRequiresModifier")
    {
      var shifted = shortcut
      shifted.shift = true
      return shifted
    }
    return shortcut
  }

  /// `resolveShortcutCommand`: the last rule whose key and `when` match wins.
  public static func resolve(_ press: KeyStroke, in rules: [KeybindingRule], context: Context) -> String? {
    for rule in rules.reversed() {
      // Key first: it is cheaper than the clause and both must hold.
      guard press.produces(rule.shortcut.key) else { continue }
      if let when = rule.when, !when.evaluate(context) { continue }
      if press.matches(shortcut(for: rule, context)) { return rule.command }
    }
    return nil
  }

  /// `effectiveShortcutsForCommand(...)[0]`: the binding a label shows, skipping
  /// shortcuts a later rule claims in this context.
  public static func shortcut(for command: String, in rules: [KeybindingRule], context: Context) -> KeyShortcut? {
    var claimed = Set<KeyShortcut>()
    for rule in rules.reversed() {
      if let when = rule.when, !when.evaluate(context) { continue }
      let shortcut = shortcut(for: rule, context)
      guard claimed.insert(shortcut.conflictKey).inserted else { continue }
      if rule.command == command { return shortcut }
    }
    return nil
  }
}
