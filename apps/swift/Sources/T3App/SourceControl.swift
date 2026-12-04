import AppKit
import SwiftUI
import T3Core
import T3Net

/// Git state for one working directory (`subscribeVcsStatus`) and the stacked
/// commit / push / PR actions (`git.runStackedAction`).
@MainActor @Observable
final class SourceControlModel {
  struct File: Identifiable, Equatable {
    let path: String
    let insertions: Int
    let deletions: Int
    var id: String { path }
  }

  struct Totals: Equatable {
    let insertions: Int
    let deletions: Int
  }

  struct PullRequest: Equatable {
    let number: Int
    let title: String
    let state: String
    let url: String
  }

  var branch: String?
  var isRepo = true
  var files: [File] = []
  /// Branch changes against its base when known, else the working tree (GitActionsControl `changesTotals`).
  var changeTotals: Totals?
  var ahead = 0
  var behind = 0
  var hasUpstream = false
  var pr: PullRequest?
  var progress: [String] = []
  var running = false
  var error: String?

  @ObservationIgnored private let connection: RpcConnection
  @ObservationIgnored let cwd: String
  @ObservationIgnored private let threadId: String?
  @ObservationIgnored private let projectId: String?

  init(connection: RpcConnection, cwd: String, threadId: String?, projectId: String?) {
    self.connection = connection
    self.cwd = cwd
    self.threadId = threadId
    self.projectId = projectId
  }

  /// Follows `subscribeVcsStatus` until the calling task is cancelled.
  func run() async {
    do {
      for try await events in connection.stream("subscribeVcsStatus", payload: ["cwd": .string(cwd), "includeRemote": true]) {
        for event in events { apply(event) }
      }
    } catch {
      if !Task.isCancelled { self.error = "\(error)" }
    }
  }

  private func apply(_ event: JSON) {
    if let local = event["local"] { applyLocal(local) }
    if let remote = event["remote"] { applyRemote(remote) }
  }

  private func applyLocal(_ local: JSON) {
    isRepo = local["isRepo"]?.bool ?? false
    branch = local["refName"]?.string
    if let totals = local["branchChanges"] ?? local["workingTree"] {
      changeTotals = Totals(insertions: Int(totals["insertions"]?.number ?? 0), deletions: Int(totals["deletions"]?.number ?? 0))
    }
    files = (local["workingTree"]?["files"]?.array ?? []).compactMap { file in
      file["path"]?.string.map {
        File(path: $0, insertions: Int(file["insertions"]?.number ?? 0), deletions: Int(file["deletions"]?.number ?? 0))
      }
    }
  }

  private func applyRemote(_ remote: JSON) {
    guard !remote.isNull else {
      hasUpstream = false
      pr = nil
      return
    }
    hasUpstream = remote["hasUpstream"]?.bool ?? false
    ahead = Int(remote["aheadCount"]?.number ?? 0)
    behind = Int(remote["behindCount"]?.number ?? 0)
    if let request = remote["pr"], !request.isNull {
      pr = PullRequest(
        number: Int(request["number"]?.number ?? 0), title: request["title"]?.string ?? "",
        state: request["state"]?.string ?? "", url: request["url"]?.string ?? "")
    } else {
      pr = nil
    }
  }

  var branches: [String] = []

  func loadBranches() async {
    let result = try? await connection.call("vcs.listRefs", payload: ["cwd": .string(cwd), "refKind": "local", "limit": 200])
    branches = (result?["refs"]?.array ?? []).compactMap { $0["name"]?.string }
  }

  func switchBranch(_ name: String) async {
    do {
      _ = try await connection.call("vcs.switchRef", payload: ["cwd": .string(cwd), "refName": .string(name)])
      error = nil
    } catch {
      self.error = "\(error)"
    }
  }

  func createBranch(_ name: String) async {
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return }
    do {
      _ = try await connection.call(
        "vcs.createRef", payload: ["cwd": .string(cwd), "refName": .string(trimmed), "switchRef": true])
      error = nil
      await loadBranches()
    } catch {
      self.error = "\(error)"
    }
  }

  /// `vcs.init` for a project folder that is not a repository yet.
  func initialize() async {
    do {
      _ = try await connection.call("vcs.init", payload: ["cwd": .string(cwd)])
      error = nil
    } catch {
      self.error = "\(error)"
    }
  }

  func pull() async {
    running = true
    defer { running = false }
    do {
      _ = try await connection.call("vcs.pull", payload: ["cwd": .string(cwd)])
      progress = ["Pulled"]
      error = nil
    } catch {
      self.error = "\(error)"
    }
  }

  /// commit, push, create_pr, commit_push, commit_push_pr. True when the action finished without an error.
  @discardableResult func run(_ action: String, message: String?) async -> Bool {
    running = true
    progress = []
    error = nil
    defer { running = false }
    var input: [String: JSON] = [
      "actionId": .string(UUID().uuidString.lowercased()), "cwd": .string(cwd), "action": .string(action),
    ]
    if let message, !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      input["commitMessage"] = .string(message.trimmingCharacters(in: .whitespacesAndNewlines))
    }
    if let threadId { input["threadId"] = .string(threadId) }
    if let projectId { input["projectId"] = .string(projectId) }
    do {
      for try await events in connection.stream("git.runStackedAction", payload: .object(input)) {
        for event in events {
          switch event["kind"]?.string {
          case "phase_started": progress.append("→ \(event["phase"]?.string ?? "")")
          case "hook_output": progress.append(event["text"]?.string ?? "")
          case "action_finished": progress.append("Done")
          case "action_failed": error = event["message"]?.string ?? "Failed"
          default: break
          }
        }
      }
    } catch {
      self.error = "\(error)"
    }
    return error == nil
  }
}

