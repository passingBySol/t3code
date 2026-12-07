import AppKit
import SwiftUI
import T3Core
import T3Net

/// The chat transcript as one text document in one `NSTextView`.
///
/// Messages, Markdown, code and tables are attributed text, so TextKit lays
/// the whole loaded window out exactly and AppKit scrolls it natively, with
/// no row heights to guess. The few interactive rows (dividers with actions,
/// command output, plans) are SwiftUI views floated over an attachment of
/// their measured size, and they scroll with the text as subviews.
struct TranscriptDocument: NSViewRepresentable {
  struct Segment {
    enum Body {
      case text((inout TranscriptTextBuilder) -> Void)
      case widget(() -> AnyView)
    }

    let id: String
    /// Changes whenever the segment would render differently.
    let version: Int
    let body: Body
    /// Shown under the message on hover and in its context menu.
    var actions: [MessageActionsBar.Action] = []
    var trailingActions = false
    /// Context menu items, after `actions`.
    var menu: [TranscriptMenuItem] = []
    /// The assistant message this text renders; a selection in it can be cited.
    var citeMessageId: String?
  }

  struct Layout: Equatable {
    var canvas: ChatCanvasMetrics
    var spacing: CGFloat
    var verticalPadding: CGFloat
    var zoom: CGFloat
    /// Room for the composer floating over the transcript's bottom edge.
    var bottomInset: CGFloat = 0
  }

  /// Scrolls `id` to the center once per new `serial`, or, with `top`, puts
  /// its top that far below the viewport's with an animation.
  struct Reveal: Equatable {
    let id: String
    let serial: Int
    var top: CGFloat?
  }

  /// Find-in-thread: rows with matches, and the active one.
  struct Find: Equatable {
    var query = ""
    var rows: Set<String> = []
    var active: String?
  }

  static let loaderId = "transcript-loader"

  let segments: [Segment]
  let layout: Layout
  var reveal: Reveal?
  var find = Find()
  let connection: RpcConnection?
  /// One per prompt in the loaded history, oldest first, for the prompt rail.
  var prompts: [PromptRailView.Item] = []
  var jump: (String) -> Void = { _ in }
  /// Whether the reader is at the latest message; the composer rests while they read back.
  var onFollowing: (Bool) -> Void = { _ in }
  /// Where a citation of this transcript points, and what takes it (the composer).
  var citeSource: (environmentId: String, threadId: String)?
  var onCite: (AssistantCitation) -> Void = { _ in }
  /// The reader neared the top while a loader segment is present.
  let reachedTop: () -> Void

  func makeCoordinator() -> Coordinator { Coordinator() }
  func makeNSView(context: Context) -> NSScrollView { context.coordinator.scrollView }
  func updateNSView(_ view: NSScrollView, context: Context) { context.coordinator.update(self) }

