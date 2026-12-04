import AppKit
import SwiftUI
import T3Core
import T3Net
import UniformTypeIdentifiers

struct ThreadView: View {
  let model: ThreadModel
  let providers: [ProviderOption]
  var openThread: (String) -> Void = { _ in }
  var sourceControl: () -> SourceControlModel? = { nil }
  var terminal: () -> TerminalModel? = { nil }
  @State private var shell: TerminalModel?
  @State private var showingPreview = false
  var assist = ComposerAssist()
  @State private var showingSide = false
  @Environment(\.keybindings) private var bindings
  @State private var git: SourceControlModel?
  @State private var finding = false
  @State private var findQuery = ""
  @State private var found = ThreadModel.FindResult()
  /// Rows rendered from the end. A bottom-anchored LazyVStack measures every
  /// row above the viewport, so long threads open in time proportional to
  /// their length; a window keeps that work constant.
  @State private var window = ThreadView.page
  /// Follow streamed growth only while the reader is at the bottom, so scrolling
  /// up to read earlier output is never yanked back down.
  @State private var atBottom = true
  @State private var diffTarget: DiffTarget?
  @State private var restoring: (checkpointId: String, files: Bool)?

  static let page = Int(ProcessInfo.processInfo.environment["T3_WINDOW"] ?? "") ?? 60

