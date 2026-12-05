import AppKit
import T3Core

/// Env-gated hooks for scripted verification and measurement runs.
enum Debug {
  static let environment = ProcessInfo.processInfo.environment
  static let tracing = environment["T3_TRACE"] != nil

  static func trace(_ message: @autoclosure () -> String) {
    guard tracing else { return }
    FileHandle.standardError.write(Data("[t3] \(message())\n".utf8))
  }

  /// `T3_HIDE_AFTER=N` hides the app after N seconds, to measure background cost.
  @MainActor static func scheduleHide() {
    guard let delay = Double(environment["T3_HIDE_AFTER"] ?? "") else { return }
    DispatchQueue.main.asyncAfter(deadline: .now() + delay) { NSApplication.shared.hide(nil) }
    if let show = Double(environment["T3_SHOW_AFTER"] ?? "") {
      DispatchQueue.main.asyncAfter(deadline: .now() + show) { NSApplication.shared.unhide(nil) }
    }
  }

  /// `T3_SCROLL_UP_AFTER` / `T3_SCROLL_DOWN_AFTER` (seconds, the second after
  /// the first) send mouse-wheel events over the transcript, as a reader would.
  /// `T3_SCROLL_PHASED=1` sends trackpad-style phased events instead.
  @MainActor private static var frameCosts: [Double] = []