  /// Takes whatever SwiftUI offers; asking AppKit returns the text's current width.
  func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSScrollView, context: Context) -> CGSize? {
    CGSize(width: proposal.width ?? 0, height: proposal.height ?? 0)
  }

  /// One placed segment: its text length and what it was built from.
  private struct Placed {
    let id: String
    var version: Int
    var length: Int
    var widget: Bool
  }

  @MainActor final class Coordinator: NSObject, NSTextViewDelegate, NSLayoutManagerDelegate {
    let scrollView = NSScrollView()
    private let storage = NSTextStorage()
    private let layoutManager = NSLayoutManager()
    private let container = NSTextContainer()
    private let textView: TranscriptTextView
    private var placed: [Placed] = []
    /// Each placed segment's first character, in order.
    private var starts: [Int] = []
    private var links: [String: [String: () -> Void]] = [:]
    private var segmentsById: [String: Segment] = [:]
    private var widgets: [String: Widget] = [:]
    private var style: TranscriptStyle?
    private var layout: Layout?
    private var connection: RpcConnection?
    private var reachedTop: () -> Void = {}
    private var reveal: Reveal?
    private var find = Find()
    /// Pinned to the bottom: growth scrolls along. Only the reader's own
    /// scrolling changes it.
    private var following = true {
      didSet {
        guard following != oldValue else { return }
        let following = following
        DispatchQueue.main.async { [weak self] in self?.onFollowing(following) }
      }
    }
    private var onFollowing: (Bool) -> Void = { _ in }
    private var citeSource: (environmentId: String, threadId: String)?
    private var onCite: (AssistantCitation) -> Void = { _ in }
    private let citeButton = NSHostingView(rootView: CiteButton(action: {}))
    private var pendingCitation: AssistantCitation?
    /// Set while this coordinator moves content, so the bounds observer does
    /// not mistake it for the reader scrolling.
    private var adjusting = false
    private var topRequested = false
    private var restyleScheduled = false
    private let rail = PromptRailView()
    private var promptIds: [String] = []
    private var railRows: [Int] = []
    private var visibleRows: NSRange?
    private let actionsBar = NSHostingView(rootView: MessageActionsBar(actions: [], visible: false))
    private var hovered: String?

    override init() {
      storage.addLayoutManager(layoutManager)
      layoutManager.addTextContainer(container)
      layoutManager.allowsNonContiguousLayout = false
      container.lineFragmentPadding = 0
      container.widthTracksTextView = false
      container.heightTracksTextView = false
      textView = TranscriptTextView(frame: .zero, textContainer: container)
      super.init()
      layoutManager.delegate = self
      textView.delegate = self
      textView.isEditable = false
      textView.isSelectable = true
      textView.isRichText = true
      textView.drawsBackground = false
      textView.allowsUndo = false
      textView.usesFindBar = false
      textView.isVerticallyResizable = true
      textView.isHorizontallyResizable = false
      textView.autoresizingMask = [.width]
      textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
      textView.linkTextAttributes = [.cursor: NSCursor.pointingHand]
      textView.textContainerInset = .zero
      textView.hover = { [weak self] point in self?.hover(at: point) }
      textView.extraMenu = { [weak self] point in self?.menuItems(at: point) ?? [] }
      actionsBar.isHidden = true
      textView.addSubview(actionsBar)
      citeButton.isHidden = true
      citeButton.rootView = CiteButton { [weak self] in self?.cite() }
      textView.addSubview(citeButton)
      textView.selectionSettled = { [weak self] in self?.updateCiteButton() }

      scrollView.documentView = textView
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

    // MARK: Update

    func update(_ next: TranscriptDocument) {
      reachedTop = next.reachedTop
      onFollowing = next.onFollowing
      citeSource = next.citeSource
      onCite = next.onCite
      connection = next.connection
      rail.select = next.jump
      if next.layout != layout {
        layout = next.layout
        adjusting = true
        defer { adjusting = false }
        scrollView.contentInsets = NSEdgeInsets(
          top: next.layout.verticalPadding, left: 0,
          bottom: max(0, next.layout.verticalPadding - next.layout.spacing) + next.layout.bottomInset,
          right: 0)
      }
      segmentsById = Dictionary(next.segments.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
      adjusting = true
      let restyled = applyLane()
      adjusting = false
      apply(next.segments, rebuildAll: restyled)
      if let reveal = next.reveal, reveal != self.reveal { show(reveal) }
      reveal = next.reveal
      if next.find != find || restyled {
        find = next.find
        highlightMatches()
      }
      let promptIds = next.prompts.map(\.id)
      if promptIds != self.promptIds || railRows.count != promptIds.count {
        self.promptIds = promptIds
        let index = Dictionary(placed.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
        railRows = promptIds.map { index[$0] ?? -1 }
        visibleRows = nil
      }
      updateRail(next.prompts)
      checkTop()
    }

    /// Replaces only the segments whose id or version changed, keeping the
    /// reader's place (or the bottom, when following).
    private func apply(_ segments: [Segment], rebuildAll: Bool) {
      guard let style else { return }
      let oldIds = placed.map(\.id)
      let newIds = segments.map(\.id)
      let unchanged =
        !rebuildAll && oldIds == newIds && zip(placed, segments).allSatisfy { $0.version == $1.version }
      guard !unchanged else { return }
      adjusting = true
      defer { adjusting = false }
      let anchor = following ? nil : topAnchor()
      var prefix = 0
      while prefix < min(oldIds.count, newIds.count), oldIds[prefix] == newIds[prefix] { prefix += 1 }
      var suffix = 0
      while suffix < min(oldIds.count, newIds.count) - prefix,
        oldIds[oldIds.count - 1 - suffix] == newIds[newIds.count - 1 - suffix]
      {
        suffix += 1
      }
      storage.beginEditing()
      var next = placed
      // Last to first, so each edit leaves the offsets before it valid.
      for offset in 0..<suffix {
        let old = placed.count - 1 - offset
        replace(old, with: segments[newIds.count - 1 - offset], style: style, force: rebuildAll, in: &next)
      }
      let middleOld = prefix..<(placed.count - suffix)
      let start = middleOld.lowerBound < starts.count ? starts[middleOld.lowerBound] : storage.length
      let length = middleOld.reduce(0) { $0 + placed[$1].length }
      let built = NSMutableAttributedString()
      var middle: [Placed] = []
      for segment in segments[prefix..<(newIds.count - suffix)] {
        let text = render(segment, style: style)
        built.append(text)
        middle.append(Placed(id: segment.id, version: segment.version, length: text.length, widget: isWidget(segment)))
      }
      storage.replaceCharacters(in: NSRange(location: start, length: length), with: built)
      next.replaceSubrange(middleOld, with: middle)
      for index in stride(from: prefix - 1, through: 0, by: -1) {
        replace(index, with: segments[index], style: style, force: rebuildAll, in: &next)
      }
      storage.endEditing()
      placed = next
      reindex()
      let present = Set(newIds)
      for (id, widget) in widgets where !present.contains(id) {
        widget.host.view.removeFromSuperview()
        widgets[id] = nil
      }
      links = links.filter { present.contains($0.key) }
      if oldIds != newIds { topRequested = false }
      relayout(keeping: anchor)
    }

    /// Re-renders placed segment `index` in place if `segment` differs.
    private func replace(_ index: Int, with segment: Segment, style: TranscriptStyle, force: Bool, in next: inout [Placed]) {
      guard force || placed[index].version != segment.version else { return }
      let range = NSRange(location: starts[index], length: placed[index].length)
      if isWidget(segment), placed[index].widget {
        // The attachment stays; only the hosted view and its size change.
        configureWidget(segment, style: style)
        layoutManager.invalidateLayout(forCharacterRange: NSRange(location: range.location, length: 1), actualCharacterRange: nil)
        next[index].version = segment.version
        return
      }
      let text = render(segment, style: style)
      storage.replaceCharacters(in: range, with: text)
      next[index] = Placed(id: segment.id, version: segment.version, length: text.length, widget: isWidget(segment))
    }

    private func isWidget(_ segment: Segment) -> Bool {
      if case .widget = segment.body { return true }
      return false
    }

    private func render(_ segment: Segment, style: TranscriptStyle) -> NSAttributedString {
      let spacing = layout?.spacing ?? 0
      switch segment.body {
      case .text(let build):
        var builder = TranscriptTextBuilder(style: style, id: segment.id)
        build(&builder)
        // The hover actions sit in the gap under a message.
        builder.space(segment.actions.isEmpty ? spacing : spacing + style.px(28))
        links[segment.id] = builder.links
        return builder.text
      case .widget:
        let widget = configureWidget(segment, style: style)
        let text = NSMutableAttributedString(attachment: widget.attachment)
        text.addAttribute(.font, value: style.font(1), range: NSRange(location: 0, length: text.length))
        text.append(NSAttributedString(string: "\n", attributes: [.font: style.font(1)]))
        var builder = TranscriptTextBuilder(style: style, id: segment.id)
        builder.space(spacing)
        text.append(builder.text)
        return text
      }
    }

    private func reindex() {
      starts = []
      starts.reserveCapacity(placed.count)
      var offset = 0
      for segment in placed {
        starts.append(offset)
        offset += segment.length
      }
    }

    /// Lays out the whole document, places the widgets and restores the view.
    private func relayout(keeping anchor: Anchor?) {
      adjusting = true
      defer { adjusting = false }
      layoutManager.ensureLayout(for: container)
      textView.sizeToFit()
      placeWidgets()
      if following { scrollToBottom() } else if let anchor { restore(anchor) }
      refreshRail()
      updateHoverBar()
    }

    // MARK: Lane

    /// Sizes the text to the lane. Returns whether the style changed, which
    /// rebuilds every segment.
    @discardableResult private func applyLane() -> Bool {
      guard let layout else { return false }
      let clip = scrollView.contentView.bounds
      let lane = layout.canvas.lane(width: clip.width)
      textView.frame.size.width = clip.width
      textView.textContainerInset = NSSize(width: lane.x, height: 0)
      container.size = NSSize(width: max(lane.width, 1), height: .greatestFiniteMagnitude)
      let next = TranscriptStyle(laneWidth: lane.width, zoom: layout.zoom, theme: ThemeStore.shared.selectedId)
      guard next != style else { return false }
      // A live resize reflows the text as it is; bubbles and widgets catch up when it settles.
      if style != nil, next.zoom == style?.zoom, next.theme == style?.theme, scrollView.inLiveResize {
        scheduleRestyle()
        return false
      }
      style = next
      return true
    }

    private func scheduleRestyle() {
      guard !restyleScheduled else { return }
      restyleScheduled = true
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
        guard let self else { return }
        restyleScheduled = false
        if scrollView.inLiveResize { return scheduleRestyle() }
        adjusting = true
        let restyled = applyLane()
        adjusting = false
        guard restyled else { return }
        apply(placed.compactMap { self.segmentsById[$0.id] }, rebuildAll: true)
        highlightMatches()
      }
    }

    // MARK: Widgets

    @discardableResult private func configureWidget(_ segment: Segment, style: TranscriptStyle) -> Widget {
      guard case .widget(let content) = segment.body else { fatalError("not a widget") }
      let widget = widgets[segment.id] ?? Widget()
      if widgets[segment.id] == nil {
        widgets[segment.id] = widget
        widget.resized = { [weak self] widget in self?.widgetResized(widget) }
        textView.addSubview(widget.host.view, positioned: .below, relativeTo: actionsBar)
      }
      widget.host.rootView = AnyView(
        WidgetHover { content() }
          .id(style.zoom)
          .frame(width: style.laneWidth, alignment: .leading)
          .fixedSize(horizontal: false, vertical: true)
          .font(Theme.Text.sm)
          .environment(\.rpcConnection, connection))
      widget.measure(width: style.laneWidth)
      return widget
    }

    private func widgetResized(_ widget: Widget) {
      DispatchQueue.main.async { [weak self] in
        guard let self, let style, let index = placed.firstIndex(where: { self.widgets[$0.id] === widget }),
          widget.measure(width: style.laneWidth)
        else { return }
        let anchor = following ? nil : topAnchor()
        layoutManager.invalidateLayout(forCharacterRange: NSRange(location: starts[index], length: 1), actualCharacterRange: nil)
        relayout(keeping: anchor)
      }
    }

    private func placeWidgets() {
      for (index, segment) in placed.enumerated() where segment.widget {
        guard let widget = widgets[segment.id] else { continue }
        let glyph = layoutManager.glyphIndexForCharacter(at: starts[index])
        let line = layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
        let origin = textView.textContainerOrigin
        widget.host.view.frame = NSRect(
          x: origin.x, y: origin.y + line.minY, width: widget.cell.size.width, height: widget.cell.size.height)
      }
    }

    // MARK: Geometry

    // MARK: Citations

    /// AssistantSelectionToolbar: a settled selection inside one assistant
    /// message offers "Cite" under its last line.
    func textViewDidChangeSelection(_ notification: Notification) {
      // A drag shows the button once the mouse is up (`selectionSettled`).
      if NSApp.currentEvent?.type == .leftMouseDragged || NSApp.currentEvent?.type == .leftMouseDown {
        citeButton.isHidden = true
        return
      }
      updateCiteButton()
    }

    private func updateCiteButton() {
      pendingCitation = citation(for: textView.selectedRange())
      guard pendingCitation != nil else {
        citeButton.isHidden = true
        return
      }
      let selection = textView.selectedRange()
      let last = layoutManager.glyphRange(forCharacterRange: NSRange(location: NSMaxRange(selection) - 1, length: 1), actualCharacterRange: nil)
      let rect = layoutManager.boundingRect(forGlyphRange: last, in: container)
        .offsetBy(dx: textView.textContainerOrigin.x, dy: textView.textContainerOrigin.y)
      let size = citeButton.fittingSize
      let x = min(max(rect.maxX - size.width / 2, 0), textView.bounds.width - size.width)
      citeButton.frame = NSRect(origin: NSPoint(x: x, y: rect.maxY + 6), size: size)
      citeButton.isHidden = false
    }

    private func citation(for selection: NSRange) -> AssistantCitation? {
      guard let source = citeSource, selection.length > 0, let index = segmentIndex(atCharacter: selection.location),
        let messageId = segmentsById[placed[index].id]?.citeMessageId
      else { return nil }
      let start = starts[index]
      let end = start + placed[index].length
      guard NSMaxRange(selection) <= end else { return nil }
      let string = storage.string as NSString
      let text = string.substring(with: selection)
      guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, text.utf16.count <= AssistantCitation.maxText
      else { return nil }
      let before = max(start, selection.location - AssistantCitation.context)
      let after = min(end, NSMaxRange(selection) + AssistantCitation.context)
      return AssistantCitation(
        environmentId: source.environmentId, threadId: source.threadId, messageId: messageId, text: text,
        start: selection.location - start, end: NSMaxRange(selection) - start,
        prefix: string.substring(with: NSRange(location: before, length: selection.location - before)),
        suffix: string.substring(with: NSRange(location: NSMaxRange(selection), length: after - NSMaxRange(selection))))
    }

    private func cite() {
      guard let citation = pendingCitation else { return }
      onCite(citation)
      textView.setSelectedRange(NSRange(location: NSMaxRange(textView.selectedRange()), length: 0))
      citeButton.isHidden = true
    }


    private func segmentIndex(atCharacter character: Int) -> Int? {
      guard !starts.isEmpty else { return nil }
      var (low, high) = (0, starts.count - 1)
      while low < high {
        let middle = (low + high + 1) / 2
        if starts[middle] <= character { low = middle } else { high = middle - 1 }
      }
      return low
    }

    private func segmentIndex(at point: NSPoint) -> Int? {
      guard storage.length > 0 else { return nil }
      let origin = textView.textContainerOrigin
      let local = NSPoint(x: point.x - origin.x, y: point.y - origin.y)
      let glyph = layoutManager.glyphIndex(for: local, in: container)
      return segmentIndex(atCharacter: layoutManager.characterIndexForGlyph(at: glyph))
    }

    /// The segment's rect in text view coordinates, including its spacing.
    private func rect(ofSegment index: Int) -> NSRect {
      let range = layoutManager.glyphRange(
        forCharacterRange: NSRange(location: starts[index], length: placed[index].length), actualCharacterRange: nil)
      var rect = layoutManager.boundingRect(forGlyphRange: range, in: container)
      rect.origin.x += textView.textContainerOrigin.x
      rect.origin.y += textView.textContainerOrigin.y
      return rect
    }

    // MARK: Scrolling

    private var clip: NSClipView { scrollView.contentView }

    private var atBottom: Bool {
      clip.bounds.maxY >= textView.frame.height + scrollView.contentInsets.bottom - 48
    }

    private func scroll(to y: CGFloat) {
      clip.scroll(to: clip.constrainBoundsRect(NSRect(origin: NSPoint(x: 0, y: y), size: clip.bounds.size)).origin)
      scrollView.reflectScrolledClipView(clip)
    }

    private func scrollToBottom() {
      scroll(to: textView.frame.height + scrollView.contentInsets.bottom - clip.bounds.height)
    }

    private struct Anchor {
      let id: String
      let offset: CGFloat
      let height: CGFloat
      let style: TranscriptStyle?
    }

    /// The first segment in view and how far the viewport's top sits into it.
    private func topAnchor() -> Anchor? {
      let top = clip.bounds.minY
      guard let index = segmentIndex(at: NSPoint(x: textView.textContainerOrigin.x + 1, y: max(top, 0))) else {
        return nil
      }
      let rect = rect(ofSegment: index)
      return Anchor(id: placed[index].id, offset: top - rect.minY, height: rect.height, style: style)
    }

    /// Puts the anchor segment back where it was. After a reflow (zoom or
    /// width), the offset scales with the segment's height.
    private func restore(_ anchor: Anchor) {
      guard let index = placed.firstIndex(where: { $0.id == anchor.id }) else { return }
      let rect = rect(ofSegment: index)
      let offset = anchor.style == style ? anchor.offset : anchor.offset * rect.height / max(anchor.height, 1)
      scroll(to: rect.minY + offset)
    }

    private func show(_ reveal: Reveal) {
      guard let index = placed.firstIndex(where: { $0.id == reveal.id }) else { return }
      let rect = rect(ofSegment: index)
      guard let top = reveal.top else {
        adjusting = true
        scroll(to: rect.midY - clip.bounds.height / 2)
        adjusting = false
        following = atBottom
        return
      }
      following = false
      let target = clip.constrainBoundsRect(
        NSRect(origin: NSPoint(x: 0, y: rect.minY - top), size: clip.bounds.size)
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
      guard !topRequested, placed.first?.id == TranscriptDocument.loaderId, clip.bounds.minY < clip.bounds.height
      else { return }
      topRequested = true
      DispatchQueue.main.async { [weak self] in self?.reachedTop() }
    }

    @objc private func boundsChanged() {
      guard !adjusting else { return }
      following = atBottom
      refreshRail()
      checkTop()
    }

    @objc private func frameChanged() {
      let anchor = following ? nil : topAnchor()
      adjusting = true
      let restyled = applyLane()
      adjusting = false
      if restyled {
        apply(placed.compactMap { segmentsById[$0.id] }, rebuildAll: true)
        highlightMatches()
      } else {
        relayout(keeping: anchor)
      }
      rail.frame.size.height = scrollView.bounds.height
      refreshRail()
      checkTop()
    }

    // MARK: Find

    /// Tints the query in matching segments, more strongly in the active one.
    private func highlightMatches() {
      let whole = NSRange(location: 0, length: storage.length)
      layoutManager.removeTemporaryAttribute(.backgroundColor, forCharacterRange: whole)
      let query = find.query
      guard !query.isEmpty else { return }
      let string = storage.string as NSString
      for (index, segment) in placed.enumerated() where find.rows.contains(segment.id) && !segment.widget {
        let color = NSColor.orange.withAlphaComponent(segment.id == find.active ? 0.55 : 0.3)
        let end = starts[index] + segment.length
        var from = starts[index]
        while from < end {
          let found = string.range(
            of: query, options: [.caseInsensitive, .diacriticInsensitive], range: NSRange(location: from, length: end - from))
          guard found.location != NSNotFound, found.length > 0 else { break }
          layoutManager.addTemporaryAttribute(.backgroundColor, value: color, forCharacterRange: found)
          from = NSMaxRange(found)
        }
      }
    }

    // MARK: Hover actions

    private func hover(at point: NSPoint?) {
      let id = point.flatMap { segmentIndex(at: $0) }.map { placed[$0].id }
      guard id != hovered else { return }
      hovered = id
      updateHoverBar()
    }

    private func updateHoverBar() {
      guard let id = hovered, let segment = segmentsById[id], !segment.actions.isEmpty,
        let index = placed.firstIndex(where: { $0.id == id }), let style
      else {
        actionsBar.isHidden = true
        return
      }
      let rect = rect(ofSegment: index)
      let height = style.px(24)
      let gap = (layout?.spacing ?? 0) + style.px(28)
      actionsBar.rootView = MessageActionsBar(
        actions: segment.actions, visible: true, alignment: segment.trailingActions ? .trailing : .leading)
      actionsBar.frame = NSRect(
        x: textView.textContainerOrigin.x, y: rect.maxY - gap + style.px(2), width: style.laneWidth, height: height)
      actionsBar.isHidden = false
    }

    private func menuItems(at point: NSPoint) -> [NSMenuItem] {
      guard let index = segmentIndex(at: point), let segment = segmentsById[placed[index].id] else { return [] }
      let entries =
        segment.actions.map { action in TranscriptMenuItem(title: action.label, run: action.run) } + segment.menu
      return entries.map(MenuAction.item)
    }

    // MARK: Links

    func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
      guard let url = link as? URL ?? (link as? String).flatMap(URL.init(string:)),
        url.scheme == TranscriptTextBuilder.scheme
      else { return false }
      let path = url.pathComponents
      if path.count == 3, let action = links[path[1]]?[path[2]] { action() }
      return true
    }

    // MARK: Prompt rail

    private func updateRail(_ prompts: [PromptRailView.Item]) {
      guard let layout, let style else { return }
      rail.frame = NSRect(x: 0, y: 0, width: Zoom.px(376), height: scrollView.bounds.height)
      rail.canvasHeight = layout.canvas.height
      let (viewport, content) = (scrollView.bounds.width / layout.zoom, style.laneWidth / layout.zoom)
      rail.update(
        items: prompts, rows: railRows,
        hitStripWidth: PromptRail.hitStripWidth(viewportWidth: viewport, contentWidth: content), zoom: layout.zoom)
      refreshRail()
    }

    /// Hands the rail the segments in view when they change.
    private func refreshRail() {
      let bounds = clip.bounds
      guard let first = segmentIndex(at: NSPoint(x: textView.textContainerOrigin.x + 1, y: max(bounds.minY, 0))),
        let last = segmentIndex(at: NSPoint(x: textView.textContainerOrigin.x + 1, y: max(bounds.maxY - 1, 0)))
      else { return }
      let rows = NSRange(location: first, length: last - first + 1)
      guard rows != visibleRows else { return }
      visibleRows = rows
      rail.setVisible(first...last)
    }
  }
}

/// The transcript's text view: reports the segment under the pointer and
/// adds the segment's actions to its context menu.
final class TranscriptTextView: NSTextView {
  var hover: (NSPoint?) -> Void = { _ in }
  var extraMenu: (NSPoint) -> [NSMenuItem] = { _ in [] }
  /// After a drag selection ends: NSTextView tracks the drag inside `mouseDown`.
  var selectionSettled: () -> Void = {}
  private var tracking: NSTrackingArea?

  override func mouseDown(with event: NSEvent) {
    super.mouseDown(with: event)
    selectionSettled()
  }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let tracking { removeTrackingArea(tracking) }
    let area = NSTrackingArea(
      rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self)
    addTrackingArea(area)
    tracking = area
  }

  /// A panel floating over the text (the composer, the details panel) covers it:
  /// AppKit still finds this view's I-beam under it, so the cursor turns back to an arrow.
  private func covered(_ event: NSEvent) -> Bool {
    guard let root = window?.contentView?.superview, let hit = root.hitTest(root.convert(event.locationInWindow, from: nil))
    else { return false }
    return !(hit === self || hit.isDescendant(of: self))
  }

  override func mouseMoved(with event: NSEvent) {
    if covered(event) {
      NSCursor.arrow.set()
      hover(nil)
      return
    }
    super.mouseMoved(with: event)
    hover(convert(event.locationInWindow, from: nil))
  }

  override func cursorUpdate(with event: NSEvent) {
    if covered(event) { NSCursor.arrow.set() } else { super.cursorUpdate(with: event) }
  }

  override func mouseExited(with event: NSEvent) {
    super.mouseExited(with: event)
    hover(nil)
  }

  override func menu(for event: NSEvent) -> NSMenu? {
    let menu = super.menu(for: event) ?? NSMenu()
    let items = extraMenu(convert(event.locationInWindow, from: nil))
    guard !items.isEmpty else { return menu }
    menu.insertItem(.separator(), at: 0)
    for item in items.reversed() { menu.insertItem(item, at: 0) }
    return menu
  }
}

