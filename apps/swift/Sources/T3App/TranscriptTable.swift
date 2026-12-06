import AppKit
import SwiftUI
import T3Core
import T3Net

/// The chat transcript: an AppKit table whose rows host SwiftUI views.
///
/// SwiftUI's ScrollView moves its content once per input event, so on a 120 Hz
/// display some refreshes repeat the previous frame. `TranscriptScrollView`
/// samples the gesture every refresh instead, as Chromium does.
/// Rows within a couple of screens of the viewport are measured (one hosting
/// controller per row, cached by id) before they show, so the table opens at
/// the bottom with real content; rows further away keep an estimate until the
/// reader nears them. Measuring all of a long thread on every open, zoom or
/// width change cost more than Electron's whole layout.
struct TranscriptTable: NSViewRepresentable {
  struct Entry {
    let id: String
    /// Changes whenever the row's view would render differently.
    let version: Int
    /// Changes whenever the row's height may change; hover-only changes keep it.
    let sizeVersion: Int
    let content: () -> AnyView
  }

  struct Layout: Equatable {
    var canvas: ChatCanvasMetrics
    var spacing: CGFloat
    var verticalPadding: CGFloat
    var zoom: CGFloat
  }

  /// Scrolls `id` to the center once per new `serial`, or, with `top`, puts
  /// its top that far below the viewport's with an animation.
  struct Reveal: Equatable {
    let id: String
    let serial: Int
    var top: CGFloat?
  }

  static let loaderId = "transcript-loader"

  let entries: [Entry]
  let layout: Layout
  var reveal: Reveal?
  let connection: RpcConnection?
  /// One per prompt in the loaded history, oldest first, for the prompt rail.
  var prompts: [PromptRailView.Item] = []
  /// The rail picked a prompt.
  var jump: (String) -> Void = { _ in }
  /// The reader neared the top while a loader row is present.
  let reachedTop: () -> Void

  func makeCoordinator() -> Coordinator { Coordinator() }
  func makeNSView(context: Context) -> NSScrollView { context.coordinator.scrollView }
  func updateNSView(_ view: NSScrollView, context: Context) { context.coordinator.update(self) }

