import AppKit
import SwiftUI
import T3Core

/// The one key-down path for keybinding commands, like the web's window
/// `keydown` listeners: resolve the press against the current rules and the
/// focus context, then run the handler the view under that window registered.
/// A press with no command, or whose handler declines, goes on to AppKit.
@MainActor final class Shortcuts {
  static let shared = Shortcuts()
  private weak var state: AppState?
  private var monitor: Any?
  /// Settings → Keybindings takes the next press as a new binding.
  var recording = false
  /// The window of the command being run, for handlers that click or chain.
  private weak var window: NSWindow?
  fileprivate var scopes: [HandlerView] = []
  fileprivate var anchors: [AnchorView] = []

  func install(_ state: AppState) {
    self.state = state
    guard monitor == nil else { return }
    monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
      self?.handle(event) == true ? nil : event
    }
  }

  var rules: [KeybindingRule] { state?.current?.rules ?? Keybindings.defaults }

  private func handle(_ event: NSEvent) -> Bool {
    guard !recording, let window = event.window, let press = KeyStroke(event) else { return false }
    var focus: FocusContext?
    let command = Keybindings.resolve(press, in: rules) { name in
      if focus == nil { focus = FocusContext(window: window, state: self.state) }
      return focus![name]
    }
    guard let command, let handler = handler(command, in: window) else { return false }
    Debug.trace("shortcut \(command)")
    // Held keys do not repeat commands, as on the web.
    if event.isARepeat { return true }
    self.window = window
    return handler()
  }

  /// The latest-mounted handler for `command` in `window`.
  private func handler(_ command: String, in window: NSWindow?) -> (() -> Bool)? {
    for scope in scopes.reversed() where scope.window === window {
      if let handler = scope.handlers[command] { return handler }
      // A modal scope (the command palette) hides the window behind it, like the web's `inert`.
      if scope.modal { return nil }
    }
    return nil
  }

  /// A menu item's action. Key presses never reach here: the monitor owns them,
  /// and a press it let through must not run the command its `when` ruled out.
  func menu(_ command: String) {
    guard NSApp.currentEvent?.type != .keyDown, let window = NSApp.mainWindow else { return }
    self.window = window
    _ = handler(command, in: window)?()
  }

  /// Runs `command` in the window the running command came from (one handler invoking another).
  @discardableResult func run(_ command: String, in window: NSWindow? = nil) -> Bool {
    handler(command, in: window ?? self.window)?() ?? false
  }

  /// The binding a menu shows: what the command's rules give outside any focus.
  func menuShortcut(_ command: String) -> KeyboardShortcut? {
    Keybindings.shortcut(for: command, in: rules) { $0 == "isDesktop" }?.keyboardShortcut
  }

  /// `shortcutLabelForCommand` with the named context identifiers on, for tooltips.
  func label(_ command: String, when focus: [String] = []) -> String? {
    Keybindings.shortcut(for: command, in: rules) { $0 == "isDesktop" || focus.contains($0) }?.label
  }

  func anchor(_ name: String, in window: NSWindow) -> NSView? {
    anchors.last { $0.name == name && $0.window === window }
  }

  /// Clicks a control tagged with `.shortcutAnchor(name)`, like the web's
  /// `data-composer-shortcut` buttons; SwiftUI opens a menu after the mouse-up.
  func click(_ name: String) -> Bool {
    guard let window, let view = anchor(name, in: window) else { return false }
    let frame = view.convert(view.bounds, to: nil)
    let point = CGPoint(x: frame.midX, y: frame.midY)
    for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
      guard let event = NSEvent.mouseEvent(
        with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
        windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
      else { return false }
      window.sendEvent(event)
    }
    return true
  }
}

/// The `when` identifiers, read from the window at the moment of the press.
@MainActor private struct FocusContext {
  let window: NSWindow
  let responder: NSResponder?
  let state: AppState?

  init(window: NSWindow, state: AppState?) {
    self.window = window
    responder = window.firstResponder
    self.state = state
  }

  subscript(name: String) -> Bool {
    switch name {
    case "terminalFocus": return responder is T3TerminalView
    case "terminalOpen": return Shortcuts.shared.anchor("terminal", in: window) != nil
    case "previewFocus": return inside("preview")
    case "previewOpen", "rightPanelOpen": return Shortcuts.shared.anchor("preview", in: window) != nil
    case "editableFocus": return editable
    case "composerFocus": return editable && inside("composer")
    case "usagePageOpen": return Shortcuts.shared.anchor("usage", in: window) != nil
    case "turnRunning": return state?.current?.thread?.running == true
    case "draftThreadRoute": return state?.current.map { $0.thread == nil && $0.draftProjectId != nil } == true
    case "isDesktop": return true
    // modelPickerOpen: the model menu is an NSMenu, which takes every key while open.
    default: return false
    }
  }

  private var editable: Bool { (responder as? NSTextView)?.isEditable == true }

  private func inside(_ anchor: String) -> Bool {
    guard let view = responder as? NSView, let region = Shortcuts.shared.anchor(anchor, in: window) else { return false }
    let frame = view.convert(view.bounds, to: nil)
    return region.convert(region.bounds, to: nil).contains(CGPoint(x: frame.midX, y: frame.midY))
  }
}

