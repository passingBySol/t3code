import AppKit
import SwiftUI
import T3Core
import T3Net
import UniformTypeIdentifiers

struct ThreadView: View {
  let model: ThreadModel
  let providers: [ProviderOption]
  var context = ThreadContext()
  var openThread: (String) -> Void = { _ in }
  var sourceControl: () -> SourceControlModel? = { nil }
  var terminal: () -> TerminalModel? = { nil }
  @State private var shell: TerminalModel?
  @State private var showingPreview = false
  var assist = ComposerAssist()
  @AppStorage("threadDetailsShown") private var showingDetails = true
  @State private var finding = false
  @State private var findQuery = ""
  @State private var found = ThreadModel.FindResult()
  /// Timeline items rendered from the end. A bottom-anchored LazyVStack
  /// measures every row above the viewport, so long threads open in time
  /// proportional to their length; a window keeps that work constant.
  @State private var window = ThreadView.page
  @State private var reveal: TranscriptTable.Reveal?
  @Environment(\.rpcConnection) private var connection
  @State private var diffTarget: DiffTarget?
  @State private var restoring: (checkpointId: String, files: Bool)?
  /// Folded turns the reader opened. Closed folds never build their rows.
  @State private var expanded: Set<String> = []
  @State private var canvasSize = CGSize.zero
  /// The details card as a popover, when the canvas is too narrow for it inline.
  @State private var showingDetailsPopover = false
  @State private var hover = TranscriptHover()
  /// The prompt "Edit from here" is confirming.
  @State private var rewinding: TranscriptRow?
  @FocusState private var findFocused: Bool

  static let page = Int(ProcessInfo.processInfo.environment["T3_WINDOW"] ?? "") ?? 60

  private var items: [TimelineItem] {
    let window = model.timeline.suffix(window)
    guard !expanded.isEmpty else { return Array(window) }
    return window.flatMap { item -> [TimelineItem] in
      guard let fold = item.fold, expanded.contains(item.id) else { return [item] }
      return [item] + fold.hidden.map { TimelineItem(id: $0.id, row: $0, fold: nil) }
    }
  }

  /// The transcript's rows, each with versions so the table re-renders and
  /// re-measures only the rows that changed.
  private var entries: [TranscriptTable.Entry] {
    var entries: [TranscriptTable.Entry] = []
    if model.timeline.count > window || model.hasMoreHistory {
      entries.append(.init(id: TranscriptTable.loaderId, version: 0, sizeVersion: 0) {
        AnyView(ProgressView().controlSize(.small).frame(maxWidth: .infinity))
      })
    }
    // MessagesTimeline's list header in a subagent's thread.
    if model.extras.isSubagent, let parent = model.parentThreadId {
      let title = context.threadTitle(parent) ?? "Parent thread"
      let version = Self.hash(title)
      entries.append(.init(id: "subagent-of", version: version, sizeVersion: version) {
        AnyView(
          SystemDividerRow(icon: "cpu", label: "Subagent of", detail: title, actionLabel: "Open parent thread") {
            openThread(parent)
          })
      })
    }
    let (running, hasWorktree, extras) = (model.running, model.hasWorktree, model.extras)
    for item in items {
      if let fold = item.fold {
        let open = expanded.contains(item.id)
        let version = Self.hash(fold.label, open)
        entries.append(.init(id: item.id, version: version, sizeVersion: version) {
          AnyView(TurnFoldRow(label: fold.label, expanded: open) {
            if expanded.remove(item.id) == nil { expanded.insert(item.id) }
          })
        })
      } else if let row = item.row {
        let mark = findMark(row.id)
        let size = Self.hash(
          row.revision, row.kind, row.title, row.streaming, running, hasWorktree, extras.revertTargets[row.id],
          extras.resumableRunId == row.runId, row.handoff == nil ? 0 : providers.count)
        let state = hover.row(row.id)
        entries.append(.init(id: row.id, version: Self.hash(size, mark), sizeVersion: size) { [hover] in
          AnyView(
            HoverableRow(state: state) { hovered in rowView(row, hovered: hovered) }
              .findTint([.user, .assistant, .plan].contains(row.kind) ? nil : mark)
              .environment(\.findMark, mark)
              .onHover { inside in hover.pointer(inside, row: row.id) })
        })
      }
    }
    if model.working {
      let version = Self.hash(model.runStartedAt)
      entries.append(.init(id: WorkingRow.id, version: version, sizeVersion: version) {
        AnyView(WorkingRow(startedAt: model.runStartedAt))
      })
    }
    return entries
  }

  private static func hash(_ values: AnyHashable...) -> Int { values.hashValue }

  /// The details card floats over the canvas's top-right corner, as on the
  /// web, and the lane moves left of it; see `ChatCanvasMetrics`.
  private var canvas: ChatCanvasMetrics {
    ChatCanvasMetrics(
      detailsOpen: showingDetails, height: canvasSize.height,
      maxContentWidth: ThemeStore.shared.chatContentMaxWidth, zoom: Zoom.shared.factor)
  }

  private var detailsInline: Bool { canvas.detailsCardInline(width: canvasSize.width) }

  /// Puts a view that centers itself, at most the lane's max width, inside
  /// `inset` side padding (the composer and its drawers) onto the lane.
  private func onLane(_ inset: CGFloat) -> EdgeInsets {
    let lane = canvas.lane(width: canvasSize.width)
    return EdgeInsets(
      top: 0, leading: max(0, lane.x - inset), bottom: 0,
      trailing: max(0, canvasSize.width - lane.x - lane.width - inset))
  }

  /// timelineMinimapItems.ts `deriveTimelineMinimapItems`: each prompt with
  /// the last reply of its turn.
  private var prompts: [PromptRailView.Item] {
    var prompts: [PromptRailView.Item] = []
    for row in model.rows {
      if row.kind == .user {
        prompts.append(.init(id: row.id, userText: row.body))
      } else if row.kind == .assistant, !prompts.isEmpty {
        prompts[prompts.count - 1].assistantText = row.body
      }
    }
    return prompts
  }

  /// MessagesTimeline's minimap `onSelect`: the prompt's top 24px below the
  /// viewport's, paging it into the window first if needed.
  private func jump(to id: String) {
    guard let position = model.timeline.firstIndex(where: { $0.id == id }) else { return }
    window = max(window, model.timeline.count - position)
    reveal = TranscriptTable.Reveal(id: id, serial: (reveal?.serial ?? 0) + 1, top: Zoom.px(24))
  }

