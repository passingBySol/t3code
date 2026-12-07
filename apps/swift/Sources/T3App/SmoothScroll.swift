import AppKit
import WebKit

/// Mouse-wheel notches glide like Chromium's smooth scrolling instead of
/// jumping: each notch becomes a short ease-out run of precise pixel scroll
/// events. They carry no phase: a native NSScrollView with responsive
/// scrolling tracks a phased gesture from the window server and ignores
/// synthesized follow-ups. Trackpads and momentum already send precise deltas
/// and pass through.
@MainActor final class SmoothWheelScroller {
  static let shared = SmoothWheelScroller()
  /// Chromium's pixels per Cocoa line tick.
  private static let pixelsPerLine: CGFloat = 40

  private var monitor: Any?
  private var timer: Timer?
  private weak var target: NSScrollView?
  private var remaining: CGFloat = 0
  private var carry: CGFloat = 0

  func install() {
    guard monitor == nil else { return }
    monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
      guard let self else { return event }
      if self.redirectGesture(event) { return nil }
      guard !event.hasPreciseScrollingDeltas, event.phase.isEmpty, event.momentumPhase.isEmpty,
        event.scrollingDeltaY != 0, let scrollView = Self.scrollView(under: event)
      else { return event }
      self.glide(scrollView, by: event.scrollingDeltaY * Self.pixelsPerLine)
      return nil
    }
  }

  /// A trackpad gesture over a sideways-only scroller (a wide table) that
  /// starts vertical goes, momentum included, to the scroller around it;
  /// AppKit would keep it on the table, which can only rubber-band.
  private weak var gestureTarget: NSScrollView?
  private var deciding = false

  private func redirectGesture(_ event: NSEvent) -> Bool {
    guard event.hasPreciseScrollingDeltas else { return false }
    if event.phase.contains(.began) || event.phase.contains(.mayBegin) {
      gestureTarget = nil
      deciding = true
    }
    if deciding, event.scrollingDeltaX != 0 || event.scrollingDeltaY != 0 {
      deciding = false
      if abs(event.scrollingDeltaY) > abs(event.scrollingDeltaX), let inner = Self.innermostScrollView(under: event),
        !Self.scrollsVertically(inner)
      {
        gestureTarget = Self.scrollView(under: event)
      }
    }
    guard let target = gestureTarget else { return false }
    target.scrollWheel(with: event)
    if event.momentumPhase.contains(.ended) || event.momentumPhase.contains(.cancelled)
      || (event.phase.contains(.cancelled))
    {
      gestureTarget = nil
    }
    return true
  }

  private func glide(_ scrollView: NSScrollView, by distance: CGFloat) {
    if target !== scrollView {
      finish()
      target = scrollView
    }
    // Reversing direction drops what is left of the previous glide.
    remaining = remaining.sign == distance.sign ? remaining + distance : distance
    guard timer == nil else { return }
    timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 120, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated { self?.tick() }
    }
    RunLoop.main.add(timer!, forMode: .common)
  }

  private func tick() {
    let step = abs(remaining) < 1 ? remaining : remaining * 0.2
    remaining -= step
    send(step)
    if abs(remaining) < 0.5 { finish() }
  }

  private func finish() {
    timer?.invalidate()
    timer = nil
    remaining = 0
    carry = 0
  }

  private func send(_ delta: CGFloat) {
    guard let target else { return }
    let total = delta + carry
    let pixels = total.rounded(.towardZero)
    carry = total - pixels
    guard
      let event = CGEvent(
        scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: Int32(pixels), wheel2: 0, wheel3: 0)
    else { return }
    event.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
    if let ns = NSEvent(cgEvent: event) { target.scrollWheel(with: ns) }
  }

  private static func scrollsVertically(_ scrollView: NSScrollView) -> Bool {
    guard let document = scrollView.documentView else { return false }
    return document.frame.height > scrollView.contentView.bounds.height + 1
  }

  /// The scroll view under the pointer, whichever way it scrolls.
  private static func innermostScrollView(under event: NSEvent) -> NSScrollView? {
    var view = hitView(under: event)
    while let current = view {
      if let scrollView = current as? NSScrollView { return scrollView }
      view = current.superview
    }
    return nil
  }

  private static func hitView(under event: NSEvent) -> NSView? {
    // Events posted without a window carry a screen location.
    let window = event.window ?? NSApplication.shared.windows.first { $0.isVisible && $0.frame.contains(event.locationInWindow) }
    let location = event.window == nil ? window?.convertPoint(fromScreen: event.locationInWindow) : event.locationInWindow
    // From the frame view, so overlays above the content view (the command palette) win.
    guard let content = window?.contentView?.superview ?? window?.contentView, let location else { return nil }
    return content.hitTest(content.convert(location, from: nil))
  }

  /// The innermost scroll view under the pointer that scrolls vertically, so a
  /// sideways-only one (a wide table) passes vertical motion on; nil inside a
  /// web view, which scrolls smoothly itself.
  private static func scrollView(under event: NSEvent) -> NSScrollView? {
    guard var view = hitView(under: event) else { return nil }
    var found: NSScrollView?
    while true {
      if view is WKWebView, !(view is PageWebView) { return nil }
      if found == nil, let scrollView = view as? NSScrollView, scrollsVertically(scrollView) { found = scrollView }
      guard let parent = view.superview else { break }
      view = parent
    }
    return found
  }
}
