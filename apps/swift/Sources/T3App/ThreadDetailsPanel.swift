import AppKit
import SwiftUI
import T3Core

/// What the thread view needs from its environment and project.
struct ThreadContext {
  var projectTitle = ""
  var environmentLabel = ""
  /// `server.getConfig` `availableEditors`.
  var editors: [String] = []
  /// The thread's worktree, else the project folder.
  var cwd: String?
  /// Why the environment is not live, while it reconnects.
  var connectionIssue: String?
  /// Another thread's title from the sidebar, for lineage labels.
  var threadTitle: (String) -> String? = { _ in nil }
  /// Another thread's shell from the server snapshot, for a subagent's live status.
  var threadShell: (String) -> JSON? = { _ in nil }
}

/// The web's thread details card (ThreadDetailsPanel.tsx): workspace, version
/// control and lineage sections in one rounded card beside the transcript.
struct ThreadDetailsPanel: View {
  let thread: ThreadModel
  let context: ThreadContext
  let sourceControl: () -> SourceControlModel?
  let openThread: (String) -> Void
  let openChanges: () -> Void
  @State private var git: SourceControlModel?
  @State private var showingGit = false
  @State private var showingSide = false
  @State private var showingPrevious = false
  @State private var reviewing: PullRequestRef?
  @AppStorage("preferredEditor") private var preferredEditor = ""

  static var width: CGFloat { Zoom.px(280) }