  private var detailsPanel: some View {
    ThreadDetailsPanel(
      thread: model, context: context, sourceControl: sourceControl, openThread: openThread,
      openChanges: { diffTarget = DiffTarget(checkpointId: nil, title: "All changes in this thread") }
    )
  }

  var body: some View {
    VStack(spacing: 0) {
      if finding { findBar }
      VStack(spacing: 0) {
        TranscriptTable(
          entries: entries,
          layout: TranscriptTable.Layout(
            canvas: canvas, spacing: Zoom.px(16), verticalPadding: Zoom.px(20), zoom: Zoom.shared.factor),
          reveal: reveal, connection: connection, prompts: prompts, jump: jump(to:)
        ) {
          Task {
            // Everything loaded is already on screen: page in older history.
            if model.timeline.count <= window { await model.loadEarlier() }
            window += ThreadView.page
          }
        }
        .task { await Debug.scriptedScroll() }
        .onChange(of: found.entryId) { _, entry in
          guard let entry else { return }
          let folded = model.timeline.first { $0.fold?.hidden.contains { $0.id == entry } == true }
          if let folded { expanded.insert(folded.id) }
          guard let position = model.timeline.firstIndex(where: { $0.id == (folded?.id ?? entry) }) else { return }
          window = max(window, model.timeline.count - position)
          reveal = TranscriptTable.Reveal(id: entry, serial: (reveal?.serial ?? 0) + 1)
        }
        .overlay(alignment: .topTrailing) {
          if showingDetails, detailsInline {
            detailsPanel.padding(Zoom.px(12))
          }
        }
        VStack(spacing: Zoom.px(8)) {
          if let issue = context.connectionIssue {
            ReconnectingBanner(label: context.environmentLabel, detail: issue)
          } else if let error = model.error {
            Text(error).font(Theme.Text.xs).foregroundStyle(Theme.error).lineLimit(3)
          }
          ForEach(model.pendingRequests) { request in
            PendingRequestView(request: request, thread: model)
          }
          if !model.queue.queued.isEmpty {
            QueueView(thread: model)
          }
        }
        .padding(onLane(16))
        // `T3_TERMINAL_INPUT` opens the terminal and types into it, for scripted checks.
        Color.clear.frame(height: 0).task(id: model.rows.count) {
          if shell == nil, Debug.environment["T3_TERMINAL_INPUT"] != nil { shell = terminal() }
        }
        if model.extras.isProviderSubagent {
          subagentFooter.padding(onLane(16))
        } else {
          ComposerView(
            settings: model.settings, providers: providers, running: model.running, handoffFrom: model.handoffFrom,
            assist: assist,
            onSend: { text, images, delivery in await model.send(text, images: images, delivery: delivery) },
            onStop: { Task { await model.interrupt() } },
            onModelSelection: { selection in Task { await model.setModelSelection(selection) } },
            onRuntimeMode: { mode in Task { await model.setRuntimeMode(mode) } },
            onInteractionMode: { mode in Task { await model.setInteractionMode(mode) } },
            canSubmit: context.connectionIssue == nil)
          .padding(onLane(16))
        }
      }
      .onGeometryChange(for: CGSize.self) { $0.size } action: { canvasSize = $0 }
      // The web docks the terminal drawer under the composer, full width.
      if let shell {
        Divider()
        TerminalPanel(model: shell) { self.shell = nil }
      }
    }
    .background(Theme.background)
    .navigationTitle(model.deleted ? "Deleted thread" : model.title)
    .modifier(PreviewHost(threadId: model.threadId, shown: $showingPreview))
    .shortcutHandlers(handlers)
    .workspaceHeader {
      HStack(spacing: Zoom.px(10)) {
        if !context.projectTitle.isEmpty {
          Text(context.projectTitle).foregroundStyle(Theme.mutedForeground)
          Text("/").foregroundStyle(Theme.mutedForeground.opacity(0.6))
        }
        if model.extras.isSubagent, let parent = model.parentThreadId {
          Button(context.threadTitle(parent) ?? "Parent thread") { openThread(parent) }
            .buttonStyle(.plain).foregroundStyle(Theme.mutedForeground)
            .accessibilityLabel("Open parent thread: \(context.threadTitle(parent) ?? "Parent thread")")
          Text("/").foregroundStyle(Theme.mutedForeground.opacity(0.6))
        }
        Text(model.deleted ? "Deleted thread" : model.title).fontWeight(.medium).foregroundStyle(Theme.foreground)
      }
      .font(.scaled(14))
      .lineLimit(1)
    } trailing: {
      HStack(spacing: Zoom.px(4)) {
        PanelToggle(icon: "sidebar.right", on: detailsInline ? showingDetails : showingDetailsPopover) {
          if detailsInline { showingDetails.toggle() } else { showingDetailsPopover.toggle() }
        }
        .help("Toggle thread details")
        .accessibilityLabel("Thread details")
        .popover(isPresented: $showingDetailsPopover, arrowEdge: .bottom) { detailsPanel }
        PanelToggle(icon: "rectangle.bottomthird.inset.filled", on: shell != nil) {
          shell = shell == nil ? terminal() : nil
        }
        .help("Toggle terminal drawer (\(Shortcuts.shared.label("terminal.toggle") ?? ""))")
        .accessibilityLabel("Terminal")
        PanelToggle(icon: "rectangle.righthalf.inset.filled", on: showingPreview) { showingPreview.toggle() }
          .help("Toggle browser panel (\(Shortcuts.shared.label("preview.toggle") ?? ""))")
          .accessibilityLabel("Browser")
      }
    }
    .onChange(of: model.checkpoints.count) {
      // `T3_OPEN_DIFF=latest` opens the newest checkpoint's diff, for screenshots.
      if Debug.environment["T3_OPEN_DIFF"] == "latest", diffTarget == nil,
        let latest = model.checkpoints.max(by: { $0.value.turnCount < $1.value.turnCount })
      {
        diffTarget = DiffTarget(checkpointId: latest.key, title: "Turn \(latest.value.turnCount) changes")
      }
    }
    .sheet(item: $diffTarget) { target in
      DiffView(thread: model, target: target) { diffTarget = nil }
    }
    .confirmationDialog(
      restoring?.files == true ? "Restore conversation and files?" : "Roll back this thread to the selected checkpoint?",
      isPresented: Binding(get: { restoring != nil }, set: { if !$0 { restoring = nil } })
    ) {
      Button("Roll back", role: .destructive) {
        if let restoring { Task { await model.restore(checkpointId: restoring.checkpointId, restoreFiles: restoring.files) } }
        restoring = nil
      }
    } message: {
      Text(
        restoring?.files == true
          ? "Turns after this checkpoint are rolled back, and the workspace files return to this point. This action cannot be undone."
          : "Turns after this checkpoint are rolled back. Workspace files are left as they are. This action cannot be undone.")
    }
    // ChatOverlayHosts.tsx `RevertConfirmHost`. File restore needs an isolated
    // worktree, so the web's "Revert files too" is offered only there.
    .alert(
      "Edit from here?", isPresented: Binding(get: { rewinding != nil }, set: { if !$0 { rewinding = nil } }),
      presenting: rewinding
    ) { row in
      Button("Revert and keep changes") { Task { await model.rewind(to: row, restoreFiles: false) } }
        .keyboardShortcut(.defaultAction)
      if model.hasWorktree {
        Button("Revert files too", role: .destructive) { Task { await model.rewind(to: row, restoreFiles: true) } }
      }
      Button("Cancel", role: .cancel) {}
    } message: { _ in
      Text(
        model.hasWorktree
          ? "Rewind chat to before this message. Your prompt returns to the composer. “Revert files too” also undoes your own edits."
          : "Rewind chat to before this message. Your prompt returns to the composer. Files stay as they are.")
    }
  }