  var body: some View {
    VStack(spacing: 0) {
      if finding {
        HStack(spacing: 6) {
          Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
          TextField("Find in thread", text: $findQuery)
            .textFieldStyle(.roundedBorder)
            .onSubmit { Task { found = await model.find(findQuery, index: found.entryId == nil ? 0 : found.index + 1) } }
          Text(found.total == 0 ? (findQuery.isEmpty ? "" : "No matches") : "\(found.index + 1) of \(found.total)")
            .font(.caption).foregroundStyle(.secondary).monospacedDigit()
          Button { Task { found = await model.find(findQuery, index: max(0, found.index - 1)) } } label: { Image(systemName: "chevron.up") }
            .disabled(found.total == 0)
          Button { Task { found = await model.find(findQuery, index: (found.index + 1) % max(found.total, 1)) } } label: { Image(systemName: "chevron.down") }
            .disabled(found.total == 0)
          Button("Done") {
            finding = false
            found = ThreadModel.FindResult()
          }
          .keyboardShortcut(.cancelAction)
        }
        .buttonStyle(.borderless)
        .padding(8)
        .background(.bar)
        .task(id: findQuery) {
          try? await Task.sleep(for: .milliseconds(250))
          if Task.isCancelled { return }
          found = await model.find(findQuery, index: 0)
        }
      }
      ScrollViewReader { proxy in
        ScrollView {
          LazyVStack(alignment: .leading, spacing: 10) {
            if model.rows.count > window || model.hasMoreHistory {
              ProgressView().controlSize(.small).frame(maxWidth: .infinity)
                .onAppear {
                  let anchor = model.rows.suffix(window).first?.id
                  Task {
                    // Everything loaded is already on screen: page in older history.
                    if model.rows.count <= window { await model.loadEarlier() }
                    window += ThreadView.page
                    if let anchor { proxy.scrollTo(anchor, anchor: .top) }
                  }
                }
            }
            ForEach(model.rows.suffix(window)) { row in
              if let checkpointId = row.checkpointId {
                RowView(row: row).id(row.id)
                  .onTapGesture { diffTarget = DiffTarget(checkpointId: checkpointId, title: row.title) }
                  .contextMenu {
                    Button("Show changes") { diffTarget = DiffTarget(checkpointId: checkpointId, title: row.title) }
                    Divider()
                    if model.hasWorktree {
                      Button("Restore conversation and files…") { restoring = (checkpointId, true) }
                        .disabled(model.running)
                    }
                    Button("Restore conversation only…") { restoring = (checkpointId, false) }
                      .disabled(model.running)
                  }
                  .help("Click to see this turn's changes")
              } else if row.hasOutput {
                CommandRowView(row: row, thread: model).id(row.id)
              } else if row.kind == .subagent {
                SubagentRowView(row: row, open: openThread).id(row.id)
              } else if row.kind == .plan, let planId = row.planId {
                PlanRowView(row: row) {
                  Task { await model.implementPlan(planId: planId, markdown: row.body) }
                } inNewThread: {
                  Task { if let id = await model.implementPlanInNewThread(planId: planId, markdown: row.body) { openThread(id) } }
                }
                .id(row.id)
              } else if row.kind == .assistant, row.completed, !model.running {
                RowView(row: row).id(row.id)
                  .contextMenu {
                    Button("Fork from here") {
                      Task { if let id = await model.fork(runId: row.runId) { openThread(id) } }
                    }
                  }
              } else {
                RowView(row: row).id(row.id)
              }
            }
          }
          .padding(16)
        }
        .defaultScrollAnchor(.bottom)
        // The bottom anchor places the first load; follow only rows that
        // arrive later, so opening a thread lays out once.
        .onChange(of: model.rows.last?.id) { previous, last in
          if previous != nil, let last { proxy.scrollTo(last, anchor: .bottom) }
        }
        .onChange(of: model.rows.last?.revision) {
          if atBottom, let last = model.rows.last?.id { proxy.scrollTo(last, anchor: .bottom) }
        }
        .onChange(of: found.entryId) { _, entry in
          guard let entry, let position = model.rows.firstIndex(where: { $0.id == entry }) else { return }
          window = max(window, model.rows.count - position)
          DispatchQueue.main.async { proxy.scrollTo(entry, anchor: .center) }
        }
        .onScrollGeometryChange(for: Bool.self) { geometry in
          geometry.contentOffset.y + geometry.containerSize.height >= geometry.contentSize.height - 48
        } action: { _, isAtBottom in
          atBottom = isAtBottom
        }
      }
      if let error = model.error {
        Text(error).font(.caption).foregroundStyle(.red).padding(.horizontal).lineLimit(3)
      }
      ForEach(model.pendingRequests) { request in
        PendingRequestView(request: request, thread: model)
      }
      if !model.queue.queued.isEmpty {
        QueueView(thread: model)
      }
      if let shell {
        Divider()
        TerminalPanel(model: shell) { self.shell = nil }
      }
      // `T3_TERMINAL_INPUT` opens the terminal and types into it, for scripted checks.
      Color.clear.frame(height: 0).task(id: model.rows.count) {
        if shell == nil, Debug.environment["T3_TERMINAL_INPUT"] != nil { shell = terminal() }
      }
      Divider()
      ComposerView(
        settings: model.settings, providers: providers, running: model.running, assist: assist,
        onSend: { text, images in Task { await model.send(text, images: images) } },
        onQueue: { text in Task { await model.enqueue(text) } },
        onStop: { Task { await model.interrupt() } },
        onModelSelection: { selection in Task { await model.setModelSelection(selection) } },
        onRuntimeMode: { mode in Task { await model.setRuntimeMode(mode) } },
        onInteractionMode: { mode in Task { await model.setInteractionMode(mode) } })
    }
    .navigationTitle(model.deleted ? "Deleted thread" : model.title)
    .modifier(PreviewHost(threadId: model.threadId, shown: $showingPreview))
    .background {
      Button("") { finding = true }
        .shortcut("chat.find", bindings, fallback: KeyboardShortcut("f", modifiers: .command)).hidden()
    }
    .toolbar {
      if let parent = model.parentThreadId {
        Button { openThread(parent) } label: { Label("Parent thread", systemImage: "arrow.turn.left.up") }
          .help("Open the thread this one came from")
      }
      Button { shell = shell == nil ? terminal() : nil } label: {
        Label("Terminal", systemImage: "terminal")
      }
      .shortcut("terminal.toggle", bindings, fallback: KeyboardShortcut("j", modifiers: .command))
      .help("Toggle the thread's terminal (⌘J)")
      Button { showingPreview.toggle() } label: {
        Label("Browser", systemImage: "globe")
      }
      .shortcut("preview.toggle", bindings, fallback: KeyboardShortcut("j", modifiers: [.command, .shift]))
      .help("Toggle the thread's browser (⇧⌘J)")
      Button { git = sourceControl() } label: {
        Label("Source control", systemImage: "arrow.triangle.branch")
      }
      .help("Branch, changes, commit, push and pull requests")
      .popover(isPresented: Binding(get: { git != nil }, set: { if !$0 { git = nil } })) {
        if let git { SourceControlView(model: git, thread: model) }
      }
      Button { showingSide = true } label: {
        Label("Side questions", systemImage: "bubble.left.and.bubble.right")
      }
      .help("Ask a side question without interrupting the thread")
      .popover(isPresented: $showingSide) { SideQuestionsView(thread: model) }
      Button {
        diffTarget = DiffTarget(checkpointId: nil, title: "All changes in this thread")
      } label: {
        Label("Changes", systemImage: "plusminus")
      }
      .disabled(model.checkpoints.isEmpty)
      .help("Show every change this thread made")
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
      restoring?.files == true ? "Restore conversation and files?" : "Restore conversation only?",
      isPresented: Binding(get: { restoring != nil }, set: { if !$0 { restoring = nil } })
    ) {
      Button("Restore", role: .destructive) {
        if let restoring { Task { await model.restore(checkpointId: restoring.checkpointId, restoreFiles: restoring.files) } }
        restoring = nil
      }
    } message: {
      Text(
        restoring?.files == true
          ? "Turns after this checkpoint are rolled back, and the workspace files return to this point."
          : "Turns after this checkpoint are rolled back. Workspace files are left as they are.")
    }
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
        Text(target.title).font(.headline)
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
    .frame(minWidth: 760, minHeight: 520)
    .task {
      do {
        files = DiffFile.parse(try await thread.diff(checkpointId: target.checkpointId))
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
                Text(file.path).font(.callout.monospaced().bold())
                Text("+\(file.additions)").foregroundStyle(.green)
                Text("−\(file.deletions)").foregroundStyle(.red)
                Spacer()
              }
              .padding(.horizontal, 12).padding(.vertical, 6)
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
      .font(.system(size: 12, design: .monospaced))
      .foregroundStyle(line.kind == .hunk ? Color.blue : Color.primary)
      .padding(.horizontal, 12)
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

  var body: some View {
    VStack(spacing: 0) {
      ContentUnavailableView(
        "New thread", systemImage: "square.and.pencil",
        description: Text("in \(model.project(projectId)?["title"]?.string ?? "project")"))
      HStack(spacing: 10) {
        Picker("Workspace", selection: $model.draftUsesWorktree) {
          Text("Project folder").tag(false)
          Text("New worktree").tag(true)
        }
        .pickerStyle(.segmented)
        .fixedSize()
        .disabled(model.draftBranches.isEmpty)
        if model.draftUsesWorktree, !model.draftBranches.isEmpty {
          Picker("from", selection: Binding(get: { model.draftBaseRef ?? "" }, set: { model.draftBaseRef = $0 })) {
            ForEach(model.draftBranches, id: \.self) { Text($0).tag($0) }
          }
          .fixedSize()
        }
        Spacer()
      }
      .controlSize(.small)
      .padding(.horizontal, 12)
      .padding(.bottom, 8)
      Divider()
      ComposerView(
        settings: model.draftSettings, providers: model.providers, running: false,
        assist: model.composerAssist(projectId: projectId, cwd: nil),
        onSend: { text, images in Task { await model.launchDraft(text: text, images: images) } },
        onStop: {},
        onModelSelection: { model.draftSettings.modelSelection = $0 },
        onRuntimeMode: { model.draftSettings.runtimeMode = $0 },
        onInteractionMode: { model.draftSettings.interactionMode = $0 })
    }
    .navigationTitle("New thread")
  }
}

struct RowView: View {
  let row: TranscriptRow

  var body: some View {
    switch row.kind {
    case .user:
      VStack(alignment: .trailing, spacing: 6) {
        if !row.attachments.isEmpty {
          HStack(spacing: 6) {
            Spacer(minLength: 80)
            ForEach(row.attachments) { AttachmentThumb(attachment: $0) }
          }
        }
        if !row.body.isEmpty {
          HStack {
            Spacer(minLength: 80)
            Text(row.body)
              .textSelection(.enabled)
              .padding(10)
              .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
          }
        }
      }
    case .assistant:
      MarkdownView(text: row.body)
    case .reasoning:
      Text(row.body.isEmpty ? "Thinking…" : row.body)
        .font(.callout).italic().foregroundStyle(.secondary).lineLimit(row.streaming ? nil : 3)
    case .tool, .notice:
      VStack(alignment: .leading, spacing: 2) {
        Text(row.title).font(.callout.monospaced()).foregroundStyle(.secondary).lineLimit(2)
        if !row.body.isEmpty { Text(row.body).font(.callout).foregroundStyle(.secondary) }
      }
    case .error:
      Text(row.body).foregroundStyle(.red).textSelection(.enabled)
    case .todo:
      VStack(alignment: .leading, spacing: 4) {
        Text(row.title).font(.subheadline.bold())
        Text(row.body).font(.callout).textSelection(.enabled)
      }
      .padding(8)
      .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 6))
    case .subagent, .plan:
      Text(row.title).font(.callout)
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
        Text("Archived threads").font(.headline)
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
                    Button("Delete…", role: .destructive) { deleting = thread }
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
    .frame(minWidth: 520, minHeight: 420)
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
    VStack(alignment: .leading, spacing: 4) {
      Button {
        expanded.toggle()
      } label: {
        HStack(spacing: 4) {
          Image(systemName: expanded ? "chevron.down" : "chevron.right").font(.caption2)
          Text(row.title).font(.callout.monospaced()).lineLimit(expanded ? nil : 2)
        }
        .foregroundStyle(.secondary)
      }
      .buttonStyle(.plain)
      if expanded {
        ScrollView {
          Text(output.isEmpty ? (running ? "Waiting for output…" : "No output") : output)
            .font(.system(size: 11, design: .monospaced))
            .frame(maxWidth: .infinity, alignment: .leading)
            .textSelection(.enabled)
            .padding(8)
        }
        .defaultScrollAnchor(.bottom)
        .frame(maxHeight: 260)
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 6))
        if let failed { Text(failed).font(.caption).foregroundStyle(.red) }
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

  var body: some View {
    HStack(alignment: .top, spacing: 8) {
      Image(systemName: "arrow.triangle.branch").foregroundStyle(.purple)
      VStack(alignment: .leading, spacing: 2) {
        Text(row.title).font(.callout).lineLimit(3)
        if !row.body.isEmpty { Text(row.body).font(.caption).foregroundStyle(.secondary).lineLimit(4) }
      }
      Spacer()
      if let child = row.childThreadId {
        Button("Open") { open(child) }.buttonStyle(.borderless)
      }
    }
    .padding(8)
    .background(.purple.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
  }
}

struct PlanRowView: View {
  let row: TranscriptRow
  let implement: () -> Void
  let inNewThread: () -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      Label("Proposed plan", systemImage: "list.bullet.clipboard").font(.subheadline.bold())
      MarkdownView(text: row.body)
      if !row.streaming {
        HStack {
          Button("Implement", action: implement).buttonStyle(.borderedProminent)
          Button("Implement in new thread", action: inNewThread)
        }
        .controlSize(.small)
      }
    }
    .padding(10)
    .background(.blue.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
  }
}

/// Side questions: answered beside the thread, never interrupting it.
struct SideQuestionsView: View {
  let thread: ThreadModel
  @State private var question = ""
  @State private var replyingTo: String?

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text("Side questions").font(.headline)
      ScrollView {
        VStack(alignment: .leading, spacing: 10) {
          if thread.sideThreads.isEmpty {
            Text("Ask something about this thread without interrupting it.").foregroundStyle(.secondary)
          }
          ForEach(thread.sideThreads, id: \.id) { side in
            VStack(alignment: .leading, spacing: 4) {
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
              .buttonStyle(.borderless).font(.caption)
            }
            .padding(8)
            .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 6))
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
    .padding(12)
    .frame(width: 440, height: 420)
  }

  private func ask() {
    let (text, side) = (question, replyingTo)
    question = ""
    replyingTo = nil
    Task { await thread.askSide(text, sideThreadId: side) }
  }
}
