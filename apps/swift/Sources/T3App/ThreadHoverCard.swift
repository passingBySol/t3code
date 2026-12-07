import AppKit
import SwiftUI
import T3Core

/// What Sidebar.tsx `SidebarThreadTooltip` shows for one thread.
struct ThreadHoverCardInfo: Equatable {
  struct PullRequest: Equatable {
    let number: Int
    let title: String
    let state: String?
  }

  let title: String
  let project: String?
  let environment: String
  let branch: String?
  let model: String?
  let driver: String?
  let pullRequests: [PullRequest]

  /// Read from the shell snapshot only when a card opens, so rows stay small.
  @MainActor init(_ row: ThreadRow, model: AppModel, environmentLabel: String) {
    let thread = model.snapshot?["threads"]?.array?.first { $0.id == row.threadId }
    title = row.title
    project = row.projectId.flatMap { model.project($0)?["title"]?.string }
    environment = environmentLabel
    branch = row.branch
    let selection = ComposerSettings(
      modelSelection: thread?["modelSelection"] ?? .null, runtimeMode: "", interactionMode: "")
    let instanceId = thread?["runtime"]?["providerInstanceId"]?.string ?? selection.instanceId
    let provider = model.providers.first { $0.id == instanceId }
    driver = provider?.driver
    self.model = selection.model.isEmpty ? nil : selection.label(in: model.providers)
    pullRequests = (thread?["pullRequests"]?.array ?? [])
      .filter { $0["source"]?.string != "stack-dismissed" }
      .compactMap { link in
        guard let number = link["number"]?.int else { return nil }
        let snapshot = link["snapshot"]
        let draft = snapshot?["isDraft"]?.bool == true && snapshot?["state"]?.string == "open"
        return PullRequest(
          number: number, title: snapshot?["title"]?.string ?? link["repository"]?.string ?? "",
          state: draft ? "draft" : snapshot?["state"]?.string)
      }
  }
}

/// ThreadHoverCard.tsx's content on a native material card.
struct ThreadHoverCardView: View {
  let info: ThreadHoverCardInfo

  var body: some View {
    VStack(alignment: .leading, spacing: Zoom.px(8)) {
      Text(info.title).font(.scaled(12, weight: .medium)).foregroundStyle(Theme.foreground).lineLimit(1)
      VStack(alignment: .leading, spacing: Zoom.px(6)) {
        if let project = info.project {
          line(project) { ProjectMonogram(name: project).scaleEffect(0.75) }
        }
        line(info.environment) { Image(systemName: "laptopcomputer") }
        if let branch = info.branch {
          line(branch, truncation: .middle) { Image(systemName: "arrow.triangle.branch") }
        }
        if let model = info.model {
          line(model) { ProviderMarkView(driver: info.driver ?? "").grayscale(1).opacity(0.6) }
        }
      }
      .padding(.leading, Zoom.px(2))
      if !info.pullRequests.isEmpty {
        VStack(alignment: .leading, spacing: Zoom.px(4)) {
          ForEach(info.pullRequests, id: \.number) { pull in
            HStack(spacing: Zoom.px(8)) {
              Image(systemName: pull.state == "merged" ? "arrow.triangle.merge" : "arrow.triangle.pull")
                .font(.scaled(10))
                .foregroundStyle(PullRequestBadge.color(pull.state))
                .frame(width: Zoom.px(12))
              Text(verbatim: "#\(pull.number)").font(.scaled(12, design: .monospaced)).monospacedDigit()
              Text(pull.title).foregroundStyle(Theme.foreground.opacity(0.75)).lineLimit(1)
            }
          }
        }
        .padding(.top, Zoom.px(8))
        .padding(.leading, Zoom.px(2))
        .overlay(alignment: .top) { Rectangle().fill(Theme.border.opacity(0.6)).frame(height: 1) }
      }
    }
    .font(Theme.Text.xs)
    .foregroundStyle(Theme.mutedForeground)
    .modifier(CardSurface())
  }

  /// The web's `max-w-80`: the card fits its content up to this width.
  static var maxWidth: CGFloat { Zoom.px(320) }


  private func line(
    _ text: String, truncation: Text.TruncationMode = .tail, @ViewBuilder icon: () -> some View
  ) -> some View {
    HStack(spacing: Zoom.px(8)) {
      icon().font(.scaled(10)).frame(width: Zoom.px(12), height: Zoom.px(12))
      Text(text).foregroundStyle(Theme.foreground.opacity(0.75)).lineLimit(1).truncationMode(truncation)
    }
  }
}

/// Liquid Glass where the system has it, as Control Center's panels; the
/// regular material card before macOS 26.
private struct CardSurface: ViewModifier {
  func body(content: Content) -> some View {
    if #available(macOS 26, *) {
      content.padding(.horizontal, Zoom.px(16)).padding(.vertical, Zoom.px(14))
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: Zoom.px(20), style: .continuous))
    } else {
      let shape = RoundedRectangle(cornerRadius: Theme.radius, style: .continuous)
      content.padding(Zoom.px(12)).background(.regularMaterial, in: shape).overlay(shape.strokeBorder(.separator))
    }
  }
}

/// The one card the sidebar shows, in a borderless child window so it can
/// overhang the sidebar column. It opens once the pointer rests on a row for
/// 50ms (the web waits 150ms; the user asked for less), closes as soon as the
/// pointer leaves, and, like the web tooltip group's 400ms `timeout`, opens
/// at once on the next row while one was just showing. Scrolling, pressing,
/// a menu, a sheet or the window losing focus closes it until the pointer
/// moves on to another row.
@MainActor final class ThreadHoverCard {
  private static let restDelay = Duration.milliseconds(50)
  private static let instantWindow = Duration.milliseconds(400)