  /// ProviderSubagentBar's model, effort and run status.
  private var subagentFooter: some View {
    let settings = model.settings
    let catalog = providers.first { $0.id == settings?.instanceId }?.models.first { $0.id == settings?.model }
    let effort = settings.flatMap { settings in
      settings.descriptors(in: providers).first { ThreadView.effortOptionIds.contains($0.id) }.flatMap { descriptor in
        let value = settings.value(of: descriptor).string
        return descriptor.choices?.first { $0.id == value }?.label
      }
    }
    return SubagentFooterBar(
      model: catalog?.name ?? settings?.model ?? "Subagent", effort: effort, run: model.extras.latestRun,
      openParent: model.parentThreadId.map { parent in { openThread(parent) } }
    )
    .background(Theme.card, in: RoundedRectangle(cornerRadius: Zoom.px(24)))
    .overlay { RoundedRectangle(cornerRadius: Zoom.px(24)).strokeBorder(Theme.border) }
    .padding(.bottom, Zoom.px(12))
  }

  /// threadExecution.ts `REASONING_EFFORT_OPTION_IDS`.
  static let effortOptionIds: Set<String> = ["reasoningEffort", "effort", "reasoning", "variant", "reasoning_effort"]

  private func findMark(_ id: String) -> FindMark? {
    guard finding, found.rows.contains(id) else { return nil }
    return FindMark(query: findQuery.trimmingCharacters(in: .whitespacesAndNewlines), active: found.entryId == id)
  }

  /// ChatView.tsx `useChatShortcuts` commands.
  private var handlers: [String: () -> Bool] {
    // terminal.split / new open the drawer first, as on the web.
    let drawer = { (action: (TerminalModel) -> Void) -> Bool in
      if shell == nil { shell = terminal() }
      guard let shell else { return false }
      action(shell)
      return true
    }
    return [
      "chat.find": {
        finding = true
        findFocused = true
        return true
      },
      "terminal.toggle": {
        shell = shell == nil ? terminal() : nil
        return true
      },
      "terminal.split": { drawer { $0.split(stacked: false) } },
      "terminal.splitVertical": { drawer { $0.split(stacked: true) } },
      "terminal.new": { drawer { $0.newTerminal() } },
      "terminal.close": {
        guard let shell, let id = shell.active else { return false }
        shell.close(id)
        return true
      },
      "threadPanel.toggle": {
        showingDetails.toggle()
        return true
      },
      "diff.toggle": {
        if diffTarget != nil {
          diffTarget = nil
        } else {
          guard !model.checkpoints.isEmpty else { return false }
          diffTarget = DiffTarget(checkpointId: nil, title: "All changes in this thread")
        }
        return true
      },
      // threadReference.ts: the pull request's URL, else the thread ID.
      "thread.copyReference": {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(model.pullRequestLinks.first?.url ?? model.threadId, forType: .string)
        return true
      },
      // OpenInPickerShortcut.ts: the thread's folder in the preferred editor.
      "editor.openFavorite": {
        let preferred = UserDefaults.standard.string(forKey: "preferredEditor") ?? ""
        let editors = context.editors
        guard let cwd = context.cwd,
          let editor = editors.contains(preferred) ? preferred : editors.first(where: { $0 != "file-manager" }) ?? editors.first
        else { return false }
        Task { try? await model.connection.call("shell.openInEditor", payload: ["cwd": .string(cwd), "editor": .string(editor)]) }
        return true
      },
    ]
  }

  private var findBar: some View {
    HStack(spacing: Zoom.px(6)) {
      Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
      TextField("Find in thread", text: $findQuery)
        .textFieldStyle(.roundedBorder)
        .focused($findFocused)
        .onAppear { findFocused = true }
        .onSubmit {
          Task { found = await model.find(findQuery, index: found.entryId == nil ? 0 : (found.index + 1) % max(found.total, 1)) }
          findFocused = true
        }
      Text(found.total == 0 ? (findQuery.isEmpty ? "" : "No matches") : "\(found.index + 1) of \(found.total)")
        .font(.ui(.caption)).foregroundStyle(.secondary).monospacedDigit()
      Button { Task { found = await model.find(findQuery, index: (found.index - 1 + found.total) % max(found.total, 1)) } } label: { Image(systemName: "chevron.up") }
        .disabled(found.total == 0)
        .accessibilityLabel("Previous match")
      Button { Task { found = await model.find(findQuery, index: (found.index + 1) % max(found.total, 1)) } } label: { Image(systemName: "chevron.down") }
        .disabled(found.total == 0)
        .accessibilityLabel("Next match")
      Button("Done") {
        finding = false
        found = ThreadModel.FindResult()
      }
      .keyboardShortcut(.cancelAction)
    }
    .buttonStyle(.borderless)
    .padding(Zoom.px(8))
    .background(.bar)
    .task(id: findQuery) {
      try? await Task.sleep(for: .milliseconds(250))
      if Task.isCancelled { return }
      found = await model.find(findQuery, index: 0)
    }
  }

  @ViewBuilder private func checkpointMenu(_ checkpointId: String, title: String) -> some View {
    Button("Show Changes") { diffTarget = DiffTarget(checkpointId: checkpointId, title: title) }
    Divider()
    if model.hasWorktree {
      Button("Restore Conversation and Files…") { restoring = (checkpointId, true) }
        .disabled(model.running)
    }
    Button("Restore Conversation Only…") { restoring = (checkpointId, false) }
      .disabled(model.running)
  }

