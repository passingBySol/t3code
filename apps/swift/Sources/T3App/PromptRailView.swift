import AppKit
import SwiftUI
import T3Core

/// The timeline minimap (MessagesTimeline.tsx `TimelineMinimap`): one tick per
/// prompt at the transcript's left edge. Ticks of prompts in view are bright;
/// hovering fans the ticks out around the pointer and shows the prompt with a
/// preview of its reply; a click jumps there. Wheel events fall through to
/// the transcript, which is this view's superview.
///
/// AppKit owns events so hit testing passes through everywhere but the rail
/// and its card; the drawing is SwiftUI over `PromptRailState`.
@MainActor final class PromptRailView: NSView {
  struct Item: Equatable {
    let id: String
    let userText: String
    var assistantText: String?
  }

  private let state = PromptRailState()
  private var items: [Item] = []
  private var hitStripWidth: CGFloat = 0
  private var zoom: CGFloat = 1
  /// Each prompt's row in the transcript table; prompts outside the loaded window are -1.
  private var rows: [Int] = []
  private var visibleRows: ClosedRange<Int>?
  private var tracking: NSTrackingArea?
  var select: (String) -> Void = { _ in }

  init() {
    super.init(frame: .zero)
    let host = NSHostingView(rootView: PromptRailContent(state: state))
    host.sizingOptions = []
    host.autoresizingMask = [.width, .height]
    addSubview(host)
    setAccessibilityElement(true)
    setAccessibilityRole(.button)
  }

  @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  private func px(_ value: Double) -> CGFloat { value * zoom }

  // MARK: Inputs

  func update(items: [Item], rows: [Int], hitStripWidth: Double, persistent: Bool, zoom: CGFloat) {
    let countChanged = items.count != self.items.count
    if countChanged || hitStripWidth != self.hitStripWidth || zoom != self.zoom { window?.invalidateCursorRects(for: self) }
    self.items = items
    self.rows = rows
    self.hitStripWidth = hitStripWidth
    self.zoom = zoom
    if state.persistent != persistent { state.persistent = persistent }
    if state.zoom != zoom { state.zoom = zoom }
    let navigation = PromptRail.navigationInteractive(hitStripWidth: hitStripWidth)
    if state.navigationInteractive != navigation { state.navigationInteractive = navigation }
    if countChanged {
      state.count = items.count
      if let active = state.active, active >= items.count { setActive(nil) }
      needsLayout = true
    }
    if let active = state.active { state.preview = preview(active) }
    visibleRows.map(setVisible)
  }

  /// The table rows in view; called on scroll, cheap when nothing changes.
  func setVisible(_ visible: ClosedRange<Int>) {
    visibleRows = visible
    var first: Int?
    var last: Int?
    for (index, row) in rows.enumerated() where visible.contains(row) {
      first = first ?? index
      last = index
    }
    let inView = first.flatMap { first in last.map { first...$0 } }
    if state.inView != inView { state.inView = inView }
    let current = PromptRail.currentIndex(visible: visible, rowIndices: rows)
    if state.current != current { state.current = current }
  }

  // MARK: Geometry

  /// The tick strip, centered on the canvas (`canvasHeight` from this view's
  /// top; the web centers the rail over the transcript and composer together).
  var canvasHeight: CGFloat = 0 { didSet { if canvasHeight != oldValue { needsLayout = true } } }

  override func layout() {
    super.layout()
    let viewport = (window?.contentView?.bounds.height ?? bounds.height) / zoom
    let height = px(PromptRail.height(itemCount: items.count, viewportHeight: viewport))
    let center = min(canvasHeight > 0 ? canvasHeight / 2 : bounds.midY, bounds.height - height / 2)
    let rail = CGRect(x: px(12), y: (center - height / 2).rounded(), width: px(24), height: max(1, height))
    if state.rail != rail { state.rail = rail }
    window?.invalidateCursorRects(for: self)
  }

  private var stripRect: CGRect {
    guard hitStripWidth > 0, items.count >= PromptRail.minItems else { return .null }
    let width = state.active == nil ? px(hitStripWidth) : px(PromptRail.expandedHitStripWidth)
    return CGRect(x: state.rail.minX, y: state.rail.minY, width: width, height: state.rail.height)
  }

  private func navigationRect(previous: Bool) -> CGRect {
    guard state.navigationInteractive, items.count >= PromptRail.minItems else { return .null }
    let size = px(20)
    let y = previous ? state.rail.minY - px(2) - size : state.rail.maxY + px(2)
    return CGRect(x: state.rail.minX + px(4) - size / 2, y: y, width: size, height: size)
  }

  override func hitTest(_ point: NSPoint) -> NSView? {
    let local = convert(point, from: superview)
    let targets = [stripRect, state.cardFrame, navigationRect(previous: true), navigationRect(previous: false)]
    return targets.contains { $0.contains(local) } ? self : nil
  }