  @MainActor static func scriptedScroll() async {
    for (key, delta) in [("T3_SCROLL_UP_AFTER", 120), ("T3_SCROLL_DOWN_AFTER", -400)] {
      guard let delay = Double(environment[key] ?? "") else { return }
      try? await Task.sleep(for: .seconds(delay))
      guard let window = NSApplication.shared.windows.first(where: \.isVisible), let view = window.contentView else { return }
      let point = CGPoint(x: view.bounds.width * 0.55, y: view.bounds.height * 0.5)
      let phased = environment["T3_SCROLL_PHASED"] != nil
      // `T3_SCROLL_STEPS` / `T3_SCROLL_DELTA` make a longer, finer scroll for profiling.
      let steps = Int(environment["T3_SCROLL_STEPS"] ?? "") ?? 12
      let delta = Int(environment["T3_SCROLL_DELTA"] ?? "").map { delta < 0 ? -$0 : $0 } ?? delta
      for step in 0..<steps {
        guard let event = CGEvent(
          scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: Int32(delta), wheel2: 0, wheel3: 0)
        else { continue }
        event.location = window.convertPoint(toScreen: point).flippedForCG
        if phased {
          let phase = step == 0 ? CGScrollPhase.began : step == steps - 1 ? .ended : .changed
          event.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(phase.rawValue))
        }
        if let ns = NSEvent(cgEvent: event), let target = scrollView(in: view, at: point) {
          let start = CACurrentMediaTime()
          target.scrollWheel(with: ns)
          CATransaction.flush()
          frameCosts.append((CACurrentMediaTime() - start) * 1000)
        }
        try? await Task.sleep(for: .milliseconds(8))
      }
      let sorted = frameCosts.sorted()
      if !sorted.isEmpty {
        trace(String(format: "scripted scroll %@ frames %d median %.2fms p90 %.2fms max %.2fms", key, sorted.count,
          sorted[sorted.count / 2], sorted[sorted.count * 9 / 10], sorted.last!))
      }
      frameCosts = []
      trace("scripted scroll \(key) active \(NSApplication.shared.isActive) key \(window.isKeyWindow)")
    }
  }

  /// `T3_VIEW_CENSUS_AFTER=N` logs the window's AppKit view classes by count.
  @MainActor static func scheduleViewCensus() {
    guard let delay = Double(environment["T3_VIEW_CENSUS_AFTER"] ?? "") else { return }
    DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
      var counts: [String: Int] = [:]
      var queue = NSApplication.shared.windows.compactMap(\.contentView?.superview)
      while !queue.isEmpty {
        let view = queue.removeFirst()
        counts[String(describing: type(of: view)), default: 0] += 1
        queue += view.subviews
      }
      for (name, count) in counts.sorted(by: { $0.value > $1.value }).prefix(25) { trace("census \(count) \(name)") }
      // The split view's columns and the first levels under each, with frames.
      func dump(_ view: NSView, _ depth: Int) {
        trace("frame \(String(repeating: "  ", count: depth))\(type(of: view)) \(view.frame) bounds \(view.bounds.origin)")
        if depth < 4 { view.subviews.forEach { dump($0, depth + 1) } }
      }
      var splits = NSApplication.shared.windows.compactMap(\.contentView)
      while let view = splits.first {
        splits.removeFirst()
        if let split = view as? NSSplitView { split.arrangedSubviews.forEach { dump($0, 0) }; break }
        splits += view.subviews
      }
    }
  }

  /// `T3_WINDOW_SIZE=1100x800` sizes the main window at launch, for layout checks.
  @MainActor static func applyWindowSize() {
    guard let size = environment["T3_WINDOW_SIZE"]?.split(separator: "x").compactMap({ Double($0) }), size.count == 2 else { return }
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
      guard let window = NSApplication.shared.windows.first(where: \.isVisible) else { return }
      window.setFrame(NSRect(origin: window.frame.origin, size: CGSize(width: size[0], height: size[1])), display: true)
    }
  }

  /// `T3_WHEEL_AFTER=N` queues five mouse-wheel notches (line deltas, scrolling
  /// up) over the transcript after N seconds, through the app's event queue.
  @MainActor static func scheduleWheel() {
    guard let delay = Double(environment["T3_WHEEL_AFTER"] ?? "") else { return }
    DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
      guard let window = NSApplication.shared.windows.first(where: \.isVisible), let view = window.contentView else { return }
      let point = window.convertPoint(toScreen: CGPoint(x: view.bounds.width * 0.55, y: view.bounds.height * 0.5))
      for _ in 0..<5 {
        guard let event = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: 3, wheel2: 0, wheel3: 0)
        else { continue }
        event.location = point.flippedForCG
        event.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(window.windowNumber))
        event.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(window.windowNumber))
        if let ns = NSEvent(cgEvent: event) { NSApplication.shared.postEvent(ns, atStart: false) }
      }
      trace("wheel notches queued")
    }
  }

  /// `T3_ZOOM_AFTER=N` sends the View menu's ⌘= after N seconds (`T3_ZOOM_KEY` picks another key, e.g. `-` or `0`).
  @MainActor static func scheduleZoom() {
    guard let delay = Double(environment["T3_ZOOM_AFTER"] ?? "") else { return }
    // `T3_ZOOM_COUNT` repeats the key half a second apart, like a user stepping.
    for step in 0..<(Int(environment["T3_ZOOM_COUNT"] ?? "") ?? 1) {
    DispatchQueue.main.asyncAfter(deadline: .now() + delay + Double(step) * (Double(environment["T3_ZOOM_GAP"] ?? "") ?? 0.5)) {
      let key = environment["T3_ZOOM_KEY"] ?? "="
      guard let event = NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
        windowNumber: NSApplication.shared.windows.first(where: \.isVisible)?.windowNumber ?? 0, context: nil,
        characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: 0)
      else { return }
      if environment["T3_ZOOM_POST"] != nil {
        // Through the app's event queue, as a real key press travels.
        trace(String(format: "zoom key posted at %.3f", CACurrentMediaTime()))
        NSApplication.shared.postEvent(event, atStart: false)
        return
      }
      trace("zoom key \(key) handled \(NSApplication.shared.mainMenu?.performKeyEquivalent(with: event) == true) factor \(Zoom.shared.factor)")
    }
    }
  }

  /// `T3_INPUT="7:click:150,170;8:key:down;9:key:return"` sends clicks (content-view
  /// points from the top left) and keys (down, up, return, escape or a character)
  /// at the given seconds, through the window like real input.
  @MainActor static func scheduleInput() {
    for step in (environment["T3_INPUT"] ?? "").split(separator: ";") {
      let parts = step.split(separator: ":", maxSplits: 2).map(String.init)
      guard parts.count == 3, let delay = Double(parts[0]) else { continue }
      DispatchQueue.main.asyncAfter(deadline: .now() + delay) { send(kind: parts[1], value: parts[2]) }
    }
  }

  /// `T3_COMMAND_FILE=/path` polls the file, runs each line as a `T3_INPUT` step
  /// (`kind:value`, plus `wait:seconds`), then empties it, so a script can drive
  /// the running app step by step. Steps go through the main queue so a menu's
  /// tracking loop does not stall the reader.
  @MainActor private static weak var trackedMenu: NSMenu?

  @MainActor static func watchCommandFile() {
    guard let path = environment["T3_COMMAND_FILE"] else { return }
    NotificationCenter.default.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main) { note in
      let menu = note.object as? NSMenu
      nonisolated(unsafe) let tracked = menu
      MainActor.assumeIsolated { trackedMenu = tracked }
    }
    // A common-mode timer and run-loop blocks keep firing inside modal panels and
    // menu tracking, where the main dispatch queue (and so a MainActor task) stalls.
    let timer = Timer(timeInterval: 0.15, repeats: true) { _ in
      MainActor.assumeIsolated {
        if pendingSteps.isEmpty {
          guard let text = try? String(contentsOfFile: path, encoding: .utf8), !text.isEmpty else { return }
          try? "".write(toFile: path + ".busy", atomically: false, encoding: .utf8)
          try? "".write(toFile: path, atomically: false, encoding: .utf8)
          pendingSteps = text.split(separator: "\n").map(String.init)
        }
        guard Date() >= stepsResumeAt, !pendingSteps.isEmpty else { return }
        let parts = pendingSteps.removeFirst().split(separator: ":", maxSplits: 1).map(String.init)
        if pendingSteps.isEmpty { try? FileManager.default.removeItem(atPath: path + ".busy") }
        guard parts.count == 2 else { return }
        if parts[0] == "wait", let seconds = Double(parts[1]) {
          stepsResumeAt = Date().addingTimeInterval(seconds)
        } else {
          RunLoop.main.perform(inModes: [.common]) { MainActor.assumeIsolated { send(kind: parts[0], value: parts[1]) } }
        }
      }
    }
    RunLoop.main.add(timer, forMode: .common)
  }

  @MainActor private static var panelURL: URL?

  /// Swaps `NSSavePanel.URL` / `NSOpenPanel.URLs` for the scripted path, once per run.
  @MainActor private static func overridePanelURL(_ url: URL) {
    let installed = panelURL != nil
    panelURL = url
    guard !installed else { return }
    if let method = class_getInstanceMethod(NSSavePanel.self, NSSelectorFromString("URL")) {
      let block: @convention(block) (AnyObject) -> NSURL? = { _ in (MainActor.assumeIsolated { panelURL }) as NSURL? }
      method_setImplementation(method, imp_implementationWithBlock(block))
    }
    if let method = class_getInstanceMethod(NSOpenPanel.self, NSSelectorFromString("URLs")) {
      let block: @convention(block) (AnyObject) -> NSArray = { _ in (MainActor.assumeIsolated { panelURL.map { [$0] } ?? [] }) as NSArray }
      method_setImplementation(method, imp_implementationWithBlock(block))
    }
  }

  @MainActor private static var pendingSteps: [String] = []
  @MainActor private static var stepsResumeAt = Date.distantPast

  /// Accessibility elements of `window` with a label, title or value, as
  /// `role | text | x,y,w,h` in content-view points from the top left.
  @MainActor private static func accessibilityElements(in window: NSWindow) -> [(text: String, role: String, frame: CGRect, element: NSObject)] {
    // SwiftUI builds its accessibility tree only once an assistive client asks for it.
    NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
    NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXManualAccessibility"))
    var found: [(String, String, CGRect, NSObject)] = []
    let height = window.contentView?.bounds.height ?? 0
    func walk(_ element: NSObject, _ depth: Int) {
      guard depth < 60, let item = element as? NSAccessibilityProtocol else { return }
      let text = [item.accessibilityLabel(), item.accessibilityTitle(), item.accessibilityValue() as? String]
        .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " / ")
      let screen = item.accessibilityFrame()
      let local = window.convertFromScreen(screen)
      let frame = CGRect(x: local.minX, y: height - local.maxY, width: local.width, height: local.height)
      if !text.isEmpty { found.append((text, item.accessibilityRole()?.rawValue ?? "", frame, element)) }
      var children = (item.accessibilityChildren() ?? []).compactMap { $0 as? NSObject }
      if children.isEmpty, let view = element as? NSView { children = view.subviews }
      for child in children { walk(child, depth + 1) }
    }
    if let root = window.contentView?.superview { walk(root, 0) } else { walk(window, 0) }
    return found
  }

  @MainActor private static func send(kind: String, value: String) {
    if kind == "app" {
      // `app:hide`, `app:unhide`, `app:miniaturize`, `app:deminiaturize`, `app:activate`; runs with no window visible.
      switch value {
      case "hide": NSApp.hide(nil)
      case "unhide": NSApp.unhide(nil)
      case "miniaturize": NSApp.windows.first(where: \.isVisible)?.miniaturize(nil)
      case "deminiaturize": NSApp.windows.first { $0.isMiniaturized }?.deminiaturize(nil)
      default: NSApp.activate()
      }
      trace("input app \(value)")
      return
    }
    // A modal alert or an attached sheet takes the input, as it would from a real user.
    let front = NSApplication.shared.keyWindow ?? NSApplication.shared.windows.first(where: \.isVisible)
    guard let window = NSApp.modalWindow ?? front?.attachedSheet ?? front, let view = window.contentView else { return }
    if kind == "type" {
      // Inserts text into the first responder, as typing would (`\n` stays literal).
      (window.firstResponder as? NSTextInputClient)?.insertText(value, replacementRange: NSRange(location: NSNotFound, length: 0))
    } else if kind == "ax" {
      // `ax:/tmp/out.txt` (or `ax:/tmp/out.txt|filter`) writes the accessibility elements.
      let pieces = value.split(separator: "|", maxSplits: 1).map(String.init)
      let lines = accessibilityElements(in: window)
        .filter { pieces.count < 2 || $0.text.localizedCaseInsensitiveContains(pieces[1]) }
        .map { "\($0.role) | \($0.text.replacingOccurrences(of: "\n", with: " ").prefix(120)) | \(Int($0.frame.midX)),\(Int($0.frame.midY)) \(Int($0.frame.width))x\(Int($0.frame.height))" }
      try? lines.joined(separator: "\n").write(toFile: pieces[0], atomically: true, encoding: .utf8)
    } else if kind == "press" {
      // `press:Label` (or `press:Label#2` for the second match): exact match first, then contains.
      let pieces = value.split(separator: "#").map(String.init)
      let index = pieces.count > 1 ? (Int(pieces[1]) ?? 1) - 1 : 0
      let all = accessibilityElements(in: window)
      let exact = all.filter { $0.text == pieces[0] }
      let matches = exact.isEmpty ? all.filter { $0.text.localizedCaseInsensitiveContains(pieces[0]) } : exact
      guard index < matches.count else { trace("press \(value): no match"); return }
      let pressed = (matches[index].element as? NSAccessibilityProtocol)?.accessibilityPerformPress() ?? false
      trace("press \(value) → \(matches[index].role) performed \(pressed)")
      if !pressed { send(kind: "click", value: "\(matches[index].frame.midX),\(matches[index].frame.midY)") }
    } else if kind == "menuitem" {
      // Picks an item in the menu being tracked (context or pop-up menu), searching submenus.
      func find(_ menu: NSMenu) -> (NSMenu, Int)? {
        for (index, item) in menu.items.enumerated() {
          if item.title == value || (item.title.localizedCaseInsensitiveContains(value) && !item.title.isEmpty) { return (menu, index) }
          if let sub = item.submenu, let hit = find(sub) { return hit }
        }
        return nil
      }
      guard let menu = trackedMenu else { trace("menuitem \(value): no menu"); return }
      trace("menu items: \(menu.items.map { $0.title + ($0.submenu.map { " [" + $0.items.map(\.title).joined(separator: ", ") + "]" } ?? "") })")
      guard let (owner, index) = find(menu) else { trace("menuitem \(value): no match"); menu.cancelTracking(); return }
      menu.cancelTracking()
      DispatchQueue.main.async { owner.performActionForItem(at: index) }
    } else if kind == "rclick" || kind == "dclick" {
      let xy = value.split(separator: ",").compactMap { Double($0) }
      guard xy.count == 2 else { return }
      let point = view.convert(CGPoint(x: xy[0], y: view.isFlipped ? xy[1] : view.bounds.height - xy[1]), to: nil)
      let types: [NSEvent.EventType] = kind == "rclick" ? [.rightMouseDown, .rightMouseUp] : [.leftMouseDown, .leftMouseUp, .leftMouseDown, .leftMouseUp]
      for (step, type) in types.enumerated() {
        if let event = NSEvent.mouseEvent(
          with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
          windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: step < 2 ? 1 : 2, pressure: 1)
        {
          // `postEvent` routes through the app's queue, the path a real press takes.
          if environment["T3_POST_CLICKS"] != nil { NSApp.postEvent(event, atStart: false) } else { window.sendEvent(event) }
        }
      }
    } else if kind == "resize" {
      let size = value.split(separator: "x").compactMap { Double($0) }
      guard size.count == 2 else { return }
      window.setFrame(NSRect(origin: window.frame.origin, size: CGSize(width: size[0], height: size[1])), display: true)
    } else if kind == "panel" {
      // `panel:/path` ends the modal open panel with OK and makes it report `/path`
      // (the panel's content is out of process, so its own controls ignore synthetic input).
      // `panel:cancel` ends it with Cancel.
      guard NSApp.windows.contains(where: { $0 is NSOpenPanel && $0.isVisible }) else { trace("panel: none open"); return }
      if value == "cancel" { NSApp.stopModal(withCode: .cancel); return }
      overridePanelURL(URL(fileURLWithPath: value))
      NSApp.stopModal(withCode: .OK)
    } else if kind == "hover" {
      // Like `move`, but through the window so tracking areas (SwiftUI `onHover`) see it.
      let xy = value.split(separator: ",").compactMap { Double($0) }
      guard xy.count == 2 else { return }
      let point = view.convert(CGPoint(x: xy[0], y: view.isFlipped ? xy[1] : view.bounds.height - xy[1]), to: nil)
      if let event = NSEvent.mouseEvent(
        with: .mouseMoved, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
        windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 0, pressure: 0)
      { window.sendEvent(event) }
    } else if kind == "cursor" {
      // Moves the real pointer over the window point: SwiftUI hover only follows the real cursor.
      let xy = value.split(separator: ",").compactMap { Double($0) }
      guard xy.count == 2 else { return }
      let local = view.convert(CGPoint(x: xy[0], y: view.isFlipped ? xy[1] : view.bounds.height - xy[1]), to: nil)
      let global = window.convertPoint(toScreen: local).flippedForCG
      CGWarpMouseCursorPosition(global)
      CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: global, mouseButton: .left)?.post(tap: .cghidEventTap)
    } else if kind == "move" {
      // Tracking areas only see the real cursor, so the view under the point gets the move directly.
      let xy = value.split(separator: ",").compactMap { Double($0) }
      guard xy.count == 2 else { return }
      let point = view.convert(CGPoint(x: xy[0], y: view.isFlipped ? xy[1] : view.bounds.height - xy[1]), to: nil)
      if let event = NSEvent.mouseEvent(
        with: .mouseMoved, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
        windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 0, pressure: 0),
        let target = view.hitTest(view.superview?.convert(point, from: nil) ?? point)
      {
        target.mouseMoved(with: event)
      }
    } else if kind == "menu" {
      // `menu:View` logs the menu's items with their key equivalents, as opening it shows them.
      let menu = NSApp.mainMenu?.items.first(where: { $0.title == value })?.submenu
      if let menu { menu.delegate?.menuNeedsUpdate?(menu) }
      for item in menu?.items ?? [] where !item.isSeparatorItem {
        let flags = item.keyEquivalentModifierMask
        let mods = (flags.contains(.control) ? "⌃" : "") + (flags.contains(.option) ? "⌥" : "") + (flags.contains(.shift) ? "⇧" : "") + (flags.contains(.command) ? "⌘" : "")
        trace("menu item \(item.title) \(item.keyEquivalent.isEmpty ? "" : mods + item.keyEquivalent.uppercased())")
      }
    } else if kind == "mainmenu" {
      // `mainmenu:File/Add Server…` runs a main-menu item as a click on it would.
      let path = value.split(separator: "/", maxSplits: 1).map(String.init)
      guard path.count == 2, let menu = NSApp.mainMenu?.items.first(where: { $0.title == path[0] })?.submenu,
        let index = menu.items.firstIndex(where: { $0.title == path[1] })
      else { trace("mainmenu \(value): no match"); return }
      menu.performActionForItem(at: index)
    } else if kind == "focus" {
      // `focus:terminal` or `focus:<anchor>`: the first terminal pane, or the
      // first text field inside a `shortcutAnchor` region (synthetic clicks do not move focus).
      let region = Shortcuts.shared.anchor(value, in: window).map { $0.convert($0.bounds, to: nil) }
      var queue = [view]
      while !queue.isEmpty {
        let next = queue.removeFirst()
        let frame = next.convert(next.bounds, to: nil)
        if value == "terminal" ? next is T3TerminalView : (next as? NSTextField)?.isEditable == true && region?.contains(frame) == true {
          window.makeFirstResponder(next)
          break
        }
        queue += next.subviews
      }
    } else if kind == "click" {
      let xy = value.split(separator: ",").compactMap { Double($0) }
      guard xy.count == 2 else { return }
      let point = view.convert(CGPoint(x: xy[0], y: view.isFlipped ? xy[1] : view.bounds.height - xy[1]), to: nil)
      for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
        if let event = NSEvent.mouseEvent(
          with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
          windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
        { window.sendEvent(event) }
      }
    } else {
      let keys: [String: (String, UInt16)] = [
        "down": (String(UnicodeScalar(NSDownArrowFunctionKey)!), 125), "up": (String(UnicodeScalar(NSUpArrowFunctionKey)!), 126),
        "return": ("\r", 36), "escape": ("\u{1b}", 53), "s": ("s", 1), "x": ("x", 7), "k": ("k", 40),
        "[": ("[", 33), "]": ("]", 30), "=": ("=", 24), "-": ("-", 27), "backspace": ("\u{7f}", 51),
        "tab": ("\t", 48), "space": (" ", 49), "left": (String(UnicodeScalar(NSLeftArrowFunctionKey)!), 123),
        "right": (String(UnicodeScalar(NSRightArrowFunctionKey)!), 124), "comma": (",", 43),
      ]
      // Modifier prefixes: `cmd+shift+b`, `alt+up`, `ctrl+r`.
      var modifiers: NSEvent.ModifierFlags = []
      var key = Substring(value)
      let prefixes: [(String, NSEvent.ModifierFlags)] = [("cmd+", .command), ("shift+", .shift), ("alt+", .option), ("ctrl+", .control)]
      while let (prefix, flag) = prefixes.first(where: { key.hasPrefix($0.0) && key.count > $0.0.count }) {
        modifiers.insert(flag)
        key = key.dropFirst(prefix.count)
      }
      let physical = KeyStroke.codes.first { $0.value == "Key\(key.uppercased())" || $0.value == "Digit\(key)" }?.key
      let (characters, code) = keys[String(key)] ?? (String(key), physical ?? 0)
      for type in [NSEvent.EventType.keyDown, .keyUp] {
        if let event = NSEvent.keyEvent(
          with: type, location: .zero, modifierFlags: (code >= 123 ? NSEvent.ModifierFlags([.function, .numericPad]) : []).union(modifiers),
          timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
          characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)
        { NSApplication.shared.sendEvent(event) }
      }
    }
    trace("input \(kind) \(value) → first responder \(String(describing: window.firstResponder.map { type(of: $0) }))")
  }

  /// The innermost scroll view under `point`, in `view`'s coordinates.
  @MainActor private static func scrollView(in view: NSView, at point: CGPoint) -> NSScrollView? {
    for sub in view.subviews.reversed() {
      let local = sub.convert(point, from: view)
      guard sub.bounds.contains(local), !sub.isHidden else { continue }
      if let inner = scrollView(in: sub, at: local) { return inner }
      if let scroll = sub as? NSScrollView { return scroll }
    }
    return nil
  }

  /// Logs window visibility so measurement runs can prove the window was on screen.
  @MainActor static func traceOcclusion() {
    guard tracing else { return }
    for (name, label) in [
      (NSApplication.didBecomeActiveNotification, "active"),
      (NSApplication.didResignActiveNotification, "inactive"),
    ] {
      NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in
        trace("app \(label)")
      }
    }
    NotificationCenter.default.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main) { note in
      trace("menu opened: \((note.object as? NSMenu)?.items.prefix(3).map(\.title) ?? [])")
    }
    NotificationCenter.default.addObserver(
      forName: NSWindow.didChangeOcclusionStateNotification, object: nil, queue: .main
    ) { note in
      let visible = (note.object as? NSWindow)?.occlusionState.contains(.visible) == true
      trace("window \(visible ? "visible" : "occluded")")
    }
  }

  /// Renders the key window into a PNG after `delay`, without screen-recording access.
  @MainActor static func scheduleSnapshot() {
    guard let path = environment["T3_SNAPSHOT_PATH"] else { return }
    // A comma list of delays writes one snapshot per delay, suffixed -1, -2, …
    let delays = (environment["T3_SNAPSHOT_DELAY"] ?? "6").split(separator: ",").compactMap { Double($0) }
    for (index, delay) in delays.enumerated() {
      let path = delays.count == 1 ? path : path.replacingOccurrences(of: ".png", with: "-\(index + 1).png")
      snapshot(to: path, after: delay)
    }
  }

  @MainActor private static func snapshot(to path: String, after delay: Double) {
    DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
      guard let view = NSApplication.shared.windows.first(where: \.isVisible)?.contentView?.superview,
        let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds)
      else { return }
      view.cacheDisplay(in: view.bounds, to: rep)
      try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
      trace("snapshot written to \(path)")
    }
  }
}