  /// MessagesTimeline.tsx hover actions: "Edit from here" and copy on a
  /// prompt; copy and fork on a finished reply. The context menu has the same.
  private func messageActions(_ row: TranscriptRow) -> [MessageActionsBar.Action] {
    let copy = MessageActionsBar.Action(label: "Copy message", icon: "doc.on.doc") {
      NSPasteboard.general.clearContents()
      NSPasteboard.general.setString(row.body, forType: .string)
    }
    if row.kind == .user {
      let edit = model.extras.revertTargets[row.id] != nil && !model.running
      return (edit ? [.init(label: "Edit from here", icon: "arrow.uturn.backward") { rewinding = row }] : []) + [copy]
    }
    guard !model.running, !model.extras.isProviderSubagent else { return [copy] }
    return [
      copy,
      .init(label: "Fork from this response", icon: "arrow.triangle.branch") {
        Task { if let id = await model.fork(runId: row.runId, sourceThreadId: row.sourceThreadId) { openThread(id) } }
      },
    ]
  }

  @ViewBuilder private func rowView(_ row: TranscriptRow, hovered: Bool) -> some View {
    if let checkpointId = row.checkpointId {
      HStack(spacing: Zoom.px(8)) {
        RowView(row: row)
          .onTapGesture { diffTarget = DiffTarget(checkpointId: checkpointId, title: row.title) }
          .rowHelp("Click to see this turn's changes")
        Spacer(minLength: 0)
        Menu { checkpointMenu(checkpointId, title: row.title) } label: {
          Label("Restore", systemImage: "clock.arrow.circlepath")
        }
        .menuStyle(.button).buttonStyle(.borderless).fixedSize()
        .font(.scaled(12)).foregroundStyle(Theme.mutedForeground)
        .rowHelp("Show this turn's changes or roll back to it")
      }
      .contextMenu { checkpointMenu(checkpointId, title: row.title) }
    } else if row.kind == .divider {
      if row.isInterruption, row.runId != nil, row.runId == model.extras.resumableRunId, !model.running {
        SystemDividerRow(
          icon: "xmark", label: row.title, detail: row.body, danger: true, actionLabel: "Resume thread",
          actionText: "Resume"
        ) { Task { await model.resume() } }
      } else if let handoff = row.handoff {
        SystemDividerRow(
          icon: "arrow.left.arrow.right", label: row.title, danger: row.danger,
          accessory: AnyView(
            HStack(spacing: Zoom.px(6)) {
              ForEach(Array(handoff.from.enumerated()), id: \.offset) { index, selection in
                HStack(spacing: 0) {
                  HandoffEndpoint(selection: selection, providers: providers)
                  if index < handoff.from.count - 1 { Text(",") }
                }
              }
              if !handoff.from.isEmpty { Image(systemName: "arrow.right").font(.scaled(10)) }
              HandoffEndpoint(selection: handoff.to, providers: providers)
            }
            .opacity(0.7)))
      } else if let linked = row.linkedThreadId {
        SystemDividerRow(
          icon: "arrow.triangle.branch", label: row.title, detail: row.body, danger: row.danger,
          actionLabel: row.title == "Forked from conversation" ? "Open source conversation" : "Open fork"
        ) { openThread(linked) }
      } else {
        SystemDividerRow(icon: row.isInterruption ? "xmark" : "minus", label: row.title, detail: row.body, danger: row.danger)
      }
    } else if row.kind == .user {
      let actions = messageActions(row)
      VStack(alignment: .trailing, spacing: Zoom.px(4)) {
        if row.sentByAgent {
          Group {
            if let sender = row.senderThreadId {
              Button("Sent by another agent") { openThread(sender) }.buttonStyle(.plain)
                .accessibilityLabel("Open sending thread")
            } else {
              Text("Sent by another agent")
            }
          }
          .font(.scaled(11)).foregroundStyle(Theme.mutedForeground.opacity(0.8))
        }
        if row.inputIntent == "steer" || row.inputIntent == "promoted_queued_to_steer" {
          Label("Steer", systemImage: "arrow.turn.down.right").font(.scaled(11)).foregroundStyle(Theme.mutedForeground)
        }
        RowView(row: row)
        MessageActionsBar(actions: actions, visible: hovered, alignment: .trailing)
      }
      .contextMenu {
        ForEach(actions) { action in Button(action.label, systemImage: action.icon, action: action.run) }
      }
    } else if row.hasOutput {
      CommandRowView(row: row, thread: model)
    } else if row.kind == .subagent {
      SubagentRowView(row: row, open: openThread)
    } else if row.kind == .plan, let planId = row.planId {
      PlanRowView(row: row) {
        Task { await model.implementPlan(planId: planId, markdown: row.body) }
      } inNewThread: {
        Task { if let id = await model.implementPlanInNewThread(planId: planId, markdown: row.body) { openThread(id) } }
      }
    } else if row.kind == .assistant, row.completed, !row.streaming {
      let actions = messageActions(row)
      VStack(alignment: .leading, spacing: Zoom.px(4)) {
        RowView(row: row)
        MessageActionsBar(actions: actions, visible: hovered)
      }
      .contextMenu {
        ForEach(actions) { action in Button(action.label, systemImage: action.icon, action: action.run) }
      }
    } else {
      RowView(row: row)
    }
  }
}

/// TurnFoldTimelineRow: "Worked for 28s ›" over a hairline.
struct TurnFoldRow: View {
  let label: String
  let expanded: Bool
  let toggle: () -> Void
  @State private var hovering = false

  var body: some View {
    HStack {
      Button(action: toggle) {
        HStack(spacing: Zoom.px(4)) {
          Text(label).monospacedDigit()
          Image(systemName: expanded ? "chevron.down" : "chevron.right").font(.scaled(10, weight: .semibold))
        }
        .font(.scaled(14))
        .foregroundStyle(hovering ? Theme.foreground : Theme.mutedForeground)
        .padding(.horizontal, Zoom.px(4))
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .onHover { hovering = $0 }
      Spacer()
    }
    .padding(.top, Zoom.px(4)).padding(.bottom, Zoom.px(8))
    .overlay(alignment: .bottom) { Rectangle().fill(Theme.border.opacity(0.6)).frame(height: 1) }
  }
}

/// The header's ghost toggles (PanelLayoutControls): a filled square when on.
struct PanelToggle: View {
  let icon: String
  let on: Bool
  let action: () -> Void
  @State private var hovering = false

