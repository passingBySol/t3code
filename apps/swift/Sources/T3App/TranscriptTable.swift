import AppKit
import SwiftUI
import T3Net

/// The chat transcript: an AppKit table whose rows host SwiftUI views.
///
/// SwiftUI's ScrollView moves its content once per input event, so on a 120 Hz
/// display some refreshes repeat the previous frame. NSScrollView with
/// responsive scrolling samples the gesture every refresh, as Chromium does.
/// Every row height is measured up front (one hosting controller per row,
/// cached by id), so the table knows its exact size and opens at the bottom
/// with real content instead of estimated gaps.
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
    var maxWidth: CGFloat
    var gutter: CGFloat
    var trailingInset: CGFloat
    var spacing: CGFloat
    var verticalPadding: CGFloat
    var zoom: CGFloat
  }

  /// Scrolls `id` to the center once per new `serial`.
  struct Reveal: Equatable {
    let id: String
    let serial: Int
  }

  static let loaderId = "transcript-loader"

  let entries: [Entry]
  let layout: Layout
  var reveal: Reveal?
  let connection: RpcConnection?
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
    let scrollView = NSScrollView()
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
      if next.layout != layout {
        layout = next.layout
        scrollView.contentInsets = NSEdgeInsets(
          top: next.layout.verticalPadding, left: 0, bottom: max(0, next.layout.verticalPadding - next.layout.spacing),
          right: 0)
        updateLane(force: true)
      }
      let oldIds = entries.map(\.id)
      entries = next.entries
      let ids = entries.map(\.id)
      let present = Set(ids)
      cells = cells.filter { present.contains($0.key) }
      var resized = IndexSet()
      for (index, entry) in entries.enumerated() {
        guard let cell = cells[entry.id], cell.version != entry.version else { continue }
        if configure(cell, entry) { resized.insert(index) }
      }
      if ids != oldIds {
        topRequested = false
        table.reloadData()
      } else if !resized.isEmpty {
        noteHeights(resized)
      }
      if following { scrollToBottom() } else if let anchor { restore(anchor) }
      if let reveal = next.reveal, reveal != self.reveal { center(reveal.id) }
      reveal = next.reveal
      checkTop()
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
      cell.version = entry.version
      cell.lane = lane
      cell.host.rootView = AnyView(
        entry.content()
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
    private func cellResized(_ cell: TranscriptCell) {
      guard resizePending.insert(cell.id).inserted else { return }
      DispatchQueue.main.async { [weak self] in
        guard let self else { return }
        resizePending.remove(cell.id)
        guard cells[cell.id] === cell, let index = entries.firstIndex(where: { $0.id == cell.id }), cell.measure()
        else { return }
        adjusting = true
        defer { adjusting = false }
        let anchor = following ? nil : topAnchor()
        noteHeights([index])
        if following { scrollToBottom() } else if let anchor { restore(anchor) }
      }
    }

    private func updateLane(force: Bool = false) {
      guard let layout else { return }
      let available = scrollView.contentView.bounds.width - layout.trailingInset
      let width = max(1, min(layout.maxWidth, available - 2 * layout.gutter)).rounded(.down)
      let next = (x: max(0, ((available - width) / 2).rounded()), width: width)
      guard force || next != lane else { return }
      let widthChanged = next.width != lane.width
      lane = next
      table.tableColumns.first?.width = scrollView.contentView.bounds.width
      var resized = IndexSet()
      for (index, entry) in entries.enumerated() {
        guard let cell = cells[entry.id] else { continue }
        if widthChanged || force {
          if configure(cell, entry) { resized.insert(index) }
        } else {
          cell.lane = lane
          cell.needsLayout = true
        }
      }
      if !resized.isEmpty { noteHeights(resized) }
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
    private func topAnchor() -> (id: String, offset: CGFloat)? {
      let visible = clip.bounds
      let rows = table.rows(in: visible)
      guard rows.length > 0, rows.location < entries.count else { return nil }
      return (entries[rows.location].id, table.rect(ofRow: rows.location).minY - visible.minY)
    }

    private func restore(_ anchor: (id: String, offset: CGFloat)) {
      guard let index = entries.firstIndex(where: { $0.id == anchor.id }) else { return }
      scroll(to: table.rect(ofRow: index).minY - anchor.offset)
    }

    private func center(_ id: String) {
      guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
      scroll(to: table.rect(ofRow: index).midY - clip.bounds.height / 2)
      following = atBottom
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
      checkTop()
    }

    @objc private func frameChanged() {
      adjusting = true
      defer { adjusting = false }
      let anchor = following ? nil : topAnchor()
      updateLane()
      if following { scrollToBottom() } else if let anchor { restore(anchor) }
      checkTop()
    }

    // MARK: NSTableView

    func numberOfRows(in tableView: NSTableView) -> Int { entries.count }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
      (cell(at: row).height ?? 1) + (layout?.spacing ?? 0)
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
      cell(at: row)
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { false }
  }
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

  /// Measures the row at the lane width. Returns whether the height changed.
  func measure() -> Bool {
    let size = host.sizeThatFits(in: CGSize(width: lane.width, height: .greatestFiniteMagnitude))
    let next = max(1, size.height.rounded(.up))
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