/// Runs a closure from an `NSMenuItem`.
@MainActor private final class MenuAction: NSObject {
  let run: () -> Void
  init(_ run: @escaping () -> Void) { self.run = run }
  @objc func runAction() { run() }

  static func item(_ entry: TranscriptMenuItem) -> NSMenuItem {
    let action = MenuAction(entry.run)
    let item = NSMenuItem(title: entry.title, action: #selector(runAction), keyEquivalent: "")
    item.target = action
    item.representedObject = action
    return item
  }
}

/// A SwiftUI row floated over its attachment in the text.
@MainActor private final class Widget {
  let host = NSHostingController(rootView: AnyView(EmptyView()))
  let cell = WidgetCell()
  let attachment = NSTextAttachment()
  var resized: ((Widget) -> Void)?
  private var observation: NSKeyValueObservation?

  init() {
    attachment.attachmentCell = cell
    host.sizingOptions = [.preferredContentSize]
    host.safeAreaRegions = []
    host.sceneBridgingOptions = []
    observation = host.observe(\.preferredContentSize) { [weak self] host, _ in
      MainActor.assumeIsolated {
        guard let self, abs(host.preferredContentSize.height - self.cell.size.height) > 0.5 else { return }
        self.resized?(self)
      }
    }
  }

  /// Measures the view at `width`. Returns whether its size changed.
  @discardableResult func measure(width: CGFloat) -> Bool {
    let height = max(1, host.sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude)).height.rounded(.up))
    let size = NSSize(width: width, height: height)
    guard size != cell.size else { return false }
    cell.size = size
    return true
  }
}