  var body: some View {
    Button(action: action) {
      Image(systemName: icon)
        .font(.scaled(14))
        .foregroundStyle(on ? Theme.foreground : Theme.mutedForeground)
        .frame(width: Zoom.px(28), height: Zoom.px(28))
        .background(on || hovering ? Theme.accent : .clear, in: RoundedRectangle(cornerRadius: Zoom.px(6)))
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityAddTraits(on ? .isSelected : [])
    .onHover { hovering = $0 }
  }
}

struct DiffTarget: Identifiable {
  let checkpointId: String?
  let title: String
  var id: String { checkpointId ?? "thread" }
}

struct DiffView: View {
  let thread: ThreadModel
  let target: DiffTarget
  let close: () -> Void
  @State private var files: [DiffFile]?
  @State private var error: String?

  var body: some View {
    VStack(spacing: 0) {
      HStack {
        Text(target.title).font(.ui(.headline))
        if let files {
          Text("\(files.count) file\(files.count == 1 ? "" : "s") · +\(files.reduce(0) { $0 + $1.additions }) −\(files.reduce(0) { $0 + $1.deletions })")
            .foregroundStyle(.secondary)
        }
        Spacer()
        Button("Done", action: close).keyboardShortcut(.cancelAction)
      }
      .padding()
      Divider()
      if let error {
        Text(error).foregroundStyle(.red).padding()
      } else if let files {
        DiffFilesView(files: files)
      } else {
        ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
      }
    }
    .frame(minWidth: Zoom.px(760), minHeight: Zoom.px(520))
    .shortcutHandlers([
      "diff.toggle": {
        close()
        return true
      }
    ])
    .task {
      do {
        files = await DiffFile.parsed(try await thread.diff(checkpointId: target.checkpointId))
      } catch {
        self.error = "Could not load the diff: \(error)"
      }
    }
  }
}

/// Parsed unified diff, one pinned header per file.
struct DiffFilesView: View {
  let files: [DiffFile]

  var body: some View {
    if files.isEmpty {
      ContentUnavailableView("No changes", systemImage: "checkmark.circle")
    } else {
      ScrollView {
        LazyVStack(alignment: .leading, spacing: 0, pinnedViews: .sectionHeaders) {
          ForEach(files) { file in
            Section {
              ForEach(file.lines) { line in DiffLineView(line: line) }
            } header: {
              HStack {
                Text(file.path).font(.ui(.callout).monospaced().bold())
                Text("+\(file.additions)").foregroundStyle(.green)
                Text("−\(file.deletions)").foregroundStyle(.red)
                Spacer()
              }
              .padding(.horizontal, Zoom.px(12)).padding(.vertical, Zoom.px(6))
              .background(.bar)
            }
          }
        }
      }
    }
  }
}

struct DiffLineView: View {
  let line: DiffFile.Line

  var body: some View {
    Text(line.text.isEmpty ? " " : line.text)
      .font(.scaled(12, design: .monospaced))
      .foregroundStyle(line.kind == .hunk ? Color.blue : Color.primary)
      .padding(.horizontal, Zoom.px(12))
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(background)
      .textSelection(.enabled)
  }

  private var background: Color {
    switch line.kind {
    case .added: .green.opacity(0.14)
    case .removed: .red.opacity(0.14)
    case .hunk: .blue.opacity(0.06)
    default: .clear
    }
  }
}

struct DraftView: View {
  @Bindable var model: AppModel
  let projectId: String
  /// The server the thread starts on, when there are several.
  var serverLabel: String?
  @State private var showingDetails = true
  @State private var showingDetailsPopover = false
  @State private var canvasSize = CGSize.zero
  @AppStorage("preferredEditor") private var preferredEditor = ""

  private var canvas: ChatCanvasMetrics {
    ChatCanvasMetrics(
      detailsOpen: showingDetails, height: canvasSize.height,
      maxContentWidth: ThemeStore.shared.chatContentMaxWidth, zoom: Zoom.shared.factor)
  }
  private var detailsInline: Bool { canvas.detailsCardInline(width: canvasSize.width) }
  private var lane: (x: CGFloat, width: CGFloat) { canvas.lane(width: canvasSize.width) }

  private var projectTitle: String { model.project(projectId)?["title"]?.string ?? "project" }
  private var editors: [String] { model.config["availableEditors"]?.array?.compactMap(\.string) ?? [] }
  private var editor: String? {
    editors.contains(preferredEditor) ? preferredEditor : editors.first { $0 != "file-manager" } ?? editors.first
  }

  var body: some View {
    // `project(_:)` reads the unobserved shell; `sections` changes with it, so a
    // project added just before this draft opened shows its title once it lands.
    let _ = model.sections
    // ChatView's draft hero: the headline sits on the composer, both centered in the pane.
    VStack(spacing: Zoom.px(16)) {
      (Text("What should we build in ") + Text(projectTitle).fontWeight(.medium) + Text("?"))
        .font(.scaled(30)).tracking(-0.5).foregroundStyle(Theme.foreground)
        .multilineTextAlignment(.center).lineLimit(2)
      VStack(spacing: 0) {
        composer
        if !model.draftBranches.isEmpty { branchStrip }
      }
    }
    // The thread view's lane, clear of the details card; the composer overhangs it by 16.
    .frame(width: lane.width + 2 * Zoom.px(16))
    .padding(.leading, max(0, lane.x - Zoom.px(16)))
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    .onGeometryChange(for: CGSize.self) { $0.size } action: { canvasSize = $0 }
    .overlay(alignment: .topTrailing) {
      if showingDetails, detailsInline { details.padding(Zoom.px(12)) }
    }
    .background(Theme.background)
    .navigationTitle("New thread")
    .workspaceHeader {
      HStack(spacing: Zoom.px(10)) {
        Text(projectTitle).foregroundStyle(Theme.mutedForeground)
        Text("/").foregroundStyle(Theme.mutedForeground.opacity(0.6))
        Text("New thread").fontWeight(.medium).foregroundStyle(Theme.foreground)
      }
      .font(.scaled(14))
      .lineLimit(1)
    } trailing: {
      PanelToggle(icon: "sidebar.right", on: detailsInline ? showingDetails : showingDetailsPopover) {
        if detailsInline { showingDetails.toggle() } else { showingDetailsPopover.toggle() }
      }
      .help("Toggle thread details")
      .accessibilityLabel("Thread details")
      .popover(isPresented: $showingDetailsPopover, arrowEdge: .bottom) { details }
    }
    .shortcutHandlers([
      "composer.workspace": {
        guard !model.draftBranches.isEmpty else { return false }
        model.draftUsesWorktree.toggle()
        return true
      },
      "composer.branch": { Shortcuts.shared.click("composer.branch") },
    ])
  }