  private var panel: NSPanel?
  private var host: NSHostingController<ThreadHoverCardView>?
  private var opening: Task<Void, Never>?
  private var closing: Task<Void, Never>?
  private var hovered: String?
  private var shown: String?
  private var closedAt: ContinuousClock.Instant?
  /// Where the pointer was, and the row it was on, when a scroll or press closed the card.
  private var frozenAt: NSPoint?
  private var frozenRow: String?
  private var monitor: Any?
  private var observers: [NSObjectProtocol] = []
  /// The rows' width, which the card's leading edge sits beyond.
  var rowWidth: CGFloat = 0

  /// The pointer is at `location` (row-local, from the top left) on `row`.
  func hover(_ row: String, at location: CGPoint, info: @escaping () -> ThreadHoverCardInfo?) {
    installMonitor()
    // Rows under a sheet, a dialog or another app still report hover.
    guard let key = NSApp.keyWindow, key.attachedSheet == nil, key.sheetParent == nil else { return }
    let pointer = NSEvent.mouseLocation
    if NSEvent.pressedMouseButtons != 0 { return }
    if row == frozenRow || pointer == frozenAt { return }
    (frozenAt, frozenRow) = (nil, nil)
    closing?.cancel()
    closing = nil
    guard row != hovered else { return }
    hovered = row
    opening?.cancel()
    let window = NSApp.currentEvent?.window
    let top = pointer.y + location.y
    let leading = pointer.x - location.x + rowWidth + Zoom.px(4)
    let show = { [weak self] in
      guard let self, self.hovered == row, let info = info() else { return }
      self.show(row, info: info, leading: leading, top: top, in: window)
    }
    let recent = shown != nil || closedAt.map { ContinuousClock.now - $0 < Self.instantWindow } == true
    if recent {
      show()
    } else {
      opening = Task { @MainActor in
        try? await Task.sleep(for: Self.restDelay)
        if !Task.isCancelled { show() }
      }
    }
  }

  /// Leaving one row is usually entering the next in the same event, so the
  /// close waits a turn and the window is not ordered out and back in.
  func leave(_ row: String) {
    if frozenRow == row { frozenRow = nil }
    guard hovered == row else { return }
    hovered = nil
    opening?.cancel()
    closing = Task { @MainActor [weak self] in
      await Task.yield()
      if !Task.isCancelled { self?.hide() }
    }
  }

  func hide() {
    opening?.cancel()
    hovered = nil
    guard shown != nil, let panel else { return }
    shown = nil
    closedAt = .now
    panel.parent?.removeChildWindow(panel)
    panel.orderOut(nil)
  }

  func tearDown() {
    hide()
    if let monitor { NSEvent.removeMonitor(monitor) }
    monitor = nil
    observers.forEach(NotificationCenter.default.removeObserver)
    observers = []
  }

  private func show(_ row: String, info: ThreadHoverCardInfo, leading: CGFloat, top: CGFloat, in window: NSWindow?) {
    let panel = self.panel ?? makePanel()
    // The current event can belong to the card itself.
    let parent = window.flatMap { $0 === panel ? nil : $0 } ?? panel.parent
    guard let window = parent ?? NSApp.keyWindow else { return }
    host?.rootView = ThreadHoverCardView(info: info)
    let size = host?.sizeThatFits(in: CGSize(width: ThreadHoverCardView.maxWidth, height: .infinity)) ?? .zero
    var origin = CGPoint(x: leading, y: top - size.height)
    if let screen = window.screen?.visibleFrame { origin.y = max(origin.y, screen.minY) }
    panel.setFrame(CGRect(origin: origin, size: size), display: true)
    if panel.parent !== window { window.addChildWindow(panel, ordered: .above) }
    panel.orderFront(nil)
    shown = row
  }

  private func makePanel() -> NSPanel {
    let panel = NSPanel(
      contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
    panel.isOpaque = false
    panel.backgroundColor = .clear
    // Glass draws its own edge and shadow; a window shadow would double it.
    if #available(macOS 26, *) { panel.hasShadow = false } else { panel.hasShadow = true }
    panel.ignoresMouseEvents = true
    panel.isReleasedWhenClosed = false
    panel.collectionBehavior = [.transient, .ignoresCycle]
    let host = NSHostingController(rootView: ThreadHoverCardView(info: .placeholder))
    host.sizingOptions = []
    panel.contentViewController = host
    self.panel = panel
    self.host = host
    return panel
  }

  private func installMonitor() {
    guard monitor == nil else { return }
    monitor = NSEvent.addLocalMonitorForEvents(
      matching: [.scrollWheel, .leftMouseDown, .rightMouseDown, .otherMouseDown]
    ) { [weak self] event in
      self?.dismiss()
      return event
    }
    // A menu, sheet or dialog covers the row without the row seeing the pointer leave.
    let names = [NSMenu.didBeginTrackingNotification, NSWindow.willBeginSheetNotification, NSWindow.didResignKeyNotification]
    observers = names.map { name in
      NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.dismiss() }
      }
    }
  }

  /// Closes the card until the pointer moves on to another row.
  private func dismiss() {
    frozenAt = NSEvent.mouseLocation
    guard let row = hovered ?? shown else { return }
    frozenRow = row
    hide()
    // The next card waits for the pointer to rest, not the instant window.
    closedAt = nil
  }
}

extension ThreadHoverCardInfo {
  fileprivate static let placeholder = ThreadHoverCardInfo()

  private init() {
    (title, project, environment, branch, model, driver, pullRequests) = ("", nil, "", nil, nil, nil, [])
  }
}