  /// openPullRequestLink.ts: in the app's review view unless the setting is
  /// off or ⌘ is held; links the app cannot resolve open in the browser.
  private func open(_ link: PullRequestLink) {
    if ClientSettings.pullRequestLinksOpenInApp, !NSEvent.modifierFlags.contains(.command),
      let key = ThreadCommands.pullRequestKey(link.url), let projectId = thread.projectId
    {
      reviewing = PullRequestRef(projectId: projectId, host: key.host, repository: key.repository, number: key.number)
    } else if let url = URL(string: link.url) {
      NSWorkspace.shared.open(url)
    }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      section(separated: false) {
        DetailsRow(icon: "laptopcomputer", title: context.environmentLabel)
        if let cwd = context.cwd, let editor {
          DetailsRow(icon: "arrow.up.forward.app", title: "Open in \(Self.editorLabel(editor))") {
            Task { try? await thread.connection.call("shell.openInEditor", payload: ["cwd": .string(cwd), "editor": .string(editor)]) }
          } menu: {
            ForEach(context.editors, id: \.self) { id in
              Button(Self.editorLabel(id)) { preferredEditor = id }
            }
          }
        }
      }
      section(separated: true) {
        // The checkout's live branch, as the web's branch picker shows it.
        DetailsRow(icon: "arrow.triangle.branch", title: git?.branch ?? thread.branch ?? "No branch") {
          showingGit = true
        }
        .popover(isPresented: $showingGit) {
          if let git { SourceControlView(model: git, thread: thread) }
        }
        ForEach(thread.pullRequestLinks) { link in
          PullRequestDetailsRow(link: link) { open(link) }
        }
        DetailsRow(icon: "doc.badge.plus", title: "Changes", action: openChanges, trailing: {
          if let totals = git?.changeTotals {
            HStack(spacing: Zoom.px(4)) {
              Text("+\(totals.insertions.formatted())").foregroundStyle(Theme.success)
              Text("−\(totals.deletions.formatted())").foregroundStyle(Theme.error)
            }
            .font(.scaled(12, design: .monospaced))
          }
        })
        .disabled(thread.checkpoints.isEmpty)
        DetailsRow(icon: "bubble.left.and.bubble.right", title: "Side questions") { showingSide = true } trailing: {
          if !thread.sideThreads.isEmpty { Text("\(thread.sideThreads.count)").foregroundStyle(Theme.mutedForeground) }
        }
        .popover(isPresented: $showingSide) { SideQuestionsView(thread: thread) }
      }
      if thread.parentThreadId != nil || !thread.subagents.isEmpty {
        lineage
      }
    }
    .frame(width: Self.width)
    .background(Theme.card, in: RoundedRectangle(cornerRadius: Zoom.px(24)))
    .overlay { RoundedRectangle(cornerRadius: Zoom.px(24)).strokeBorder(Theme.border, lineWidth: 1) }
    .shadow(color: .black.opacity(0.05), radius: 12, y: 4)
    // One model for the row, the totals and the popover, following git status while the panel is shown.
    // The folder is known only once the thread loads, and a reconnect brings a new connection.
    .task(id: GitKey(cwd: context.cwd, connection: ObjectIdentifier(thread.connection))) {
      git = sourceControl()
      await git?.run()
    }
    .shortcutHandlers([
      // The web's branch picker sits under the composer; here it is this row's popover.
      "composer.branch": {
        showingGit = true
        return true
      }
    ])
    .sheet(item: $reviewing) { reviewing in
      PullRequestDetailView(model: PullRequestModel(ref: reviewing, connection: thread.connection)) { self.reviewing = nil }
    }
  }

  private struct GitKey: Equatable {
    let cwd: String?
    let connection: ObjectIdentifier
  }

  private var editor: String? {
    context.editors.contains(preferredEditor) ? preferredEditor : context.editors.first { $0 != "file-manager" } ?? context.editors.first
  }

  private var lineage: some View {
    let agents = thread.subagents.map { agent in
      (agent: agent, status: agent.lineageStatus(child: agent.childThreadId.flatMap(context.threadShell)))
    }
    let previous = agents.filter { SubagentSummary.finished($0.status) }
    let failed = previous.filter { $0.status == "failed" }.count
    let active = agents.filter { !SubagentSummary.finished($0.status) }
    let running = active.filter { $0.status == "running" }.count
    return section(separated: true) {
      Text(running == 0 ? "Lineage" : "Lineage · \(running) running")
        .font(.scaled(11, weight: .medium)).foregroundStyle(Theme.mutedForeground)
        .frame(minHeight: Zoom.px(32), alignment: .leading).padding(.horizontal, Zoom.px(6))
      if let parent = thread.parentThreadId {
        DetailsRow(icon: "arrow.turn.left.up", title: context.threadTitle(parent) ?? "Parent thread") { openThread(parent) }
      }
      ForEach(active, id: \.agent.id) { agentRow($0.agent, status: $0.status) }
      if !previous.isEmpty {
        Button { showingPrevious.toggle() } label: {
          HStack(spacing: Zoom.px(8)) {
            Text("Previous agents (\(previous.count))")
            Rectangle().fill(Theme.border).frame(height: 1)
            if failed > 0 { Text("\(failed) failed").foregroundStyle(Theme.error) }
            Image(systemName: showingPrevious ? "chevron.up" : "chevron.down").font(.scaled(10))
          }
          .font(.scaled(12)).foregroundStyle(Theme.mutedForeground)
          .padding(.horizontal, Zoom.px(6)).frame(height: Zoom.px(28)).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        if showingPrevious { ForEach(previous, id: \.agent.id) { agentRow($0.agent, status: $0.status) } }
      }
    }
  }

  private func agentRow(_ agent: SubagentSummary, status: String) -> some View {
    DetailsRow(
      icon: status == "failed"
        ? "exclamationmark.circle" : SubagentSummary.finished(status) ? "checkmark.circle" : "circle.dotted",
      title: agent.title
    ) {
      if let child = agent.childThreadId { openThread(child) }
    }
    .disabled(agent.childThreadId == nil)
  }

  private func section<Content: View>(separated: Bool, @ViewBuilder content: () -> Content) -> some View {
    VStack(alignment: .leading, spacing: 0, content: content)
      .padding(.horizontal, Zoom.px(8)).padding(.top, Zoom.px(8)).padding(.bottom, Zoom.px(10))
      .overlay(alignment: .top) { if separated { Rectangle().fill(Theme.border.opacity(0.65)).frame(height: 1) } }
  }

  /// packages/contracts/src/editor.ts labels, for the ids most servers report.
  static func editorLabel(_ id: String) -> String {
    let labels = [
      "cursor": "Cursor", "vscode": "VS Code", "vscode-insiders": "VS Code Insiders", "zed": "Zed",
      "windsurf": "Windsurf", "file-manager": "Finder", "xcode": "Xcode", "sublime": "Sublime Text",
    ]
    return labels[id] ?? id.prefix(1).uppercased() + id.dropFirst()
  }
}