  /// Takes whatever SwiftUI offers. Asking AppKit instead returns the table's
  /// current width, which the column copies from the clip view, so the
  /// minimum only ever grew and zooming in pushed the window past its edges.
  func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSScrollView, context: Context) -> CGSize? {
    CGSize(width: proposal.width ?? 0, height: proposal.height ?? 0)
  }

  @MainActor final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    let scrollView = TranscriptScrollView()
    private let table = TranscriptTableView()
    private var entries: [Entry] = []
    private var cells: [String: TranscriptCell] = [:]
    private var layout: Layout?
    private var connection: RpcConnection?
    private var reachedTop: () -> Void = {}
    private var reveal: Reveal?
    private var lane = (x: CGFloat(0), width: CGFloat(0))
    /// Pinned to the bottom: streamed growth scrolls along. Only the reader's
    /// own scrolling changes it.
    private var following = true
    /// Set while this coordinator moves or resizes content, so the bounds
    /// observer does not mistake it for the reader scrolling.
    private var adjusting = false
    private var lastOrigin = CGPoint.zero
    private var topRequested = false
    private var resizePending: Set<String> = []
    /// Rows a zoom or width change left measured for the old layout. Visible
    /// rows re-measure at once; these follow in small batches, or when shown.
    private var stale: Set<String> = []
    private var drainScheduled = false
    private var lastWidthChange: CFTimeInterval = 0
    private let rail = PromptRailView()
    private var promptIds: [String] = []
    /// Each prompt's table row, or -1 outside the loaded window.
    private var railRows: [Int] = []
    private var visibleRows: NSRange?

    override init() {
      super.init()
      let column = NSTableColumn(identifier: .init("row"))
      column.resizingMask = .autoresizingMask
      table.addTableColumn(column)
      table.headerView = nil
      table.style = .plain
      table.intercellSpacing = .zero
      table.gridStyleMask = []
      table.backgroundColor = .clear
      table.selectionHighlightStyle = .none
      table.focusRingType = .none
      table.allowsColumnReordering = false
      table.allowsColumnResizing = false
      table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
      table.refusesFirstResponder = true
      table.dataSource = self
      table.delegate = self

      scrollView.documentView = table
      scrollView.addSubview(rail)
      scrollView.hasVerticalScroller = true
      scrollView.hasHorizontalScroller = false
      scrollView.horizontalScrollElasticity = .none
      scrollView.drawsBackground = false
      scrollView.contentView.drawsBackground = false
      scrollView.automaticallyAdjustsContentInsets = false
      let clip = scrollView.contentView
      clip.postsBoundsChangedNotifications = true
      clip.postsFrameChangedNotifications = true
      NotificationCenter.default.addObserver(
        self, selector: #selector(boundsChanged), name: NSView.boundsDidChangeNotification, object: clip)
      NotificationCenter.default.addObserver(
        self, selector: #selector(frameChanged), name: NSView.frameDidChangeNotification, object: clip)
    }

    func update(_ next: TranscriptTable) {
      adjusting = true
      defer { adjusting = false }
      let anchor = following ? nil : topAnchor()
      reachedTop = next.reachedTop
      connection = next.connection
      rail.select = next.jump
      let relaid = next.layout != layout
      if relaid {
        if layout != nil, next.layout.zoom != layout?.zoom { auditSoon() }
        layout = next.layout
        scrollView.contentInsets = NSEdgeInsets(
          top: next.layout.verticalPadding, left: 0, bottom: max(0, next.layout.verticalPadding - next.layout.spacing),
          right: 0)
        let started = CACurrentMediaTime()
        updateLane(force: true)
        Debug.trace(String(format: "relayout %d cells in %.0fms at %.3f", cells.count, (CACurrentMediaTime() - started) * 1000, CACurrentMediaTime()))
      }
      let oldIds = entries.map(\.id)
      entries = next.entries
      let ids = entries.map(\.id)
      let present = Set(ids)
      cells = cells.filter { present.contains($0.key) }
      stale.formIntersection(present)
      var resized = IndexSet()
      for (index, entry) in entries.enumerated() {
        guard let cell = cells[entry.id], cell.version != entry.version else { continue }
        if configure(cell, entry) { resized.insert(index) }
      }
      if ids != oldIds {
        topRequested = false
        _ = measureViewport(around: anchor.flatMap { anchor in ids.firstIndex(of: anchor.id) })
        table.reloadData()
        scheduleDrain()
      } else if !resized.isEmpty {
        noteHeights(resized)
      }
      // An update that moved no row leaves the reader's scroll alone: in the
      // band where `following` still holds, re-pinning would undo a gesture.
      if relaid || ids != oldIds || !resized.isEmpty {
        if following { scrollToBottom() } else if let anchor { restore(anchor) }
      }
      if let reveal = next.reveal, reveal != self.reveal { show(reveal) }
      reveal = next.reveal
      let promptIds = next.prompts.map(\.id)
      if ids != oldIds || promptIds != self.promptIds {
        self.promptIds = promptIds
        let rowById = Dictionary(ids.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        railRows = promptIds.map { rowById[$0] ?? -1 }
        visibleRows = nil
      }
      updateRail(next.prompts)
      checkTop()
    }

    // MARK: Prompt rail

    private func updateRail(_ prompts: [PromptRailView.Item]) {
      guard let layout else { return }
      let zoom = layout.zoom
      rail.frame = NSRect(x: 0, y: 0, width: Zoom.px(376), height: scrollView.bounds.height)
      rail.canvasHeight = layout.canvas.height
      let (viewport, content) = (scrollView.bounds.width / zoom, lane.width / zoom)
      rail.update(
        items: prompts, rows: railRows,
        hitStripWidth: PromptRail.hitStripWidth(viewportWidth: viewport, contentWidth: content), zoom: zoom)
      refreshRail()
    }

    /// Hands the rail the rows in view when they change; one range lookup per scroll event.
    private func refreshRail() {
      let rows = table.rows(in: clip.bounds)
      guard rows != visibleRows else { return }
      visibleRows = rows
      guard rows.length > 0 else { return }
      rail.setVisible(rows.location...(NSMaxRange(rows) - 1))
    }

    // MARK: Cells

    private func cell(at row: Int) -> TranscriptCell {
      let entry = entries[row]
      if let cell = cells[entry.id] { return cell }
      let cell = TranscriptCell(id: entry.id)
      cell.resized = { [weak self] cell in self?.cellResized(cell) }
      cells[entry.id] = cell
      configure(cell, entry)
      return cell
    }

    /// Renders `entry` into `cell`, measuring it when its size may have
    /// changed. Returns whether the height changed.
    @discardableResult private func configure(_ cell: TranscriptCell, _ entry: Entry) -> Bool {
      stale.remove(cell.id)
      cell.version = entry.version
      cell.lane = lane
      // Rows read the zoom through Observation, which reaches the hosted graph
      // a turn later; measuring now would reuse the old zoom's layout and leave
      // rows too tall or too short. A new identity per zoom forces a fresh one.
      cell.host.rootView = AnyView(
        entry.content()
          .id(layout?.zoom ?? 1)
          .frame(width: lane.width, alignment: .leading)
          .fixedSize(horizontal: false, vertical: true)
          .font(Theme.Text.sm)
          .environment(\.rpcConnection, connection))
      let key = SizeKey(version: entry.sizeVersion, width: lane.width, zoom: layout?.zoom ?? 1)
      guard cell.sizeKey != key || cell.height == nil else {
        cell.needsLayout = true
        return false
      }
      cell.sizeKey = key
      return cell.measure()
    }

    /// A row's own state changed its size (a command row expanding, say).
    private func cellResized(_ cell: TranscriptCell) { heightChanged(cell, remeasure: true) }

    /// Tells the table a row's height changed, on the next turn: the table may
    /// be laying out now.
    private func heightChanged(_ cell: TranscriptCell, remeasure: Bool = false) {
      guard resizePending.insert(cell.id).inserted else { return }
      DispatchQueue.main.async { [weak self] in
        guard let self else { return }
        resizePending.remove(cell.id)
        guard cells[cell.id] === cell, let index = entries.firstIndex(where: { $0.id == cell.id }),
          !remeasure || cell.measure()
        else { return }
        adjusting = true
        defer { adjusting = false }
        let anchor = following ? nil : topAnchor(skipping: [index])
        noteHeights([index])
        if following { scrollToBottom() } else if let anchor { restore(anchor) }
        refreshRail()
      }
    }

    private func updateLane(force: Bool = false) {
      guard let layout else { return }
      let next = layout.canvas.lane(width: scrollView.contentView.bounds.width)
      guard force || next != lane else { return }
      let widthChanged = next.width != lane.width
      // A table built with its rows already loaded (back from Settings, say)
      // measures them at a 1pt lane before it has a size; the first real width
      // must re-measure every row at once, not wait like a live resize.
      let firstLayout = lane.width <= 1 && next.width > 1
      let traceStart = CACurrentMediaTime()
      defer { if widthChanged || force { Debug.trace(String(format: "lane %.0f→%.0f relayout %.1fms stale %d", lane.width, next.width, (CACurrentMediaTime() - traceStart) * 1000, stale.count)) } }
      lane = next
      table.tableColumns.first?.width = scrollView.contentView.bounds.width
      // Rebuilding every cached row before the first frame made zooming lag;
      // only rows within a screen of the viewport re-measure now.
      // A width that changes every frame (the sidebar sliding, a live window
      // resize) re-measures nothing until it settles; rows keep their heights.
      let animating = widthChanged && !force && !firstLayout
      if animating { lastWidthChange = CACurrentMediaTime() }
      let near =
        animating || firstLayout
        ? NSRange(location: 0, length: 0) : table.rows(in: clip.bounds.insetBy(dx: 0, dy: -clip.bounds.height))
      var resized = IndexSet()
      if firstLayout {
        for id in cells.keys { stale.insert(id) }
        let anchor = following ? nil : topAnchor().flatMap { anchor in entries.firstIndex { $0.id == anchor.id } }
        noteHeights(measureViewport(around: anchor))
        if !stale.isEmpty { scheduleDrain() }
        return
      }
      for (index, entry) in entries.enumerated() {
        guard let cell = cells[entry.id] else { continue }
        if widthChanged || force {
          if !animating, NSLocationInRange(index, near) {
            if configure(cell, entry) { resized.insert(index) }
          } else {
            stale.insert(entry.id)
            cell.lane = lane
            cell.needsLayout = true
          }
        } else {
          cell.lane = lane
          cell.needsLayout = true
        }
      }
      if !resized.isEmpty { noteHeights(resized) }
      if !stale.isEmpty { scheduleDrain() }
    }

    private func scheduleDrain() {
      guard !drainScheduled else { return }
      drainScheduled = true
      let settle = max(0, lastWidthChange + 0.12 - CACurrentMediaTime())
      DispatchQueue.main.asyncAfter(deadline: .now() + settle) { [weak self] in self?.drain() }
    }

    /// Measures up to eight unmeasured or stale rows, nearest the viewport
    /// first, keeping the reader's place, then yields so input and frames stay
    /// responsive.
    private func drain() {
      drainScheduled = false
      if CACurrentMediaTime() - lastWidthChange < 0.12 { return scheduleDrain() }
      let middle = table.rows(in: clip.bounds).location
      let batch = pendingNearViewport().sorted { abs($0 - middle) < abs($1 - middle) }.prefix(8)
      guard !batch.isEmpty else { return }
      adjusting = true
      defer { adjusting = false }
      let anchor = following ? nil : topAnchor(skipping: IndexSet(batch))
      var resized = IndexSet()
      for index in batch {
        let assumed = cells[entries[index].id]?.height ?? estimatedHeight
        let cell = cell(at: index)
        if stale.contains(cell.id) { configure(cell, entries[index]) }
        if cell.height != assumed { resized.insert(index) }
      }
      if !resized.isEmpty {
        noteHeights(resized)
        if following { scrollToBottom() } else if let anchor { restore(anchor) }
      }
      if !pendingNearViewport().isEmpty { scheduleDrain() }
    }

    /// Rows within two screens of the viewport that are unmeasured or stale.
    private func pendingNearViewport() -> [Int] {
      let range = table.rows(in: clip.bounds.insetBy(dx: 0, dy: -2 * max(clip.bounds.height, 400)))
      guard range.length > 0 else { return [] }
      return (range.location..<min(NSMaxRange(range), entries.count)).filter { index in
        let id = entries[index].id
        return cells[id]?.height == nil || stale.contains(id)
      }
    }

    private func noteHeights(_ rows: IndexSet) {
      NSAnimationContext.beginGrouping()
      NSAnimationContext.current.duration = 0
      table.noteHeightOfRows(withIndexesChanged: rows)
      NSAnimationContext.endGrouping()
    }

    // MARK: Scrolling

    private var clip: NSClipView { scrollView.contentView }

    private var atBottom: Bool {
      clip.bounds.maxY >= table.frame.height + scrollView.contentInsets.bottom - 48
    }

    private func scroll(to y: CGFloat) {
      // `scroll(to:)` does not clamp; an unclamped origin shows blank overscroll.
      clip.scroll(to: clip.constrainBoundsRect(NSRect(origin: NSPoint(x: 0, y: y), size: clip.bounds.size)).origin)
      scrollView.reflectScrolledClipView(clip)
      lastOrigin = clip.bounds.origin
    }

    private func scrollToBottom() {
      guard !entries.isEmpty else { return }
      scroll(to: table.frame.height + scrollView.contentInsets.bottom - clip.bounds.height)
    }

    /// The first visible row and how far its top sits from the viewport's.
    /// Rows about to be re-measured are skipped when another is in view: a
    /// row that is its own anchor grows or shrinks under the reader.
    private func topAnchor(skipping changing: IndexSet = []) -> Anchor? {
      let visible = clip.bounds
      let rows = table.rows(in: visible)
      guard rows.length > 0, rows.location < entries.count else { return nil }
      let row = (rows.location..<min(NSMaxRange(rows), entries.count)).first { !changing.contains($0) } ?? rows.location
      let rect = table.rect(ofRow: row)
      return Anchor(
        id: entries[row].id, offset: rect.minY - visible.minY, height: rect.height,
        reflow: SizeKey(version: 0, width: lane.width, zoom: layout?.zoom ?? 1))
    }

    /// Puts the anchor row back where it was. When the text reflowed (a zoom
    /// or a width change), the offset scales with the row's height, so the
    /// reader stays on the same part of a long reply. Streamed growth does not
    /// scale it: the part being read stays put.
    private func restore(_ anchor: Anchor) {
      guard let index = entries.firstIndex(where: { $0.id == anchor.id }) else { return }
      let rect = table.rect(ofRow: index)
      let reflowed = anchor.reflow != SizeKey(version: 0, width: lane.width, zoom: layout?.zoom ?? 1)
      scroll(to: rect.minY - (reflowed ? anchor.offset * rect.height / max(anchor.height, 1) : anchor.offset))
    }

    private func show(_ reveal: Reveal) {
      guard let index = entries.firstIndex(where: { $0.id == reveal.id }) else { return }
      let measured = measureViewport(around: max(0, index - 2))
      if !measured.isEmpty { noteHeights(measured) }
      guard let top = reveal.top else {
        scroll(to: table.rect(ofRow: index).midY - clip.bounds.height / 2)
        following = atBottom
        return
      }
      following = false
      let target = clip.constrainBoundsRect(
        NSRect(origin: NSPoint(x: 0, y: table.rect(ofRow: index).minY - top), size: clip.bounds.size)
      ).origin
      if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
        scroll(to: target.y)
      } else {
        NSAnimationContext.runAnimationGroup { context in
          context.duration = 0.3
          context.allowsImplicitAnimation = true
          clip.animator().setBoundsOrigin(target)
          scrollView.reflectScrolledClipView(clip)
        }
      }
    }

    private func checkTop() {
      guard !topRequested, entries.first?.id == TranscriptTable.loaderId, clip.bounds.minY < clip.bounds.height
      else { return }
      topRequested = true
      DispatchQueue.main.async { [weak self] in self?.reachedTop() }
    }

    @objc private func boundsChanged() {
      guard !adjusting, clip.bounds.origin != lastOrigin else { return }
      lastOrigin = clip.bounds.origin
      following = atBottom
      Debug.trace("scroll y \(Int(clip.bounds.minY)) height \(Int(table.frame.height)) following \(following)")
      refreshRail()
      checkTop()
      scheduleDrain()
    }

    @objc private func frameChanged() {
      adjusting = true
      defer { adjusting = false }
      let anchor = following ? nil : topAnchor()
      updateLane()
      if following { scrollToBottom() } else if let anchor { restore(anchor) }
      rail.frame.size.height = scrollView.bounds.height
      refreshRail()
      checkTop()
    }

    // MARK: Debug

    /// `T3_TRACE`: after a zoom, logs visible rows whose cached height, a
    /// fresh measurement, the row rect or the hosted view's frame disagree.
    private func auditSoon() {
      guard Debug.tracing else { return }
      for delay in [0.0, 0.6] {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.audit() }
      }
    }

    private func audit() {
      let rows = table.rows(in: clip.bounds)
      var mismatched = 0
      for row in rows.location..<min(NSMaxRange(rows), entries.count) {
        guard let cell = cells[entries[row].id], let height = cell.height else { continue }
        let fresh = cell.fittingHeight()
        let rect = table.rect(ofRow: row)
        let frame = cell.host.view.frame
        let spacing = layout?.spacing ?? 0
        guard
          abs(fresh - height) > 1 || abs(frame.height - height) > 1 || abs(rect.height - height - spacing) > 1
            || abs(cell.frame.height - rect.height) > 1 || frame.width != cell.lane.width || frame.minX != cell.lane.x
        else { continue }
        mismatched += 1
        Debug.trace(
          "zoom audit row \(row) \(entries[row].id.prefix(8)): height \(height) fresh \(fresh) ideal \(cell.host.preferredContentSize.height) rect \(rect.height) cell \(cell.frame.height) host \(frame) lane \(cell.lane)"
        )
      }
      Debug.trace("zoom audit: \(rows.length) visible, \(mismatched) mismatched, zoom \(layout?.zoom ?? 0)")
    }

    // MARK: NSTableView

    func numberOfRows(in tableView: NSTableView) -> Int { entries.count }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
      (cells[entries[row].id]?.height ?? estimatedHeight) + (layout?.spacing ?? 0)
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
      // Normally measured ahead by `drain`; a fast jump can still land on an estimate.
      let assumed = cells[entries[row].id]?.height ?? estimatedHeight
      let cell = cell(at: row)
      if stale.contains(cell.id) { configure(cell, entries[row]) }
      if cell.height != assumed { heightChanged(cell) }
      return cell
    }

    /// For rows not measured yet: the mean of those that are. Cached for one
    /// pass, since a reload asks it once per row.
    private var estimatedHeight: CGFloat {
      if let cachedEstimate { return cachedEstimate }
      var (sum, count) = (CGFloat(0), 0)
      for cell in cells.values { if let height = cell.height { sum += height; count += 1 } }
      let estimate = count == 0 ? Zoom.px(80) : (sum / CGFloat(count)).rounded()
      cachedEstimate = estimate
      DispatchQueue.main.async { [weak self] in self?.cachedEstimate = nil }
      return estimate
    }
    private var cachedEstimate: CGFloat?

    /// Measures the rows that fill the viewport, from the bottom when
    /// following, else around `anchor`, before the table lays them out.
    private func measureViewport(around anchor: Int?) -> IndexSet {
      guard !entries.isEmpty, lane.width > 1 else { return [] }
      let span = max(clip.bounds.height, 400) * 1.5
      var resized = IndexSet()
      func measure(_ index: Int) -> CGFloat {
        let entry = entries[index]
        if let cell = cells[entry.id], cell.height != nil, !stale.contains(entry.id) { return cell.height! }
        let created = cells[entry.id] == nil
        let cell = cell(at: index)
        if !created { configure(cell, entry) }
        resized.insert(index)
        return cell.height ?? 0
      }
      if let anchor, anchor < entries.count {
        var covered: CGFloat = 0
        var index = anchor
        while index < entries.count, covered < span { covered += measure(index); index += 1 }
        covered = 0
        index = anchor - 1
        while index >= 0, covered < span / 2 { covered += measure(index); index -= 1 }
      } else {
        var covered: CGFloat = 0
        var index = entries.count - 1
        while index >= 0, covered < span { covered += measure(index); index -= 1 }
      }
      return resized
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { false }
  }
}