  private var composer: some View {
    ComposerView(
      settings: model.draftSettings, providers: model.providers, running: false,
      assist: model.composerAssist(projectId: projectId, cwd: nil),
      onSend: { text, images, _ in await model.launchDraft(text: text, images: images) },
      onSendBackground: { text, images in
        let (settings, worktree) = (model.draftSettings, model.draftUsesWorktree)
        guard await model.launchDraft(text: text, images: images) else { return false }
        model.startDraft(projectId: projectId)
        model.draftSettings = settings
        model.draftUsesWorktree = worktree
        return true
      },
      onStop: {},
      onModelSelection: { model.draftSettings.modelSelection = $0 },
      onRuntimeMode: { model.draftSettings.runtimeMode = $0 },
      onInteractionMode: { model.draftSettings.interactionMode = $0 })
  }

  /// BranchToolbar.tsx under the composer: where the thread runs, and the
  /// branch a new worktree starts from.
  private var branchStrip: some View {
    HStack(spacing: Zoom.px(12)) {
      Menu {
        Picker("Workspace", selection: $model.draftUsesWorktree) {
          Label("Local checkout", systemImage: "folder").tag(false)
          Label("New worktree", systemImage: "arrow.triangle.branch").tag(true)
        }
        .pickerStyle(.inline)
      } label: {
        Label(
          model.draftUsesWorktree ? "New worktree" : "Local checkout",
          systemImage: model.draftUsesWorktree ? "arrow.triangle.branch" : "folder")
      }
      Spacer(minLength: 0)
      if model.draftUsesWorktree {
        Menu {
          Picker("From branch", selection: Binding(get: { model.draftBaseRef ?? "" }, set: { model.draftBaseRef = $0 })) {
            ForEach(model.draftBranches, id: \.self) { Text($0).tag($0) }
          }
          .pickerStyle(.inline)
        } label: {
          Label(model.draftBaseRef ?? "Branch", systemImage: "arrow.triangle.branch")
        }
        .shortcutAnchor("composer.branch")
      }
    }
    .menuStyle(.button).buttonStyle(.plain).menuIndicator(.visible).fixedSize(horizontal: false, vertical: true)
    .font(.scaled(12)).foregroundStyle(Theme.mutedForeground)
    .padding(.horizontal, Zoom.px(28))
    .padding(.top, Zoom.px(8))
  }

  /// The draft's details card: where the thread will run.
  private var details: some View {
    VStack(alignment: .leading, spacing: 0) {
      DetailsRow(icon: "laptopcomputer", title: serverLabel ?? model.label)
      if let cwd = model.project(projectId)?["workspaceRoot"]?.string, let editor {
        DetailsRow(icon: "arrow.up.forward.app", title: "Open in \(ThreadDetailsPanel.editorLabel(editor))") {
          model.openInEditor(cwd: cwd, editor: editor)
        } menu: {
          ForEach(editors, id: \.self) { id in
            Button(ThreadDetailsPanel.editorLabel(id)) { preferredEditor = id }
          }
        }
      }
    }
    .padding(Zoom.px(8))
    .frame(width: ThreadDetailsPanel.width)
    .background(Theme.card, in: RoundedRectangle(cornerRadius: Zoom.px(24)))
    .overlay { RoundedRectangle(cornerRadius: Zoom.px(24)).strokeBorder(Theme.border, lineWidth: 1) }
    .shadow(color: .black.opacity(0.05), radius: 12, y: 4)
  }
}

struct RowView: View {
  let row: TranscriptRow
  @Environment(\.findMark) private var findMark

  private func text(_ string: String) -> Text {
    Text(findMark?.highlighting(string) ?? AttributedString(string))
  }

  var body: some View {
    switch row.kind {
    case .user:
      // The web's user bubble: right-aligned, at most 80% of the lane, rounded-2xl on the message surface.
      VStack(alignment: .trailing, spacing: Zoom.px(6)) {
        if !row.attachments.isEmpty {
          HStack(spacing: Zoom.px(6)) {
            Spacer(minLength: Zoom.px(80))
            ForEach(row.attachments) { AttachmentThumb(attachment: $0) }
          }
        }
        if !row.body.isEmpty {
          HStack {
            Spacer(minLength: 0)
            text(row.body)
              .font(.scaled(14))
              .lineSpacing(Zoom.px(5))
              .foregroundStyle(Theme.foreground)
              .selectableInTranscript()
              .padding(Zoom.px(12))
              .background(Theme.accent, in: RoundedRectangle(cornerRadius: Zoom.px(16)))
              .frame(maxWidth: Theme.chatContentMaxWidth * 0.8, alignment: .trailing)
          }
        }
      }
      .frame(maxWidth: .infinity, alignment: .trailing)
    case .assistant:
      MarkdownView(text: row.body)
    case .reasoning:
      // Live, one line of the newest text like the web's work entry; a growing
      // thought would otherwise push the transcript down paragraph by paragraph.
      Text(row.body.isEmpty ? "Thinking…" : row.streaming ? row.body.split(whereSeparator: \.isWhitespace).joined(separator: " ") : row.body)
        .font(Theme.Text.sm).italic().foregroundStyle(Theme.mutedForeground)
        .lineLimit(row.streaming ? 1 : 3).truncationMode(row.streaming ? .head : .tail)
    case .tool, .notice:
      VStack(alignment: .leading, spacing: 2) {
        text(row.title).font(Theme.Text.mono).lineLimit(2)
        if !row.body.isEmpty { text(row.body).font(Theme.Text.sm) }
      }
      .foregroundStyle(Theme.mutedForeground)
    case .error:
      text(row.body).font(Theme.Text.base).foregroundStyle(Theme.error).selectableInTranscript()
    case .todo:
      VStack(alignment: .leading, spacing: Zoom.px(4)) {
        Text(row.title).font(.scaled(13, weight: .medium))
        Text(row.body).font(Theme.Text.sm).foregroundStyle(Theme.foreground.opacity(0.8)).selectableInTranscript()
      }
      .padding(Zoom.px(10))
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(Theme.muted, in: RoundedRectangle(cornerRadius: Theme.radius))
      .overlay(RoundedRectangle(cornerRadius: Theme.radius).strokeBorder(Theme.border))
    case .subagent, .plan, .divider:
      Text(row.title).font(Theme.Text.sm)
    }
  }
}

/// Settings → Archived in the web client: archived threads by project, with
/// the way back out (unarchive) and permanent removal.
struct ArchivedThreadsView: View {
  let model: AppModel
  let close: () -> Void
  @State private var deleting: ThreadRow?

