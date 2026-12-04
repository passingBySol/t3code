import AppKit

/// apps/desktop/src/window/QuitHold.ts: ⌘Q quits only when held (default)
/// or pressed twice, so a stray ⌘Q does not end running agents' UI.
@MainActor
final class QuitShortcut {
  static let shared = QuitShortcut()
  static let modes = [("hold", "Hold ⌘Q"), ("double-click", "Press ⌘Q twice"), ("direct", "Quit at once")]
  static let holdDuration: TimeInterval = 1.2
  static let doublePressWindow: TimeInterval = 0.5

  static var mode: String {
    get { UserDefaults.standard.string(forKey: "quitConfirmationMode") ?? "hold" }
    set { UserDefaults.standard.set(newValue, forKey: "quitConfirmationMode") }
  }

  private var monitor: Any?
  private var holdStartedAt: Date?
  private var lastPressAt: Date?
  private var cancel: DispatchWorkItem?
  private var hint: NSPanel?

  func install() {
    guard monitor == nil else { return }
    monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
      guard let self,
        event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
        event.charactersIgnoringModifiers?.lowercased() == "q"
      else { return event }
      return self.handle(event) ? nil : event
    }
  }

  /// Returns true when the press was consumed.
  private func handle(_ event: NSEvent) -> Bool {
    let now = Date()
    switch Self.mode {
    case "direct":
      return false
    case "double-click":
      guard !event.isARepeat else { return true }
      if let last = lastPressAt, now.timeIntervalSince(last) <= Self.doublePressWindow {
        reset()
        NSApplication.shared.terminate(nil)
      } else {
        lastPressAt = now
        show("Press ⌘Q again to quit")
        scheduleCancel(after: Self.doublePressWindow)
      }
      return true
    default:
      // A held key proves itself by auto-repeat; macOS drops the Q key-up while ⌘ is down.
      if !event.isARepeat || holdStartedAt == nil {
        holdStartedAt = now
        show("Hold ⌘Q to quit")
        scheduleCancel(after: max(0.6, NSEvent.keyRepeatDelay + 0.15))
        return true
      }
      if now.timeIntervalSince(holdStartedAt!) >= Self.holdDuration {
        reset()
        NSApplication.shared.terminate(nil)
      } else {
        scheduleCancel(after: max(0.6, NSEvent.keyRepeatInterval * 2))
      }
      return true
    }
  }

  private func scheduleCancel(after delay: TimeInterval) {
    cancel?.cancel()
    let item = DispatchWorkItem { [weak self] in self?.reset() }
    cancel = item
    DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
  }

  private func reset() {
    cancel?.cancel()
    cancel = nil
    holdStartedAt = nil
    lastPressAt = nil
    hint?.orderOut(nil)
  }

  private func show(_ text: String) {
    let panel = hint ?? makePanel()
    hint = panel
    (panel.contentView?.subviews.first as? NSTextField)?.stringValue = text
    let anchor = NSApplication.shared.keyWindow?.frame ?? NSScreen.main?.visibleFrame ?? .zero
    panel.setFrameOrigin(NSPoint(x: anchor.midX - panel.frame.width / 2, y: anchor.midY - panel.frame.height / 2))
    panel.orderFrontRegardless()
  }

  private func makePanel() -> NSPanel {
    let panel = NSPanel(
      contentRect: NSRect(x: 0, y: 0, width: 220, height: 44), styleMask: [.borderless, .nonactivatingPanel],
      backing: .buffered, defer: true)
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.level = .floating
    panel.ignoresMouseEvents = true
    let background = NSVisualEffectView(frame: panel.contentRect(forFrameRect: panel.frame))
    background.material = .hudWindow
    background.state = .active
    background.wantsLayer = true
    background.layer?.cornerRadius = 10
    let label = NSTextField(labelWithString: "")
    label.font = .systemFont(ofSize: 13, weight: .medium)
    label.alignment = .center
    label.frame = background.bounds.insetBy(dx: 8, dy: 12)
    background.addSubview(label)
    panel.contentView = background
    return panel
  }
}