  override func resetCursorRects() {
    if !stripRect.isNull, stripRect.minX.isFinite, stripRect.minY.isFinite { addCursorRect(stripRect, cursor: .pointingHand) }
  }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let tracking { removeTrackingArea(tracking) }
    let area = NSTrackingArea(
      rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self)
    addTrackingArea(area)
    tracking = area
  }

  // MARK: Pointer

  private func setActive(_ index: Int?) {
    guard state.active != index else { return }
    state.active = index
    state.preview = index.map(preview)
    setAccessibilityLabel("Jump to message: \(state.preview?.user ?? "User message")")
    window?.invalidateCursorRects(for: self)
  }

  private func preview(_ index: Int) -> PromptRailState.Preview {
    let item = items[index]
    return .init(
      index: index, user: PromptRail.compact(item.userText) ?? "User message",
      reply: PromptRail.replyPreview(item.assistantText))
  }

  private func pointerIndex(_ point: CGPoint) -> Int? {
    PromptRail.index(pointerY: point.y, railTop: state.rail.minY, railHeight: state.rail.height, itemCount: items.count)
  }

  private func track(_ event: NSEvent) {
    let point = convert(event.locationInWindow, from: nil)
    let navigation = (navigationRect(previous: true).contains(point), navigationRect(previous: false).contains(point))
    if state.hoveredNavigation != navigation { state.hoveredNavigation = navigation }
    // Over the card the preview stays put, so it can be read.
    if state.cardFrame.contains(point) { return setHovering(true) }
    let inStrip = stripRect.contains(point)
    setHovering(inStrip || navigation.0 || navigation.1)
    if inStrip { setActive(pointerIndex(point)) } else if window?.firstResponder !== self { setActive(nil) }
  }

  private func setHovering(_ hovering: Bool) {
    if state.hovering != hovering { state.hovering = hovering }
  }

  override func mouseMoved(with event: NSEvent) { track(event) }
  override func mouseEntered(with event: NSEvent) { track(event) }

  override func mouseExited(with event: NSEvent) {
    setHovering(false)
    state.hoveredNavigation = (false, false)
    if window?.firstResponder !== self { setActive(nil) }
  }

  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  override func mouseDown(with event: NSEvent) {}

  override func mouseUp(with event: NSEvent) {
    let point = convert(event.locationInWindow, from: nil)
    // The web blurs the rail after a click, so only Tab leaves it focused.
    defer { if window?.firstResponder === self { window?.makeFirstResponder(nil) } }
    guard let current = state.current ?? (items.isEmpty ? nil : 0) else { return }
    if navigationRect(previous: true).contains(point) {
      if current > 0 { select(items[current - 1].id) }
    } else if navigationRect(previous: false).contains(point) {
      if current + 1 < items.count { select(items[current + 1].id) }
    } else if !state.cardFrame.contains(point), stripRect.contains(point), let index = pointerIndex(point) {
      select(items[index].id)
    }
  }

  // MARK: Keyboard

  override var acceptsFirstResponder: Bool { items.count >= PromptRail.minItems }
  override var canBecomeKeyView: Bool { acceptsFirstResponder }

  /// A click selects without taking focus, as the web's `preventDefault`
  /// on mousedown does; Tab focuses it.
  override func becomeFirstResponder() -> Bool {
    guard NSApp.currentEvent?.type != .leftMouseDown else { return false }
    state.focused = true
    setActive(state.active ?? state.current ?? 0)
    return true
  }

  override func resignFirstResponder() -> Bool {
    state.focused = false
    setActive(nil)
    return true
  }

  override func keyDown(with event: NSEvent) {
    let last = items.count - 1
    switch event.specialKey {
    case .downArrow: setActive(min(last, (state.active ?? 0) + 1))
    case .upArrow: setActive(max(0, (state.active ?? 0) - 1))
    case .home: setActive(0)
    case .end: setActive(last)
    case .carriageReturn, .enter: if let active = state.active { select(items[active].id) }
    default:
      if event.charactersIgnoringModifiers == " ", let active = state.active {
        select(items[active].id)
      } else {
        super.keyDown(with: event)
      }
    }
  }

  override func drawFocusRingMask() {}
}

@MainActor @Observable final class PromptRailState {
  struct Preview: Equatable {
    let index: Int
    let user: String
    let reply: String?
  }

  var count = 0
  var rail = CGRect.zero
  var active: Int?
  var current: Int?
  var inView: ClosedRange<Int>?
  var preview: Preview?
  var persistent = false
  var hovering = false
  var focused = false
  var navigationInteractive = false
  var hoveredNavigation = (false, false)
  var zoom: CGFloat = 1
  /// Where the hover card was laid out, for hit testing.
  var cardFrame = CGRect.null
}

/// Pixel sizes and colors from `TimelineMinimap`; everything is drawn, nothing
/// here takes events.
private struct PromptRailContent: View {
  let state: PromptRailState

