import AppKit
import CoreImage
import OSLog
import SwiftUI

/// What opened the palette (CommandPalette.logic.ts `CommandPaletteOpenIntent`).
enum PaletteIntent {
  case root
  case newThreadIn
  case changeTheme
}

/// The palette's query, page stack and highlight, kept outside the view so
/// shortcuts can retarget an open palette.
@MainActor @Observable final class PaletteSession {
  var query = ""
  /// Pushed pages, each with the query to restore on Back.
  var stack: [(page: PalettePage, parentQuery: String)] = []
  /// The highlighted row; nil after typing, when Enter runs the first row.
  var highlighted: String?
  /// `orchestration.searchThreads` matches by "<environment>|<thread>", for `matchesQuery`.
  var matches: [String: AppModel.SearchMatch] = [:]
  var matchesQuery = ""
  /// Caps the result list at 70% of the window, as the web's `70vh`.
  var windowHeight: CGFloat = 0
  /// Set by arrow keys, so only keyboard moves scroll the list.
  @ObservationIgnored var scrollOnHighlight = false

  func reset(_ page: PalettePage?) {
    query = ""
    stack = page.map { [($0, "")] } ?? []
    highlighted = nil
    matches = [:]
    matchesQuery = ""
  }

  func push(_ page: PalettePage) {
    stack.append((page, query))
    query = ""
    highlighted = nil
  }

  func pop() {
    guard let last = stack.popLast() else { return }
    query = last.parentQuery
    highlighted = nil
  }
}

/// Shows the command palette as a panel over the window, like the web's
/// `CommandDialog`. The window behind is shown as a blurred, dimmed snapshot:
/// rendered once when the palette opens, so it costs nothing per frame and
/// nothing at all while closed. The live content underneath is not redrawn
/// into it until the next open.
@MainActor final class CommandPalettePresenter {
  static let shared = CommandPalettePresenter()
  let session = PaletteSession()
  private var overlay: PaletteOverlayView?
  private var hosting: NSHostingView<AnyView>?
  private weak var restoreTo: NSResponder?

  var isOpen: Bool { overlay != nil }

  /// The web's `dialog-backdrop` blurs 4px; this one is half that.
  static let blurRadius: CGFloat = 2

  /// `log show --predicate 'subsystem == "codes.t3.swift"'` reads these timings from a user's machine.
  private static let log = Logger(subsystem: "codes.t3.swift", category: "palette")

  func present(_ intent: PaletteIntent, state: AppState) {
    let start = CACurrentMediaTime()
    // How long the key press waited for the main thread before reaching here.
    let queued = NSApp.currentEvent.map { ProcessInfo.processInfo.systemUptime - $0.timestamp } ?? 0
    let catalog = PaletteCatalog(state: state)
    let page: PalettePage? =
      switch intent {
      case .root: nil
      case .newThreadIn: catalog.newThreadPage
      case .changeTheme: catalog.themePage
      }
    if isOpen {
      session.reset(page)
      return
    }
    guard let window = NSApp.keyWindow ?? NSApp.mainWindow ?? NSApp.windows.first(where: { $0.isVisible && $0.canBecomeMain }),
      let frame = window.contentView?.superview else { return }
    session.reset(page)
    // A fresh root opens with its first row highlighted; a direct-open page does not (`highlightClearedRef`).
    session.highlighted = page == nil ? catalog.actionItems.first?.id : nil
    restoreTo = Self.owner(of: window.firstResponder)

    let overlay = PaletteOverlayView(frame: frame.bounds)
    overlay.autoresizingMask = [.width, .height]
    overlay.wantsLayer = true
    overlay.onResize = { [weak self] in self?.refreshBackdrop() }
    overlay.onClickOutside = { [weak self] in self?.close() }
    // Sized to the panel, so every click around it reaches the overlay.
    let hosting = NSHostingView(
      rootView: AnyView(CommandPaletteView(state: state, session: session) { [weak self] in self?.close() }))
    hosting.sizingOptions = [.intrinsicContentSize]
    hosting.translatesAutoresizingMaskIntoConstraints = false
    hosting.setContentHuggingPriority(.defaultLow, for: .horizontal)
    hosting.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    hosting.wantsLayer = true
    hosting.layer?.masksToBounds = false
    hosting.layer?.shadowColor = NSColor.black.cgColor
    hosting.layer?.shadowOpacity = 0.3
    hosting.layer?.shadowRadius = 30
    hosting.layer?.shadowOffset = CGSize(width: 0, height: -16)
    overlay.addSubview(hosting)
    overlay.panel = hosting
    let fullWidth = hosting.widthAnchor.constraint(equalToConstant: Zoom.px(576))
    fullWidth.priority = .defaultHigh
    let top = hosting.topAnchor.constraint(equalTo: overlay.topAnchor)
    overlay.panelTop = top
    NSLayoutConstraint.activate([
      hosting.centerXAnchor.constraint(equalTo: overlay.centerXAnchor), top, fullWidth,
      hosting.widthAnchor.constraint(lessThanOrEqualTo: overlay.widthAnchor, constant: -32),
    ])
    session.windowHeight = frame.bounds.height
    overlay.onHeight = { [weak self] in self?.session.windowHeight = $0 }
    PointerMoves.shared.reset()
    self.overlay = overlay
    self.hosting = hosting
    let built = CACurrentMediaTime()
    refreshBackdrop(in: frame)
    let captured = CACurrentMediaTime()
    frame.addSubview(overlay, positioned: .above, relativeTo: nil)
    DispatchQueue.main.async {
      let ms = { (seconds: Double) in Int(seconds * 1000) }
      let now = CACurrentMediaTime()
      Self.log.notice(
        "open: queued \(ms(queued)) ms, build \(ms(built - start)) ms, backdrop \(ms(captured - built)) ms, first layout \(ms(now - captured)) ms")
    }
  }