private struct Anchor {
  let id: String
  let offset: CGFloat
  let height: CGFloat
  let reflow: SizeKey
}

private struct SizeKey: Equatable {
  let version: Int
  let width: CGFloat
  let zoom: CGFloat
}

/// One transcript row: a SwiftUI view in a hosting controller, kept per row
/// id so scrolling back to a row neither rebuilds it nor drops its state.
@MainActor private final class TranscriptCell: NSView {
  let id: String
  let host = NSHostingController(rootView: AnyView(EmptyView()))
  var version: Int?
  fileprivate var sizeKey: SizeKey?
  var lane = (x: CGFloat(0), width: CGFloat(0))
  private(set) var height: CGFloat?
  var resized: ((TranscriptCell) -> Void)?
  private var observation: NSKeyValueObservation?

  init(id: String) {
    self.id = id
    super.init(frame: .zero)
    host.sizingOptions = [.preferredContentSize]
    host.safeAreaRegions = []
    host.sceneBridgingOptions = []
    addSubview(host.view)
    observation = host.observe(\.preferredContentSize) { [weak self] host, _ in
      MainActor.assumeIsolated {
        guard let self, let height = self.height, abs(host.preferredContentSize.height - height) > 0.5 else { return }
        self.resized?(self)
      }
    }
  }