  var body: some View {
    VStack(spacing: 0) {
      HStack {
        Text("Archived threads").font(.ui(.headline))
        Spacer()
        Button("Done", action: close).keyboardShortcut(.cancelAction)
      }
      .padding()
      Divider()
      if let sections = model.archived {
        if sections.isEmpty {
          ContentUnavailableView("No archived threads", systemImage: "archivebox")
        } else {
          List {
            ForEach(sections) { section in
              Section(section.title) {
                ForEach(section.active) { thread in
                  HStack {
                    Text(thread.title).lineLimit(1)
                    Spacer()
                    Button("Open") {
                      model.open(threadId: thread.threadId)
                      close()
                    }
                    Button("Unarchive") { Task { await model.perform(.unarchive, threadId: thread.threadId) } }
                    Button(ClientSettings.confirmThreadDelete ? "Delete…" : "Delete", role: .destructive) {
                      if ClientSettings.confirmThreadDelete {
                        deleting = thread
                      } else {
                        Task { await model.perform(.delete, threadId: thread.threadId) }
                      }
                    }
                  }
                  .buttonStyle(.borderless)
                }
              }
            }
          }
        }
      } else {
        ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
      }
    }
    .frame(minWidth: Zoom.px(520), minHeight: Zoom.px(420))
    .task { await model.loadArchived() }
    .confirmationDialog(
      "Delete “\(deleting?.title ?? "")”?",
      isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } })
    ) {
      Button("Delete", role: .destructive) {
        if let thread = deleting { Task { await model.perform(.delete, threadId: thread.threadId) } }
        deleting = nil
      }
    }
  }
}

/// A command row that expands to its streamed output.
struct CommandRowView: View {
  let row: TranscriptRow
  let thread: ThreadModel
  @State private var expanded = false
  @State private var output = ""
  @State private var running = false
  @State private var failed: String?

  var body: some View {
    VStack(alignment: .leading, spacing: Zoom.px(4)) {
      Button {
        expanded.toggle()
      } label: {
        HStack(spacing: Zoom.px(4)) {
          Image(systemName: expanded ? "chevron.down" : "chevron.right").font(.scaled(9, weight: .semibold))
          Text(row.title).font(Theme.Text.mono).lineLimit(expanded ? nil : 2)
        }
        .foregroundStyle(Theme.mutedForeground)
      }
      .buttonStyle(.plain)
      if expanded {
        ScrollView {
          Text(output.isEmpty ? (running ? "Waiting for output…" : "No output") : output)
            .font(.scaled(11, design: .monospaced))
            .frame(maxWidth: .infinity, alignment: .leading)
            .selectableInTranscript()
            .padding(Zoom.px(8))
        }
        .defaultScrollAnchor(.bottom)
        .frame(maxHeight: Zoom.px(260))
        .background(Theme.accent, in: RoundedRectangle(cornerRadius: Zoom.px(8)))
        if let failed { Text(failed).font(.ui(.caption)).foregroundStyle(.red) }
      }
    }
    .task(id: expanded) {
      guard expanded else { return }
      running = true
      do {
        for try await update in thread.commandOutput(itemId: row.id) {
          output = update.text
          running = update.running
        }
      } catch {
        failed = "\(error)"
      }
      running = false
    }
  }
}

struct SubagentRowView: View {
  let row: TranscriptRow
  let open: (String) -> Void
  @State private var expanded = false

  var body: some View {
    if row.members.count > 1 { group } else { agentRow(row) }
  }

  private func agentRow(_ row: TranscriptRow) -> some View {
    let status = row.agent?.status ?? ""
    return HStack(alignment: .top, spacing: Zoom.px(8)) {
      Image(systemName: "arrow.triangle.branch").foregroundStyle(.purple)
      VStack(alignment: .leading, spacing: 2) {
        HStack(alignment: .firstTextBaseline, spacing: Zoom.px(8)) {
          Text(row.title).font(.ui(.callout)).lineLimit(3)
          if !row.body.isEmpty, status != "completed" {
            Text(Self.label(status)).font(.scaled(11)).foregroundStyle(status == "failed" ? Theme.error : Theme.mutedForeground)
          }
        }
        Text(row.body.isEmpty ? Self.label(status) : row.body).font(.ui(.caption))
          .foregroundStyle(status == "failed" ? Theme.error : Theme.mutedForeground).lineLimit(4)
      }
      Spacer()
      SubagentElapsed(status: status, startedAt: row.agent?.startedAt, completedAt: row.agent?.completedAt)
      if let child = row.childThreadId {
        Button("Open") { open(child) }.buttonStyle(.borderless)
      }
    }
    .padding(Zoom.px(8))
    .background(.purple.opacity(0.06), in: RoundedRectangle(cornerRadius: Zoom.px(6)))
  }

  /// MessagesTimeline.tsx `V2SubagentGroup`: "2 subagents", their statuses
  /// and the group's elapsed time, opening to each agent's row.
  private var group: some View {
    let agents = row.members.compactMap(\.agent)
    let active = agents.contains { TranscriptRow.Agent.live($0.status) }
    let failed = agents.contains { $0.status == "failed" }
    let label = "\(row.members.count) subagents"
    let summary = Self.summary(agents.map(\.status))
    // `subagentGroupTiming`: earliest start to latest end, ending only once every agent has.
    let start = agents.compactMap(\.startedAt).min()
    let end = agents.allSatisfy { $0.completedAt != nil } ? agents.compactMap(\.completedAt).max() : nil
    return VStack(alignment: .leading, spacing: Zoom.px(4)) {
      Button { expanded.toggle() } label: {
        HStack(spacing: Zoom.px(12)) {
          Image(systemName: "arrow.triangle.branch").foregroundStyle(.purple)
          VStack(alignment: .leading, spacing: 1) {
            Text(label).font(.scaled(12, weight: .semibold))
            Text(summary).font(.scaled(11)).lineLimit(1)
              .foregroundStyle(active ? Theme.info : failed ? Theme.error : Theme.mutedForeground)
          }
          Spacer(minLength: 0)
          SubagentElapsed(status: active ? "running" : "completed", startedAt: start, completedAt: active ? nil : end)
          Image(systemName: expanded ? "chevron.up" : "chevron.down").font(.scaled(11)).foregroundStyle(Theme.mutedForeground)
        }
        .padding(.vertical, Zoom.px(8))
        .foregroundStyle(Theme.foreground)
        .opacity(expanded || active ? 1 : 0.55)
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .accessibilityLabel(label)
      .accessibilityValue(summary)
      if expanded {
        VStack(alignment: .leading, spacing: Zoom.px(4)) {
          ForEach(row.members) { agentRow($0) }
        }
      }
    }
  }

  /// V2LifecycleRow.tsx `STATUS_VISUALS` labels.
  static func label(_ status: String) -> String {
    switch status {
    case "pending": "Queued"
    case "running": "Running"
    case "waiting": "Waiting"
    case "idle": "Idle · resumable"
    case "completed": "Completed"
    case "failed": "Failed"
    case "cancelled", "interrupted": "Stopped"
    default: status.capitalized
    }
  }

  /// subagentDisplay.ts `summarizeSubagentStatuses`: "2 working · 1 done".
  static func summary(_ statuses: [String]) -> String {
    var counts = (working: 0, done: 0, failed: 0, stopped: 0, idle: 0)
    for status in statuses {
      switch status {
      case "pending", "running", "waiting": counts.working += 1
      case "completed": counts.done += 1
      case "failed": counts.failed += 1
      case "idle": counts.idle += 1
      default: counts.stopped += 1
      }
    }
    return [
      (counts.working, "working"), (counts.done, "done"), (counts.failed, "failed"), (counts.stopped, "stopped"),
      (counts.idle, "idle"),
    ]
    .filter { $0.0 > 0 }.map { "\($0.0) \($0.1)" }.joined(separator: " · ")
  }
}

/// AgentElapsed.tsx: a live agent's time so far, ticking once a second; a
/// settled one's total; nothing before it starts.
struct SubagentElapsed: View {
  let status: String
  let startedAt: Double?
  let completedAt: Double?