  func toggle(state: AppState) {
    if isOpen { close() } else { present(.root, state: state) }
  }

  func close() {
    guard let overlay else { return }
    // Tears the SwiftUI tree down now, so its shortcut scope leaves before the next command runs.
    hosting?.rootView = AnyView(EmptyView())
    let window = overlay.window
    overlay.removeFromSuperview()
    self.overlay = nil
    hosting = nil
    if let restoreTo, let window, (restoreTo as? NSView)?.window === window {
      window.makeFirstResponder(restoreTo)
    }
  }

  /// A text field's field editor stands in for the field; focus goes back to the field.
  private static func owner(of responder: NSResponder?) -> NSResponder? {
    if let editor = responder as? NSTextView, editor.isFieldEditor, let field = editor.delegate as? NSResponder {
      return field
    }
    return responder
  }

  private func refreshBackdrop() {
    guard let frame = overlay?.superview else { return }
    refreshBackdrop(in: frame)
  }

  /// Captures the window without the overlay, blurs and dims it, and leaves
  /// the traffic lights uncovered so they stay crisp and clickable.
  private func refreshBackdrop(in frame: NSView) {
    guard let overlay, let window = frame.window else { return }
    let start = CACurrentMediaTime()
    overlay.isHidden = true
    defer { overlay.isHidden = false }
    guard let rep = frame.bitmapImageRepForCachingDisplay(in: frame.bounds) else { return }
    frame.cacheDisplay(in: frame.bounds, to: rep)
    guard let snapshot = rep.cgImage else { return }
    let captured = CACurrentMediaTime()
    let scale = CGFloat(snapshot.width) / max(frame.bounds.width, 1)
    let buttons: [NSWindow.ButtonType] = [.closeButton, .miniaturizeButton, .zoomButton]
    let holes = buttons.compactMap { window.standardWindowButton($0) }.filter { !$0.isHidden }
      .map { $0.convert($0.bounds, to: frame).insetBy(dx: -1, dy: -1) }
    overlay.holes = holes
    let dark = window.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    var tint = NSColor.windowBackgroundColor.cgColor
    window.effectiveAppearance.performAsCurrentDrawingAppearance { tint = NSColor(Theme.background).cgColor }
    overlay.layer?.contents = Self.backdrop(
      snapshot, sigma: Self.blurRadius * scale, tint: tint.copy(alpha: dark ? 0.64 : 0.6) ?? tint,
      holes: holes.map { CGRect(x: $0.minX * scale, y: $0.minY * scale, width: $0.width * scale, height: $0.height * scale) },
      flipped: frame.isFlipped)
    overlay.layer?.contentsGravity = .resize
    let ms = { (from: CFTimeInterval, to: CFTimeInterval) in Int((to - from) * 1000) }
    Debug.trace(
      "palette backdrop \(snapshot.width)x\(snapshot.height): capture \(ms(start, captured)) ms, blur \(ms(captured, CACurrentMediaTime())) ms")
  }

  private static let context = CIContext(options: [.cacheIntermediates: false])

  private static func backdrop(_ image: CGImage, sigma: CGFloat, tint: CGColor, holes: [CGRect], flipped: Bool) -> CGImage? {
    let input = CIImage(cgImage: image)
    let blurred = input.clampedToExtent().applyingGaussianBlur(sigma: sigma).cropped(to: input.extent)
    guard let blurredImage = context.createCGImage(blurred, from: input.extent),
      let space = CGColorSpace(name: CGColorSpace.sRGB),
      let canvas = CGContext(
        data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
        bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
    else { return nil }
    let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
    canvas.draw(blurredImage, in: bounds)
    canvas.setFillColor(tint)
    canvas.fill(bounds)
    for hole in holes {
      canvas.clear(flipped ? CGRect(x: hole.minX, y: bounds.height - hole.maxY, width: hole.width, height: hole.height) : hole)
    }
    return canvas.makeImage()
  }
}

/// Covers the whole window frame, including the toolbar, except the traffic lights.
final class PaletteOverlayView: NSView {
  var holes: [CGRect] = []
  var onResize: (() -> Void)?
  var onClickOutside: (() -> Void)?
  var onHeight: ((CGFloat) -> Void)?
  weak var panel: NSView?
  var panelTop: NSLayoutConstraint?

  /// The web's viewport: 10% of the window height from the top, at least 16 points.
  override func layout() {
    let top = max(16, (bounds.height * 0.1).rounded())
    if panelTop?.constant != top {
      panelTop?.constant = top
      onHeight?(bounds.height)
    }
    super.layout()
    if let panel {
      panel.layer?.shadowPath = CGPath(
        roundedRect: panel.bounds, cornerWidth: Zoom.px(14), cornerHeight: Zoom.px(14), transform: nil)
    }
  }

  /// Clicks the palette panel does not take land here (`onBackdropPointerDown`).
  override func mouseDown(with event: NSEvent) { onClickOutside?() }
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

  override func hitTest(_ point: NSPoint) -> NSView? {
    // `point` is in the frame view's coordinates, as `holes` are.
    holes.contains { $0.contains(point) } ? nil : super.hitTest(point)
  }

  override func viewDidEndLiveResize() {
    super.viewDidEndLiveResize()
    onResize?()
  }
}