extension View {
  /// Commands this view runs while it is on screen. A handler returning false
  /// lets the key through, like a web handler that does not prevent default.
  func shortcutHandlers(_ handlers: [String: () -> Bool], modal: Bool = false) -> some View {
    background(ShortcutHandlers(handlers: handlers, modal: modal))
  }

  /// Names this view for focus checks (`preview`, `composer`, …) or for
  /// `Shortcuts.click`.
  func shortcutAnchor(_ name: String) -> some View { background(ShortcutAnchor(name: name)) }

  /// A menu item's displayed binding.
  func menuShortcut(_ command: String) -> some View { keyboardShortcut(Shortcuts.shared.menuShortcut(command)) }
}

private final class HandlerView: NSView {
  var handlers: [String: () -> Bool] = [:]
  var modal = false
}

private struct ShortcutHandlers: NSViewRepresentable {
  let handlers: [String: () -> Bool]
  let modal: Bool

  func makeNSView(context: Context) -> HandlerView {
    let view = HandlerView()
    Shortcuts.shared.scopes.append(view)
    return view
  }

  func updateNSView(_ view: HandlerView, context: Context) {
    view.handlers = handlers
    view.modal = modal
  }

  static func dismantleNSView(_ view: HandlerView, coordinator: ()) {
    Shortcuts.shared.scopes.removeAll { $0 === view }
  }
}

private final class AnchorView: NSView {
  var name = ""
  override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private struct ShortcutAnchor: NSViewRepresentable {
  let name: String

  func makeNSView(context: Context) -> AnchorView {
    let view = AnchorView()
    view.name = name
    Shortcuts.shared.anchors.append(view)
    return view
  }

  func updateNSView(_ view: AnchorView, context: Context) { view.name = name }

  static func dismantleNSView(_ view: AnchorView, coordinator: ()) {
    Shortcuts.shared.anchors.removeAll { $0 === view }
  }
}

extension KeyStroke {
  /// `KeyboardEvent.key` / `.code` for a macOS key event. Layout keys come
  /// from `charactersIgnoringModifiers`; physical codes from the ANSI key codes.
  init?(_ event: NSEvent) {
    let key: String
    if let named = Self.namedKeys[event.keyCode] {
      key = named
    } else if let characters = event.charactersIgnoringModifiers, !characters.isEmpty {
      key = characters
    } else {
      return nil
    }
    let flags = event.modifierFlags
    self.init(
      key: key, code: Self.codes[event.keyCode] ?? "", meta: flags.contains(.command), ctrl: flags.contains(.control),
      shift: flags.contains(.shift), alt: flags.contains(.option))
  }

  static let namedKeys: [UInt16: String] = [
    36: "Enter", 76: "Enter", 48: "Tab", 49: " ", 51: "Backspace", 53: "Escape", 117: "Delete",
    115: "Home", 119: "End", 116: "PageUp", 121: "PageDown",
    123: "ArrowLeft", 124: "ArrowRight", 125: "ArrowDown", 126: "ArrowUp",
    122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6", 98: "F7", 100: "F8", 101: "F9", 109: "F10",
    103: "F11", 111: "F12",
  ]

  /// ANSI virtual key codes to `KeyboardEvent.code`.
  static let codes: [UInt16: String] = {
    var codes: [UInt16: String] = [
      18: "Digit1", 19: "Digit2", 20: "Digit3", 21: "Digit4", 23: "Digit5", 22: "Digit6", 26: "Digit7", 28: "Digit8",
      25: "Digit9", 29: "Digit0", 24: "Equal", 27: "Minus", 30: "BracketRight", 33: "BracketLeft", 39: "Quote",
      41: "Semicolon", 42: "Backslash", 43: "Comma", 44: "Slash", 47: "Period", 50: "Backquote", 49: "Space",
    ]
    let letters: [(Character, UInt16)] = [
      ("A", 0), ("S", 1), ("D", 2), ("F", 3), ("H", 4), ("G", 5), ("Z", 6), ("X", 7), ("C", 8), ("V", 9), ("B", 11),
      ("Q", 12), ("W", 13), ("E", 14), ("R", 15), ("Y", 16), ("T", 17), ("O", 31), ("U", 32), ("I", 34), ("P", 35),
      ("L", 37), ("J", 38), ("K", 40), ("N", 45), ("M", 46),
    ]
    for (letter, code) in letters { codes[code] = "Key\(letter)" }
    for (code, name) in namedKeys where name.count > 1 { codes[code] = name == "Enter" && code == 76 ? "NumpadEnter" : name }
    return codes
  }()
}

extension KeyShortcut {
  var keyboardShortcut: KeyboardShortcut? {
    let equivalent: KeyEquivalent
    switch key {
    case "enter": equivalent = .return
    case "escape": equivalent = .escape
    case "tab": equivalent = .tab
    case " ": equivalent = .space
    case "backspace": equivalent = .delete
    case "arrowup": equivalent = .upArrow
    case "arrowdown": equivalent = .downArrow
    case "arrowleft": equivalent = .leftArrow
    case "arrowright": equivalent = .rightArrow
    default:
      guard key.count == 1, let character = key.first else { return nil }
      equivalent = KeyEquivalent(character)
    }
    var modifiers: EventModifiers = []
    if needsMeta { modifiers.insert(.command) }
    if ctrl { modifiers.insert(.control) }
    if alt { modifiers.insert(.option) }
    if shift { modifiers.insert(.shift) }
    return KeyboardShortcut(equivalent, modifiers: modifiers)
  }
}