  var body: some View {
    Group {
      if let startedAt, TranscriptRow.Agent.live(status) {
        TimelineView(.periodic(from: .now, by: 1)) { context in
          Text(Self.format(context.date.timeIntervalSince1970 * 1000 - startedAt))
        }
      } else if let startedAt, let completedAt {
        Text(Self.format(completedAt - startedAt))
      }
    }
    .font(.scaled(12)).monospacedDigit().foregroundStyle(Theme.mutedForeground)
  }

  /// AgentElapsed.tsx `formatElapsedSeconds`.
  static func format(_ ms: Double) -> String {
    let seconds = max(0, Int(ms / 1000))
    let (minutes, hours) = (seconds / 60, seconds / 3600)
    if minutes == 0 { return "\(seconds)s" }
    if hours == 0 { return "\(minutes)m \(String(format: "%02d", seconds % 60))s" }
    return "\(hours)h \(String(format: "%02d", minutes % 60))m"
  }
}

struct PlanRowView: View {
  let row: TranscriptRow
  let implement: () -> Void
  let inNewThread: () -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: Zoom.px(8)) {
      Label("Proposed plan", systemImage: "list.bullet.clipboard").font(.ui(.subheadline).bold())
      MarkdownView(text: row.body)
      if !row.streaming {
        HStack {
          Button("Implement", action: implement).buttonStyle(.borderedProminent)
          Button("Implement in new thread", action: inNewThread)
        }
        .controlSize(.small)
      }
    }
    .padding(Zoom.px(10))
    .background(.blue.opacity(0.06), in: RoundedRectangle(cornerRadius: Zoom.px(8)))
  }
}

/// Side questions: answered beside the thread, never interrupting it.
struct SideQuestionsView: View {
  let thread: ThreadModel
  @State private var question = ""
  @State private var replyingTo: String?

  var body: some View {
    VStack(alignment: .leading, spacing: Zoom.px(8)) {
      Text("Side questions").font(.ui(.headline))
      ScrollView {
        VStack(alignment: .leading, spacing: Zoom.px(10)) {
          if thread.sideThreads.isEmpty {
            Text("Ask something about this thread without interrupting it.").foregroundStyle(.secondary)
          }
          ForEach(thread.sideThreads, id: \.id) { side in
            VStack(alignment: .leading, spacing: Zoom.px(4)) {
              ForEach(Array(side.messages.enumerated()), id: \.offset) { _, message in
                if message.role == "user" {
                  Text(message.text).bold()
                } else {
                  MarkdownView(text: message.text.isEmpty ? "…" : message.text)
                }
              }
              HStack {
                Button("Follow up") { replyingTo = side.id }
                Button("Delete", role: .destructive) { Task { await thread.deleteSide(side.id) } }
              }
              .buttonStyle(.borderless).font(.ui(.caption))
            }
            .padding(Zoom.px(8))
            .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: Zoom.px(6)))
          }
        }
      }
      HStack {
        TextField(replyingTo == nil ? "Ask a side question" : "Follow up", text: $question)
          .textFieldStyle(.roundedBorder)
          .onSubmit(ask)
        Button("Ask", action: ask).disabled(question.trimmingCharacters(in: .whitespaces).isEmpty)
      }
    }
    .padding(Zoom.px(12))
    .frame(width: Zoom.px(440), height: Zoom.px(420))
  }

  private func ask() {
    let (text, side) = (question, replyingTo)
    question = ""
    replyingTo = nil
    Task { await thread.askSide(text, sideThreadId: side) }
  }
}

/// Which transcript row is under the pointer (it shows its message actions)
/// and which one's text is selectable (the last one hovered). Each row
/// observes only its own flags, so the pointer crossing rows while the reader
/// scrolls re-renders those two rows, not the whole transcript.
@MainActor final class TranscriptHover {
  @Observable final class Row {
    var hovered = false
    var selectable = false
  }

  private var rows: [String: Row] = [:]
  private var hovered: String?
  private var selectable: String?

  func row(_ id: String) -> Row {
    if let row = rows[id] { return row }
    let row = Row()
    row.hovered = hovered == id
    row.selectable = selectable == id
    rows[id] = row
    return row
  }

  func pointer(_ inside: Bool, row id: String) {
    if inside {
      if hovered != id { set(\.hovered, from: hovered, to: id); hovered = id }
      if selectable != id { set(\.selectable, from: selectable, to: id); selectable = id }
    } else if hovered == id {
      set(\.hovered, from: id, to: nil)
      hovered = nil
    }
  }

  private func set(_ flag: ReferenceWritableKeyPath<Row, Bool>, from old: String?, to new: String?) {
    if let old { rows[old]?[keyPath: flag] = false }
    if let new { row(new)[keyPath: flag] = true }
  }
}

private struct HoverableRow<Content: View>: View {
  let state: TranscriptHover.Row
  @ViewBuilder let content: (Bool) -> Content

  var body: some View {
    content(state.hovered)
      .environment(\.transcriptSelectable, state.selectable)
      .environment(\.transcriptRowHovered, state.hovered)
  }
}