  @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  func fittingHeight() -> CGFloat {
    max(1, host.sizeThatFits(in: CGSize(width: lane.width, height: .greatestFiniteMagnitude)).height.rounded(.up))
  }

  /// Measures the row at the lane width. Returns whether the height changed.
  func measure() -> Bool {
    let next = fittingHeight()
    defer { height = next; needsLayout = true }
    return next != height
  }

  override func layout() {
    super.layout()
    host.view.frame = NSRect(x: lane.x, y: 0, width: lane.width, height: height ?? bounds.height)
  }
}

/// Hosted rows take clicks themselves; a plain table would refuse to let them
/// become first responder, which breaks text selection.
/// Responsive scrolling is off: AppKit's own deceleration feels heavier than
/// the system's momentum events, which Chromium follows and users compare to.
/// The main thread is idle while scrolling, so per-event updates stay smooth.
private final class TranscriptTableView: NSTableView {
  override class var isCompatibleWithResponsiveScrolling: Bool { false }
  override func validateProposedFirstResponder(_ responder: NSResponder, for event: NSEvent?) -> Bool { true }
}

/// Trackpad scrolling moves the content once per display frame, to where the
/// gesture was a moment earlier, interpolated between its events. Events and
/// frames both come at the display rate but out of phase, so moving on each
/// event repeated about one frame in ten and doubled others. Chromium
/// resamples the same way, and like it, momentum applies the system's deltas
/// as they are. Precise deltas never reach AppKit, so the edges do not bounce.
final class TranscriptScrollView: NSScrollView {
  /// Sampling this far behind the next frame keeps it between two events.
  private static let latency: TimeInterval = 0.0125
  /// Cumulative offset after each recent event.
  private var samples: [(time: TimeInterval, offset: CGFloat)] = []
  private var total: CGFloat = 0
  private var applied: CGFloat = 0
  private var remainder: CGFloat = 0
  private var link: CADisplayLink?