struct SourceControlView: View {
  let model: SourceControlModel
  /// The thread whose linked pull requests (`thread.pullRequests`) are shown.
  let thread: ThreadModel
  @State private var message = ""
  @State private var newBranch = ""
  @State private var creatingBranch = false
  @State private var linking = false
  @State private var linkURL = ""
  @State private var linkError: String?
  @State private var reviewing: PullRequestRef?

  /// The review view for a pull request URL on this thread's project.
  private func review(_ url: String) -> some View {
    Button("Review") {
      if let key = ThreadCommands.pullRequestKey(url), let projectId = thread.projectId {
        reviewing = PullRequestRef(projectId: projectId, host: key.host, repository: key.repository, number: key.number)
      }
    }
    .buttonStyle(.borderless).font(.ui(.caption))
  }

  var body: some View {
    VStack(alignment: .leading, spacing: Zoom.px(10)) {
      if !model.isRepo {
        Text("This folder is not a git repository.").foregroundStyle(.secondary)
        Button("Initialize repository") { Task { await model.initialize() } }
      } else {
        HStack {
          Menu {
            ForEach(model.branches, id: \.self) { branch in
              Button(branch) { Task { await model.switchBranch(branch) } }.disabled(branch == model.branch)
            }
            Divider()
            Button("New branch…") { creatingBranch = true }
          } label: {
            Label(model.branch ?? "detached", systemImage: "arrow.triangle.branch").font(.ui(.headline))
          }
          .menuStyle(.borderlessButton)
          .fixedSize()
          .task { await model.loadBranches() }
          Spacer()
          if model.hasUpstream {
            Text("↑\(model.ahead) ↓\(model.behind)").monospacedDigit().foregroundStyle(.secondary)
          }
          Button("Pull") { Task { await model.pull() } }.disabled(model.running || model.behind == 0)
        }
        if let pr = model.pr {
          HStack {
            Link(destination: URL(string: pr.url) ?? URL(string: "about:blank")!) {
              Label("#\(pr.number) \(pr.title) (\(pr.state))", systemImage: "arrow.triangle.pull")
            }
            review(pr.url)
          }
        }
        ForEach(thread.pullRequestLinks) { link in
          HStack {
            if let url = URL(string: link.url) {
              Link(destination: url) { Label(link.title, systemImage: "link") }.font(.ui(.caption))
            }
            if let state = link.state { Text(state).font(.ui(.caption2)).foregroundStyle(.secondary) }
            Spacer()
            review(link.url)
            Button("Unlink") { Task { await thread.unlinkPullRequest(link) } }.buttonStyle(.borderless).font(.ui(.caption))
          }
        }
        Button("Link pull request…") { linking = true }.buttonStyle(.borderless).font(.ui(.caption))
        if let linkError { Text(linkError).font(.ui(.caption)).foregroundStyle(.red) }
        Divider()
        Text(model.files.isEmpty ? "No uncommitted changes" : "\(model.files.count) changed files")
          .font(.ui(.subheadline))
        ScrollView {
          VStack(alignment: .leading, spacing: 2) {
            ForEach(model.files) { file in
              HStack {
                Text(file.path).font(.ui(.caption).monospaced()).lineLimit(1).truncationMode(.middle)
                Spacer()
                Text("+\(file.insertions)").foregroundStyle(.green).font(.ui(.caption))
                Text("−\(file.deletions)").foregroundStyle(.red).font(.ui(.caption))
              }
            }
          }
        }
        .frame(maxHeight: Zoom.px(160))
        TextField("Commit message (generated when empty)", text: $message, axis: .vertical)
          .textFieldStyle(.roundedBorder).lineLimit(1...4)
        HStack {
          Button("Commit") { commit("commit") }.disabled(model.files.isEmpty)
          Button("Commit & push") { commit("commit_push") }.disabled(model.files.isEmpty)
          Button("Commit, push & PR") { commit("commit_push_pr") }.disabled(model.files.isEmpty)
        }
        .disabled(model.running)
        HStack {
          Button("Push") { Task { await model.run("push", message: nil) } }.disabled(model.ahead == 0 && model.hasUpstream)
          Button("Create PR") { Task { await model.run("create_pr", message: nil) } }.disabled(model.pr != nil)
          if model.running { ProgressView().controlSize(.small) }
        }
        .disabled(model.running)
        if !model.progress.isEmpty {
          Text(model.progress.suffix(6).joined(separator: "\n")).font(.ui(.caption).monospaced()).foregroundStyle(.secondary)
        }
      }
      if let error = model.error { Text(error).font(.ui(.caption)).foregroundStyle(.red).textSelection(.enabled) }
    }
    .padding(Zoom.px(12))
    .frame(width: Zoom.px(460))
    .sheet(item: $reviewing) { reviewing in
      PullRequestDetailView(model: PullRequestModel(ref: reviewing, connection: thread.connection)) { self.reviewing = nil }
    }
    .alert("Link pull request", isPresented: $linking) {
      TextField("https://github.com/owner/repo/pull/123", text: $linkURL)
      Button("Link") {
        let url = linkURL
        linkURL = ""
        Task { linkError = await thread.linkPullRequest(url) ? nil : "That is not a pull request URL." }
      }
      Button("Cancel", role: .cancel) {}
    }
    .alert("New branch", isPresented: $creatingBranch) {
      TextField("Branch name", text: $newBranch)
      Button("Create") { Task { await model.createBranch(newBranch) } }
      Button("Cancel", role: .cancel) {}
    }
  }

  private func commit(_ action: String) {
    Task { if await model.run(action, message: message) { message = "" } }
  }
}