extension CGPoint {
  /// AppKit screen points (origin bottom-left) to CoreGraphics global ones (origin top-left).
  var flippedForCG: CGPoint { CGPoint(x: x, y: (NSScreen.screens.first?.frame.height ?? 0) - y) }
}

/// `T3_FRAME_METER=1` measures scroll smoothness as the reader sees it: a
/// display link samples the transcript's scroll offset every refresh, and each
/// scroll burst logs how many refreshes showed a new position versus a stale one.
@MainActor final class FrameMeter: NSObject {
  static let shared = FrameMeter()
  private var link: CADisplayLink?
  private var lastOffset: CGFloat?
  private var lastMove: CFTimeInterval = 0
  private var moved = 0
  private var stale = 0
  private var gaps: [Double] = []
  private var lastFrame: CFTimeInterval = 0
  private weak var scrollView: NSScrollView?
  private var lastSearch: CFTimeInterval = 0
  private weak var lastScroll: NSScrollView?

  func start() {
    guard Debug.environment["T3_FRAME_METER"] != nil, link == nil,
      let window = NSApplication.shared.windows.first(where: \.isVisible)
    else { return }
    link = window.displayLink(target: self, selector: #selector(tick(_:)))
    link?.add(to: .main, forMode: .common)
  }

  @objc private func tick(_ link: CADisplayLink) {
    let now = link.timestamp
    if lastFrame > 0 { gaps.append((now - lastFrame) * 1000) }
    lastFrame = now
    if scrollView?.window == nil || now - lastSearch > 1 {
      scrollView = Self.transcript()
      lastSearch = now
    }
    guard let scroll = scrollView else { return }
    let offset = scroll.contentView.bounds.origin.y
    defer { lastOffset = offset; lastScroll = scroll }
    if lastScroll !== scroll { return }
    guard let lastOffset else { return }
    if offset != lastOffset {
      moved += 1
      lastMove = now
    } else if now - lastMove < 0.05 {
      stale += 1
    } else if moved > 10 {
      let period = (link.targetTimestamp - link.timestamp) * 1000
      let late = gaps.filter { $0 > period * 1.5 }.count
      Debug.trace(String(format: "frame meter: %d moved, %d stale refreshes, %d late callbacks, period %.1fms", moved, stale, late, period))
      moved = 0; stale = 0; gaps = []
    } else {
      moved = 0; stale = 0; gaps = []
    }
  }

  /// The tallest vertical scroll view: the transcript.
  private static func transcript() -> NSScrollView? {
    guard let root = NSApplication.shared.windows.first(where: \.isVisible)?.contentView else { return nil }
    var best: NSScrollView?
    var queue = [root]
    while !queue.isEmpty {
      let view = queue.removeFirst()
      if let scroll = view as? NSScrollView, (scroll.documentView?.frame.height ?? 0) > (best?.documentView?.frame.height ?? 0) {
        best = scroll
      }
      queue += view.subviews
    }
    return best
  }
}
