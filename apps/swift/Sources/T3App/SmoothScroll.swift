import AppKit
import WebKit

/// Mouse-wheel notches glide like Chromium's smooth scrolling instead of
/// jumping: each notch becomes a short ease-out run of phased pixel scroll
/// events, so SwiftUI sees the same "interacting" phase a trackpad produces.
/// Trackpads and momentum already send precise deltas and pass through.
@MainActor final class SmoothWheelScroller {
  static let shared = SmoothWheelScroller()
  /// Chromium's pixels per Cocoa line tick.
  private static let pixelsPerLine: CGFloat = 40

  private var monitor: Any?
  private var timer: Timer?
  private weak var target: NSScrollView?
  private var remaining: CGFloat = 0
  private var carry: CGFloat = 0
  private var started = false

  func install() {
    guard monitor == nil else { return }
    monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
      guard let self, !event.hasPreciseScrollingDeltas, event.phase.isEmpty, event.momentumPhase.isEmpty,
        event.scrollingDeltaY != 0, let scrollView = Self.scrollView(under: event)
      else { return event }
      self.glide(scrollView, by: event.scrollingDeltaY * Self.pixelsPerLine)
      return nil
    }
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
    send(step, phase: started ? .changed : .began)
    started = true
    if abs(remaining) < 0.5 { finish() }
  }

  private func finish() {
    timer?.invalidate()
    timer = nil
    if started { send(0, phase: .ended) }
    started = false
    remaining = 0
    carry = 0
  }

  private func send(_ delta: CGFloat, phase: CGScrollPhase) {
    guard let target else { return }
    let total = delta + carry
    let pixels = total.rounded(.towardZero)
    carry = total - pixels
    guard
      let event = CGEvent(
        scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: Int32(pixels), wheel2: 0, wheel3: 0)
    else { return }
    event.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
    event.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(phase.rawValue))
    if let ns = NSEvent(cgEvent: event) { target.scrollWheel(with: ns) }
  }

  /// The scroll view under the pointer, unless it belongs to a web view,
  /// which scrolls smoothly itself.
  private static func scrollView(under event: NSEvent) -> NSScrollView? {
    // Events posted without a window carry a screen location.
    let window = event.window ?? NSApplication.shared.windows.first { $0.isVisible && $0.frame.contains(event.locationInWindow) }
    let location = event.window == nil ? window?.convertPoint(fromScreen: event.locationInWindow) : event.locationInWindow
    guard let content = window?.contentView, let location,
      var view = content.hitTest(content.convert(location, from: nil))
    else { return nil }
    var found: NSScrollView?
    while true {
      if view is WKWebView { return nil }
      if found == nil, let scrollView = view as? NSScrollView { found = scrollView }
      guard let parent = view.superview else { break }
      view = parent
    }
    return found
  }
}