  override func scrollWheel(with event: NSEvent) {
    guard event.hasPreciseScrollingDeltas else { return super.scrollWheel(with: event) }
    if event.phase.contains(.began) || event.phase.contains(.mayBegin) {
      // Fingers down stop any glide still catching up.
      move(by: total - applied)
      applied = total
      samples.removeAll()
      if event.phase.contains(.began) { flashScrollers() }
    }
    guard event.scrollingDeltaY != 0 else { return }
    if samples.isEmpty || event.timestamp - samples[samples.count - 1].time > 0.05 {
      samples = [(event.timestamp - 1.0 / 120, total)]
    }
    total += event.scrollingDeltaY
    samples.append((event.timestamp, total))
    if samples.count > 16 { samples.removeFirst(samples.count - 16) }
    if link == nil {
      link = displayLink(target: self, selector: #selector(frame(_:)))
      link?.add(to: .main, forMode: .common)
    }
    link?.isPaused = false
  }

  @objc private func frame(_ link: CADisplayLink) {
    let time = link.targetTimestamp - Self.latency
    var target = total
    if let next = samples.firstIndex(where: { $0.time > time }) {
      if next == 0 {
        target = samples[0].offset
      } else {
        let (a, b) = (samples[next - 1], samples[next])
        target = a.offset + (b.offset - a.offset) * CGFloat((time - a.time) / (b.time - a.time))
      }
    }
    move(by: target - applied)
    applied = target
    if applied == total, let last = samples.last, link.timestamp - last.time > 0.1 {
      link.isPaused = true
      samples.removeAll()
    }
  }

  /// Positive deltas reveal earlier content, toward the top.
  private func move(by delta: CGFloat) {
    guard delta != 0 else { return }
    let scale = window?.backingScaleFactor ?? 2
    let exact = remainder - delta
    let step = (exact * scale).rounded() / scale
    remainder = exact - step
    guard step != 0 else { return }
    let clip = contentView
    let origin = NSPoint(x: clip.bounds.minX, y: clip.bounds.minY + step)
    clip.scroll(to: clip.constrainBoundsRect(NSRect(origin: origin, size: clip.bounds.size)).origin)
    reflectScrolledClipView(clip)
  }
}