/// Reserves a widget's space in the text; the widget's own view draws it.
private final class WidgetCell: NSTextAttachmentCell {
  var size = NSSize.zero
  override func cellSize() -> NSSize { size }
  override func cellBaselineOffset() -> NSPoint { .zero }
  override func draw(withFrame cellFrame: NSRect, in controlView: NSView?) {}
  override func draw(withFrame cellFrame: NSRect, in controlView: NSView?, characterIndex charIndex: Int, layoutManager: NSLayoutManager) {}
  override func wantsToTrackMouse() -> Bool { false }
}

/// Tooltips and text selection only for the widget under the pointer: each
/// costs AppKit work on every scrolled frame.
private struct WidgetHover<Content: View>: View {
  @ViewBuilder let content: () -> Content
  @State private var hovered = false

  var body: some View {
    content()
      .environment(\.transcriptSelectable, hovered)
      .environment(\.transcriptRowHovered, hovered)
      .onHover { hovered = $0 }
  }
}

/// The "Cite" chip a selection in an assistant message offers.
private struct CiteButton: View {
  let action: () -> Void

  var body: some View {
    Button(action: action) {
      Label("Cite", systemImage: "quote.opening").font(.scaled(12, weight: .medium))
        .padding(.horizontal, Zoom.px(10)).padding(.vertical, Zoom.px(5))
        .glassCard(cornerRadius: Zoom.px(8))
    }
    .buttonStyle(.plain)
    .help("Cite selection in composer")
  }
}