  private func px(_ value: CGFloat) -> CGFloat { value * state.zoom }

  var body: some View {
    let rail = state.rail
    let count = state.count
    ZStack(alignment: .topLeading) {
      if count >= PromptRail.minItems {
        Rectangle().fill(Theme.border.opacity(0.15))
          .frame(width: 1, height: rail.height)
          .offset(x: rail.minX + px(12), y: rail.minY)
        ForEach(0..<count, id: \.self) { index in
          tick(index, rail: rail, count: count)
        }
        if state.focused {
          Rectangle().strokeBorder(Theme.foreground.opacity(0.3), lineWidth: px(2))
            .frame(width: px(PromptRail.expandedHitStripWidth), height: rail.height)
            .offset(x: rail.minX, y: rail.minY)
        }
        navigationButton(previous: true, rail: rail)
        navigationButton(previous: false, rail: rail)
        if let preview = state.preview { card(preview, rail: rail, count: count) }
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    .coordinateSpace(name: Self.space)
    .opacity(state.persistent || state.hovering || state.focused ? 1 : 0)
    .animation(.easeInOut(duration: 0.15), value: state.persistent || state.hovering || state.focused)
    .allowsHitTesting(false)
  }

  private func tick(_ index: Int, rail: CGRect, count: Int) -> some View {
    let distance = state.active.map { abs(index - $0) }
    let inView = state.inView?.contains(index) == true
    return Capsule()
      .fill(Theme.mutedForeground.opacity(distance == 0 ? 0.75 : 0.35))
      .overlay(Capsule().fill(Theme.foreground.opacity(0.9)).opacity(inView ? 1 : 0))
      .frame(width: px(24), height: px(2))
      .scaleEffect(x: PromptRail.tickScale(distanceFromActive: distance), y: 1, anchor: .leading)
      .animation(.easeInOut(duration: 0.15), value: distance)
      .animation(.easeInOut(duration: 0.15), value: inView)
      .offset(x: rail.minX, y: rail.minY + rail.height * PromptRail.topFraction(index, itemCount: count) - px(1))
  }

  private func navigationButton(previous: Bool, rail: CGRect) -> some View {
    let hovered = previous ? state.hoveredNavigation.0 : state.hoveredNavigation.1
    let current = state.current
    let enabled = current.map { previous ? $0 > 0 : $0 + 1 < state.count } ?? false
    let size = px(20)
    return Image(systemName: previous ? "chevron.up" : "chevron.down")
      .font(.scaled(11, weight: .medium))
      .foregroundStyle(Theme.foreground.opacity(0.9))
      .frame(width: size, height: size)
      .background(hovered && enabled ? Theme.accent : .clear, in: RoundedRectangle(cornerRadius: Theme.radiusSmall))
      .opacity(state.navigationInteractive && hovered ? (enabled ? 1 : 0.64) : 0)
      .animation(.easeInOut(duration: 0.15), value: hovered)
      .offset(x: rail.minX + px(4) - size / 2, y: previous ? rail.minY - px(2) - size : rail.maxY + px(2))
  }

  /// `dropdown-glass rounded-xl p-3 shadow-xl shadow-black/25`, `w-80`,
  /// pinned to the hovered tick: top-aligned at the first, bottom at the last.
  private func card(_ preview: PromptRailState.Preview, rail: CGRect, count: Int) -> some View {
    let shape = RoundedRectangle(cornerRadius: px(12), style: .continuous)
    let anchor = rail.minY + rail.height * PromptRail.topFraction(preview.index, itemCount: count)
    let shift: CGFloat = preview.index == 0 ? 0 : preview.index == count - 1 ? 1 : 0.5
    return VStack(alignment: .leading, spacing: px(4)) {
      Text(preview.user)
        .font(.scaled(14, weight: .medium))
        .foregroundStyle(Theme.foreground)
        .lineLimit(1)
        .truncationMode(.tail)
      if let reply = preview.reply {
        Text(reply)
          .font(.scaled(14))
          .foregroundStyle(Theme.mutedForeground)
          .lineLimit(3)
      }
    }
    .lineSpacing(px(20) - 14 * state.zoom * 1.2)
    .padding(px(12))
    .frame(width: px(320), alignment: .leading)
    .background(Theme.card.opacity(0.84), in: shape)
    .background(.ultraThinMaterial, in: shape)
    .overlay(shape.strokeBorder(Theme.foreground.opacity(0.1)))
    .compositingGroup()
    .shadow(color: .black.opacity(0.25), radius: px(14), y: px(12))
    .alignmentGuide(.leading) { _ in -(rail.minX + px(32)) }
    .alignmentGuide(.top) { $0.height * shift - anchor }
    .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(Self.space)) } action: {
      state.cardFrame = $0
    }
    .onDisappear { state.cardFrame = .null }
  }

  static let space = "promptRail"
}
