import AppKit
import SwiftUI

/// Electron's `hiddenInset` window: no toolbar, the header rows drawn by the
/// app, and the traffic lights moved into them. The unified toolbar is fixed at
/// 52pt, but the web's `--workspace-topbar-height` (52px) grows with the zoom.
enum TitleBar {
  static var height: CGFloat { Zoom.px(52) }
  /// `--desktop-window-controls-inset` plus the trigger's 1px margin: the
  /// sidebar toggle's x, clear of the traffic lights at any zoom.
  static var toggleInset: CGFloat { 90 + Zoom.px(1) }
  /// `--workspace-titlebar-content-left`: header content once the sidebar is hidden.
  static var contentInsetBesideToggle: CGFloat { 90 + Zoom.px(28 + 12) }
}

/// Electron's `setWindowButtonPosition({ x: 16, y: height / 2 - 7 })`.
struct TrafficLights: NSViewRepresentable {
  let height: CGFloat

  func makeNSView(context: Context) -> Placer { Placer() }

  func updateNSView(_ view: Placer, context: Context) { view.height = height }

  final class Placer: NSView {
    var height: CGFloat = 52 {
      didSet { if height != oldValue { place() } }
    }
    private var observers: [NSObjectProtocol] = []

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
      observers.forEach(NotificationCenter.default.removeObserver)
      observers = []
      guard let window, let close = window.standardWindowButton(.closeButton),
        let container = close.superview?.superview
      else { return }
      // AppKit puts the buttons and their container back whenever it lays out
      // the window (resizes, sidebar moves, full screen); those moves are the
      // only signal, so nothing runs while the frames stay put. The buttons
      // ignore a move made while AppKit is still moving them, so the fix waits
      // for this view's turn in the same layout pass, before anything draws.
      container.postsFrameChangedNotifications = true
      let center = NotificationCenter.default
      for object in [close, container] {
        observers.append(center.addObserver(forName: NSView.frameDidChangeNotification, object: object, queue: nil) { [weak self] _ in
          MainActor.assumeIsolated { self?.needsLayout = true }
        })
      }
      observers.append(center.addObserver(forName: NSWindow.didExitFullScreenNotification, object: window, queue: nil) { [weak self] _ in
        MainActor.assumeIsolated { self?.place() }
      })
      place()
    }

    override func layout() {
      super.layout()
      place()
    }

    private func place() {
      guard let window, !window.styleMask.contains(.fullScreen),
        let close = window.standardWindowButton(.closeButton),
        let mini = window.standardWindowButton(.miniaturizeButton),
        let zoom = window.standardWindowButton(.zoomButton),
        let container = close.superview?.superview
      else { return }
      let frame = NSRect(x: 0, y: window.frame.height - height, width: window.frame.width, height: height)
      if container.frame != frame { container.frame = frame }
      let pitch = mini.frame.minX - close.frame.minX
      for (index, button) in [close, mini, zoom].enumerated() {
        let origin = NSPoint(x: 16 + CGFloat(index) * pitch, y: ((height - button.frame.height) / 2).rounded())
        if button.frame.origin != origin { button.setFrameOrigin(origin) }
      }
    }
  }
}

/// A header's empty space: drags the window, and a double click zooms or
/// minimizes it per the system setting, as a title bar would.
struct WindowDragArea: NSViewRepresentable {
  func makeNSView(context: Context) -> DragView { DragView() }
  func updateNSView(_ view: DragView, context: Context) {}

  final class DragView: NSView {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
      guard let window else { return }
      guard event.clickCount == 2 else { return window.performDrag(with: event) }
      switch UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") {
      case "Minimize": window.performMiniaturize(nil)
      case "None": break
      default: window.performZoom(nil)
      }
    }
  }
}

/// ChatView.tsx's `<header>`: the pane's row beside the sidebar title row.
struct WorkspaceHeader<Leading: View, Trailing: View>: View {
  let leading: Leading
  let trailing: Trailing
  @Environment(\.headerLeadingInset) private var leadingInset

  var body: some View {
    HStack(spacing: Zoom.px(8)) {
      leading
      Spacer(minLength: 0)
      trailing
    }
    .padding(.leading, leadingInset ?? Zoom.px(20))
    .padding(.trailing, Zoom.px(12))
    .frame(height: TitleBar.height)
    .background {
      Theme.background
      WindowDragArea()
    }
  }
}

extension View {
  func workspaceHeader<Leading: View, Trailing: View>(
    @ViewBuilder leading: () -> Leading, @ViewBuilder trailing: () -> Trailing = { EmptyView() }
  ) -> some View {
    safeAreaInset(edge: .top, spacing: 0) { WorkspaceHeader(leading: leading(), trailing: trailing()) }
  }
}

extension EnvironmentValues {
  /// Set while the sidebar is hidden, so header content clears its toggle.
  @Entry var headerLeadingInset: CGFloat?
}