/// `THREAD_DETAILS_PANEL_ROW_CLASS`: 32pt tall, 13pt medium text at 80%,
/// a muted 16pt icon, and a soft fill on hover.
struct DetailsRow<Trailing: View, Menu: View>: View {
  let icon: String
  let title: String
  var action: (() -> Void)?
  @ViewBuilder var trailing: Trailing
  @ViewBuilder var menu: Menu
  @State private var hovering = false

  var body: some View {
    HStack(spacing: 0) {
      Button { action?() } label: {
        HStack(spacing: Zoom.px(10)) {
          Image(systemName: icon).font(.scaled(13)).foregroundStyle(Theme.mutedForeground).frame(width: Zoom.px(16))
          Text(title).lineLimit(1).truncationMode(.tail)
          Spacer(minLength: Zoom.px(4))
          trailing
        }
        .padding(.horizontal, Zoom.px(10))
        .frame(maxHeight: .infinity)
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .allowsHitTesting(action != nil)
      if Menu.self != EmptyView.self {
        Rectangle().fill(Theme.border.opacity(0.65)).frame(width: 1, height: Zoom.px(16))
        SwiftUI.Menu { menu } label: {
          Image(systemName: "chevron.down").font(.scaled(11)).foregroundStyle(Theme.mutedForeground)
        }
        .accessibilityLabel("More options for \(title)")
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
        .frame(width: Zoom.px(32))
      }
    }
    .font(.scaled(13, weight: .medium))
    .foregroundStyle(Theme.foreground.opacity(0.8))
    .frame(height: Zoom.px(32))
    .background(hovering ? Color.primary.opacity(0.05) : .clear, in: RoundedRectangle(cornerRadius: Zoom.px(8)))
    .onHover { hovering = $0 }
  }
}

extension DetailsRow where Trailing == EmptyView, Menu == EmptyView {
  init(icon: String, title: String, action: (() -> Void)? = nil) {
    self.init(icon: icon, title: title, action: action, trailing: { EmptyView() }, menu: { EmptyView() })
  }
}

extension DetailsRow where Menu == EmptyView {
  init(icon: String, title: String, action: (() -> Void)? = nil, @ViewBuilder trailing: () -> Trailing) {
    self.init(icon: icon, title: title, action: action, trailing: trailing, menu: { EmptyView() })
  }
}

extension DetailsRow where Trailing == EmptyView {
  init(icon: String, title: String, action: (() -> Void)? = nil, @ViewBuilder menu: () -> Menu) {
    self.init(icon: icon, title: title, action: action, trailing: { EmptyView() }, menu: menu)
  }
}

/// ThreadDetailsPrRow: state-coloured icon, title, then number and checks.
private struct PullRequestDetailsRow: View {
  let link: PullRequestLink
  let open: () -> Void
  @State private var hovering = false

  var body: some View {
    Button(action: open) {
      HStack(alignment: .top, spacing: Zoom.px(10)) {
        Image(systemName: "arrow.triangle.pull").font(.scaled(13)).foregroundStyle(stateColor).frame(width: Zoom.px(16))
        VStack(alignment: .leading, spacing: Zoom.px(4)) {
          Text(link.title).lineLimit(1)
          HStack(spacing: Zoom.px(10)) {
            Text("#\(link.number)")
            if let checks = link.checks {
              Label(checks.capitalized, systemImage: PullRequestDetailView.checkIcon(checks))
                .foregroundStyle(PullRequestDetailView.checkColor(checks))
            }
          }
          .font(.scaled(12)).foregroundStyle(Theme.mutedForeground)
        }
        Spacer(minLength: 0)
      }
      .font(.scaled(13, weight: .medium))
      .foregroundStyle(Theme.foreground.opacity(0.8))
      .padding(.horizontal, Zoom.px(10)).padding(.vertical, Zoom.px(7))
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .background(hovering ? Color.primary.opacity(0.05) : .clear, in: RoundedRectangle(cornerRadius: Zoom.px(8)))
    .onHover { hovering = $0 }
    .help(link.url)
  }

  private var stateColor: Color {
    switch link.state {
    case "merged": .purple
    case "closed": Theme.error
    default: Theme.success
    }
  }
}
