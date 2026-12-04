import SwiftUI
import T3Core
import T3Net

extension AppModel {
  /// `server.updateSettings`; the reply is the full ServerSettings. The change
  /// applies at once so controls move under the pointer; the reply replaces
  /// it, and a failure puts the old settings back.
  @discardableResult func updateSettings(_ payload: JSON) async -> Bool {
    guard let connection = viewConnection else { return false }
    let previous = serverSettings
    let optimistic = Self.applying(payload, to: previous)
    serverSettings = optimistic
    do {
      serverSettings = try await connection.call("server.updateSettings", payload: payload)
      actionError = nil
      return true
    } catch {
      // A settings push that landed meanwhile is the server's truth; keep it.
      if serverSettings == optimistic { serverSettings = previous }
      actionError = "\(error)"
      return false
    }
  }

  /// A local stand-in for the server's `applyServerSettingsPatch`: objects
  /// merge, `null` removes, and an instance mutation replaces that instance.
  private static func applying(_ payload: JSON, to settings: JSON) -> JSON {
    var result = merge(settings, payload["patch"] ?? [:])
    if let mutation = payload["providerInstanceMutation"], let id = mutation["instanceId"]?.string {
      var instances = result["providerInstances"]?.object ?? [:]
      instances[id] = mutation["operation"]?.string == "remove" ? nil : mutation["instance"] ?? instances[id]
      result = result.setting("providerInstances", .object(instances))
    }
    return result
  }

  private static func merge(_ base: JSON, _ patch: JSON) -> JSON {
    guard case .object(let fields) = patch else { return patch }
    var object = base.object ?? [:]
    for (key, value) in fields {
      object[key] = value.isNull ? nil : merge(object[key] ?? .null, value)
    }
    return .object(object)
  }

  func settingToggle(_ key: String) -> Binding<Bool> {
    Binding(
      get: { self.serverSettings[key]?.bool ?? false },
      set: { value in Task { await self.updateSettings(SettingsPatch.set(key, .bool(value))) } })
  }

  /// A string setting for a Picker; the empty tag stands for `null`.
  func settingChoice(_ key: String) -> Binding<String> {
    Binding(
      get: { self.serverSettings[key]?.string ?? "" },
      set: { value in
        Task { await self.updateSettings(SettingsPatch.set(key, value.isEmpty ? .null : .string(value))) }
      })
  }
}

/// Server values are Effect `Option`s on the wire: `{_tag: "Some", value}`.
private func someValue(_ value: JSON?) -> JSON? { value?["_tag"]?.string == "Some" ? value?["value"] : nil }

/// `{instanceId, model}` from the enabled providers; `noneLabel` offers `nil`.
struct ModelSelectionPicker: View {
  let title: String
  let model: AppModel
  let selection: JSON?
  var noneLabel: String?
  let onChange: (JSON?) -> Void

  private static func tag(_ instanceId: String, _ model: String) -> String { "\(instanceId)\n\(model)" }

  var body: some View {
    let current = selection.flatMap { value in
      value["instanceId"]?.string.map { Self.tag($0, value["model"]?.string ?? "") }
    } ?? ""
    let known = Set(model.providers.flatMap { provider in provider.models.map { Self.tag(provider.id, $0.id) } })
    Picker(
      title,
      selection: Binding(
        get: { current },
        set: { tag in
          let parts = tag.split(separator: "\n", maxSplits: 1).map(String.init)
          onChange(parts.count == 2 ? SettingsPatch.selection(instanceId: parts[0], model: parts[1]) : nil)
        })
    ) {
      if let noneLabel { Text(noneLabel).tag("") }
      if !current.isEmpty, !known.contains(current) {
        Text(current.replacingOccurrences(of: "\n", with: " · ")).tag(current)
      }
      ForEach(model.providers) { provider in
        Section(provider.name) {
          ForEach(provider.models) { item in Text(item.name).tag(Self.tag(provider.id, item.id)) }
        }
      }
    }
  }
}

/// The server-stored parts of Settings → General.
struct GeneralServerSettingsSections: View {
  let model: AppModel
  private static let settleDays = [1, 2, 3, 5, 7, 14, 30, 60, 90]

  var body: some View {
    let settings = model.serverSettings
    SettingsSection("New threads") {
      SettingsRow("Model", description: "The model new threads start with.") {
        ModelSelectionPicker(
          title: "Model", model: model, selection: settings["defaultModelSelection"], noneLabel: "Automatic"
        ) { value in Task { await model.updateSettings(SettingsPatch.set("defaultModelSelection", value ?? .null)) } }
        .settingsPicker()
      }
      SettingsRow("Permissions") {
        Picker("Permissions", selection: model.settingChoice("defaultRuntimeMode")) {
          ForEach(ComposerSettings.runtimeModes, id: \.id) { Text($0.label).tag($0.id) }
        }
        .settingsPicker()
      }
      SettingsRow("Workspace") {
        Picker("Workspace", selection: model.settingChoice("defaultThreadEnvMode")) {
          Text("Default").tag("")
          Text("Project folder").tag("local")
          Text("New worktree").tag("worktree")
        }
        .settingsPicker()
      }
      SettingsRow("Submodules in new worktrees") {
        Picker("Submodules in new worktrees", selection: model.settingChoice("worktreeSubmodules")) {
          Text("Default").tag("")
          Text("All, recursively").tag("recursive")
          Text("Top level only").tag("top-level")
          Text("None").tag("none")
        }
        .settingsPicker()
      }
      SettingsToggleRow("New worktrees start from the remote branch", isOn: model.settingToggle("newWorktreesStartFromOrigin"))
      SettingsRow("Add Project starts in") {
        SettingsTextField(value: settings["addProjectBaseDirectory"]?.string ?? "", placeholder: "~/") { value in
          await model.updateSettings(SettingsPatch.set("addProjectBaseDirectory", .string(value.trimmingCharacters(in: .whitespacesAndNewlines))))
        }
      }
    }
    SettingsSection("Usage limits") {
      SettingsToggleRow("Spend a banked Codex reset near the limit", isOn: model.settingToggle("autoResetCodexUsage"))
      SettingsToggleRow("Resume limited threads at the reset time", isOn: model.settingToggle("autoResumeLimitedThreads"))
      SettingsToggleRow("Snooze limited threads until the reset time", isOn: model.settingToggle("snoozeLimitedThreads"))
      SettingsToggleRow("Switch accounts at limits", isOn: model.settingToggle("switchLimitedAccounts"))
      SettingsToggleRow("Spread delegated tasks across accounts", isOn: model.settingToggle("spreadDelegatedTasks"))
      SettingsToggleRow("Compact idle Claude threads before the cache expires", isOn: model.settingToggle("compactIdleThreads"))
    }
    if model.capabilities["threadAutoSettlement"]?.bool == true {
      SettingsSection("Auto-settle") {
        SettingsToggleRow("Settle a thread when its pull request merges", isOn: model.settingToggle("sidebarAutoSettleOnMerge"))
        let days = settings["sidebarAutoSettleAfterDays"]?.int ?? 0
        SettingsRow("Settle inactive threads after") {
          Picker(
            "Settle inactive threads after",
            selection: Binding(
              get: { days },
              set: { value in Task { await model.updateSettings(SettingsPatch.autoSettleAfterDays(value == 0 ? nil : value)) } })
          ) {
            Text("Never").tag(0)
            ForEach(Self.settleDays.contains(days) || days == 0 ? Self.settleDays : [days] + Self.settleDays, id: \.self) {
              Text($0 == 1 ? "1 day" : "\($0) days").tag($0)
            }
          }
          .settingsPicker()
        }
        if days != 0 {
          SettingsToggleRow("Keep threads with a pull request", isOn: model.settingToggle("sidebarAutoSettleKeepPullRequests"))
        }
      }
    }
    SettingsSection("Behavior") {
      SettingsRow("Response streaming") {
        Picker("Response streaming", selection: model.settingChoice("responseStreamingMode")) {
          Text("By paragraph").tag("paragraph")
          Text("Whole turn").tag("turn")
        }
        .settingsPicker()
      }
      let profile = settings["backgroundActivity"]?["profile"]?.string ?? "balanced"
      SettingsRow("Background activity") {
        Picker(
          "Background activity",
          selection: Binding(
            get: { profile },
            set: { value in Task { await model.updateSettings(SettingsPatch.backgroundProfile(value)) } })
        ) {
          Text("Balanced").tag("balanced")
          Text("Performance").tag("performance")
          Text("Battery saver").tag("battery-saver")
          if profile == "custom" { Text("Custom").tag("custom") }
        }
        .settingsPicker()
      }
      SettingsRow("Git fetch interval", description: "Refresh remote branch status in the background.") {
        IntervalField(model: model, seconds: SettingsPatch.intervalSeconds(settings, "automaticGitFetchInterval"),
          patch: SettingsPatch.gitFetchInterval)
      }
      SettingsRow(
        "Provider health interval",
        description:
          "Refresh provider availability, versions, and auth state. Model catalog updates follow Provider update checks."
      ) {
        IntervalField(model: model, seconds: SettingsPatch.intervalSeconds(settings, "providerHealthRefreshInterval"),
          patch: SettingsPatch.providerHealthInterval)
      }
      SettingsToggleRow("Check providers for updates and new models", isOn: model.settingToggle("enableProviderUpdateChecks"))
      SettingsToggleRow("Continue interrupted threads after a server restart", isOn: model.settingToggle("continueThreadsAfterServerUpdate"))
      if let selection = settings["textGenerationModelSelection"], !selection.isNull {
        SettingsRow("Text generation model") {
          ModelSelectionPicker(title: "Text generation model", model: model, selection: selection) { value in
            guard let value, let instanceId = value["instanceId"]?.string, let id = value["model"]?.string else { return }
            Task { await model.updateSettings(SettingsPatch.textGenerationModel(instanceId: instanceId, model: id)) }
          }
          .settingsPicker()
        }
      }
    }
  }
}

/// Settings → Source control: tools on the server host, GitHub accounts and
/// token, Git behavior, branch names, and agent-written text.
struct SourceControlSettingsView: View {
  let model: AppModel
  @State private var discovery: JSON = .null
  @State private var scanning = false
  @State private var tokenHost = "github.com"
  @State private var token = ""

  var body: some View {
    let settings = model.serverSettings
    let github = settings["sourceControlHosts"]?["github"] ?? .null
    SettingsSection("Tools on the server") {
      SettingsGhostButton(title: scanning ? "Scanning…" : "Rescan") { Task { await scan() } }.disabled(scanning)
    } content: {
      ForEach((discovery["versionControlSystems"]?.array ?? []) + (discovery["sourceControlProviders"]?.array ?? []), id: \.["kind"]?.string) { tool in
        SettingsRow(tool["label"]?.string ?? tool["kind"]?.string ?? "") {
          Text(Self.toolStatus(tool)).font(Theme.Text.xs).foregroundStyle(Theme.mutedForeground)
        }
      }
      if discovery.isNull { SettingsRow(scanning ? "Scanning…" : "No tools found") }
    }
    .task { await scan() }
    SettingsSection("GitHub accounts") {
      let accounts = discovery["sourceControlProviders"]?.array?.first { $0["kind"]?.string == "github" }?["auth"]?["accounts"]?.array ?? []
      let hosts = Array(Set(accounts.compactMap { $0["host"]?.string })).sorted()
      if hosts.isEmpty {
        SettingsRow("No signed-in hosts", description: "Sign in with `gh auth login` on the server host, then rescan.")
      }
      ForEach(hosts, id: \.self) { host in
        let choice = github["hosts"]?[host]
        let logins = accounts.filter {
          $0["host"]?.string == host && $0["authenticated"]?.bool == true && $0["environmentVariable"] == nil
        }.compactMap { $0["account"]?.string }
        SettingsRow(host, description: "Use this host for pull requests and the account that acts on it.") {
          Picker("Account on \(host)", selection: Binding(
            get: { choice?["account"]?.string ?? "" },
            set: { value in
              Task { await model.updateSettings(SettingsPatch.githubHost(current: github["hosts"], host: host, account: .some(value.isEmpty ? nil : value))) }
            })
          ) {
            Text("Active gh account").tag("")
            ForEach(logins, id: \.self) { Text($0).tag($0) }
          }
          .settingsPicker()
          SettingsSwitch(isOn: Binding(
            get: { choice?["enabled"]?.bool ?? true },
            set: { value in Task { await model.updateSettings(SettingsPatch.githubHost(current: github["hosts"], host: host, enabled: value)) } }))
        }
      }
    }
    SettingsSection("GitHub token") {
      ForEach((github["tokens"]?.object ?? [:]).keys.sorted(), id: \.self) { host in
        SettingsRow("Saved for \(host)") {
          Button("Remove", role: .destructive) {
            Task { await model.updateSettings(SettingsPatch.githubToken(current: github["tokens"], host: host, token: "")) }
          }
          .controlSize(.small)
        }
      }
      SettingsRow("Add a token", description: "Stored on the server host and never sent back to this app.") {
        TextField("", text: $tokenHost, prompt: Text("Host")).textFieldStyle(.roundedBorder).frame(width: 120)
        SecureField("", text: $token, prompt: Text("Token")).textFieldStyle(.roundedBorder).frame(width: 160)
        Button("Save") {
          Task {
            if await model.updateSettings(SettingsPatch.githubToken(current: github["tokens"], host: tokenHost, token: token)) {
              token = ""
            }
          }
        }
        .controlSize(.small)
        .disabled(token.trimmingCharacters(in: .whitespaces).isEmpty || tokenHost.trimmingCharacters(in: .whitespaces).isEmpty)
      }
    }
    SettingsSection("Git") {
      SettingsToggleRow("Automatically pull", isOn: model.settingToggle("defaultAutoPull"))
      SettingsRow("Git fetch interval", description: "Refresh remote branch status in the background.") {
        IntervalField(model: model, seconds: SettingsPatch.intervalSeconds(settings, "automaticGitFetchInterval"),
          patch: SettingsPatch.gitFetchInterval)
      }
      SettingsRow("Default merge method") {
        Picker("Default merge method", selection: model.settingChoice("pullRequestMergeMethod")) {
          Text("Repository default").tag("")
          Text("Merge commit").tag("merge")
          Text("Squash").tag("squash")
          Text("Rebase").tag("rebase")
        }
        .settingsPicker()
      }
      SettingsToggleRow("Remove agent credits when merging", isOn: model.settingToggle("removeAgentCreditsOnMerge"))
    }
    SettingsSection("Worktree branch naming") {
      SettingsRow("Naming") {
        Picker("Naming", selection: model.settingChoice("branchNamingMode")) {
          Text("Prefix and task").tag("static")
          Text("Semantic").tag("semantic")
          Text("Custom instructions").tag("custom")
        }
        .settingsPicker()
      }
      switch settings["branchNamingMode"]?.string {
      case "static":
        SettingsRow("Branch prefix") {
          SettingsTextField(value: settings["branchNamePrefix"]?.string ?? "", placeholder: "No prefix") {
            await model.updateSettings(SettingsPatch.set("branchNamePrefix", .string($0.trimmingCharacters(in: .whitespacesAndNewlines))))
          }
        }
      case "custom":
        SettingsRow("Instructions") {
          SettingsTextField(value: settings["branchNameInstructions"]?.string ?? "", width: 384, multiline: true) {
            await model.updateSettings(SettingsPatch.set("branchNameInstructions", .string($0.trimmingCharacters(in: .whitespacesAndNewlines))))
          }
        }
      default: EmptyView()
      }
    }
    let style = settings["sourceControlWritingStyle"] ?? .null
    let mode = style["mode"]?.string ?? "repo_conventions"
    let instructions = style["customInstructions"]?.string ?? ""
    let followTemplates = style["followChangeRequestTemplates"]?.bool ?? true
    SettingsSection("Commit and pull request writing") {
      SettingsRow("Style") {
        Picker("Style", selection: Binding(
          get: { mode },
          set: { value in
            Task { await model.updateSettings(SettingsPatch.writingStyle(mode: value, customInstructions: instructions, followTemplates: followTemplates)) }
          })
        ) {
          Text("Repository conventions").tag("repo_conventions")
          Text("Conventional Commits").tag("conventional_commits")
          Text("Custom").tag("custom")
        }
        .settingsPicker()
      }
      if mode == "custom" {
        SettingsRow("Instructions") {
          SettingsTextField(value: instructions, width: 384, multiline: true) {
            await model.updateSettings(SettingsPatch.writingStyle(mode: mode, customInstructions: $0, followTemplates: followTemplates))
          }
        }
      }
      SettingsToggleRow("Follow pull request templates", isOn: Binding(
        get: { followTemplates },
        set: { value in
          Task { await model.updateSettings(SettingsPatch.writingStyle(mode: mode, customInstructions: instructions, followTemplates: value)) }
        }))
      SettingsRow("Writer model") {
        ModelSelectionPicker(
          title: "Writer model", model: model, selection: settings["sourceControlWriterModelSelection"],
          noneLabel: "Text generation model"
        ) { value in Task { await model.updateSettings(SettingsPatch.set("sourceControlWriterModelSelection", value ?? .null)) } }
        .settingsPicker()
      }
    }
    SettingsSection("Review guides (beta)") {
      SettingsToggleRow("Write review guides for pull requests", isOn: model.settingToggle("reviewGuidesEnabled"))
      SettingsRow("Review guide model") {
        ModelSelectionPicker(
          title: "Review guide model", model: model, selection: settings["reviewGuideModelSelection"],
          noneLabel: "Text generation model"
        ) { value in Task { await model.updateSettings(SettingsPatch.set("reviewGuideModelSelection", value ?? .null)) } }
        .settingsPicker()
      }
      SettingsRow("Instructions") {
        SettingsTextField(value: settings["reviewGuideInstructions"]?.string ?? "", width: 384, multiline: true) {
          await model.updateSettings(SettingsPatch.set("reviewGuideInstructions", .string($0.trimmingCharacters(in: .whitespacesAndNewlines))))
        }
      }
    }
    SettingsErrorRow(model: model)
  }

  static func toolStatus(_ tool: JSON) -> String {
    guard tool["status"]?.string == "available" else { return "Not installed" }
    let auth = tool["auth"]
    return [
      someValue(tool["version"])?.string,
      auth.flatMap { auth in
        auth["status"]?.string == "authenticated"
          ? someValue(auth["account"])?.string.map { "signed in as \($0)" } ?? "signed in"
          : auth["status"]?.string.map { $0.replacingOccurrences(of: "_", with: " ") }
      },
    ].compactMap { $0 }.joined(separator: " · ")
  }

  private func scan() async {
    guard let connection = model.viewConnection else { return }
    scanning = true
    defer { scanning = false }
    if let result = try? await connection.call("server.discoverSourceControl", payload: [:]) { discovery = result }
  }
}

/// Settings → Integrations.
struct IntegrationsSettingsView: View {
  let model: AppModel

  var body: some View {
    SettingsSection("Browser") {
      SettingsToggleRow(
        "Agent browser access", description: "Allow agents to use the shared browser. Applies when an agent session next starts.",
        isOn: model.settingToggle("enableAgentBrowserAccess"))
    }
    SettingsSection("Pull requests") { PullRequestLinksSettingRow() }
    SettingsErrorRow(model: model)
  }
}

/// Settings → Projects: names and per-project new-thread defaults.
struct ProjectsSettingsView: View {
  let model: AppModel

  var body: some View {
    let overrides = model.serverSettings["projectSettingsOverrides"] ?? .null
    ForEach(model.sections.flatMap { $0.members.map(\.projectId) }, id: \.self) { projectId in
      let project = model.project(projectId) ?? .null
      let entry = overrides[projectId]
      SettingsSection(project["workspaceRoot"]?.string ?? projectId) {
        SettingsRow("Name") {
          SettingsTextField(value: project["title"]?.string ?? "") {
            await model.renameProject(projectId, title: $0.trimmingCharacters(in: .whitespacesAndNewlines))
          }
        }
        SettingsRow("Model") {
          ModelSelectionPicker(
            title: "Model", model: model, selection: entry?["defaultModelSelection"], noneLabel: "Environment default"
          ) { value in save(projectId, "defaultModelSelection", value) }
          .settingsPicker()
        }
        SettingsRow("Workspace") {
          Picker("Workspace", selection: Binding(
            get: { entry?["defaultThreadEnvMode"]?.string ?? "" },
            set: { value in save(projectId, "defaultThreadEnvMode", value.isEmpty ? nil : .string(value)) })
          ) {
            Text("Environment default").tag("")
            Text("Project folder").tag("local")
            Text("New worktree").tag("worktree")
          }
          .settingsPicker()
        }
      }
    }
    SettingsErrorRow(model: model)
  }

  private func save(_ projectId: String, _ key: String, _ value: JSON?) {
    let current = model.serverSettings["projectSettingsOverrides"]?[projectId]
    Task { await model.updateSettings(SettingsPatch.projectOverride(current: current, projectId: projectId, key: key, value: value)) }
  }
}

/// Settings → Diagnostics: server processes, resource history, trace summary
/// and OpenTelemetry export.
struct DiagnosticsSettingsView: View {
  let model: AppModel
  @State private var processes: JSON = .null
  @State private var history: JSON = .null
  @State private var traces: JSON = .null
  @State private var loading = false

  var body: some View {
    let observability = model.serverSettings["observability"] ?? .null
    SettingsSection("Processes") {
      SettingsGhostButton(title: loading ? "Loading…" : "Refresh") { Task { await load() } }.disabled(loading)
    } content: {
      if let error = someValue(processes["error"])?["message"]?.string { SettingsRow("Unavailable", description: error) }
      SettingsRow("Server process") { value(processes["serverPid"]?.int.map(String.init) ?? "—") }
      SettingsRow("Child processes") {
        value("\(processes["processCount"]?.int ?? 0) · \(StorageSettingsView.bytes(processes["totalRssBytes"]?.number)) · \(Self.percent(processes["totalCpuPercent"]?.number))")
      }
      ForEach(processes["processes"]?.array ?? [], id: \.["pid"]?.int) { process in
        HStack {
          Text(process["command"]?.string ?? "").font(Theme.Text.mono).lineLimit(1).truncationMode(.middle)
            .padding(.leading, CGFloat(process["depth"]?.int ?? 0) * 12)
          Spacer()
          value("\(process["pid"]?.int ?? 0) · \(Self.percent(process["cpuPercent"]?.number)) · \(StorageSettingsView.bytes(process["rssBytes"]?.number))")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
      }
      let buckets = history["buckets"]?.array ?? []
      SettingsRow("Last hour peak") {
        value("\(Self.percent(buckets.compactMap { $0["maxCpuPercent"]?.number }.max())) CPU · \(StorageSettingsView.bytes(buckets.compactMap { $0["maxRssBytes"]?.number }.max())) memory")
      }
    }
    .task { await load() }
    SettingsSection("Traces") {
      if let error = someValue(traces["error"])?["message"]?.string { SettingsRow("Unavailable", description: error) }
      SettingsRow("Spans") { value("\(traces["recordCount"]?.int ?? 0)") }
      SettingsRow("Failures · interruptions · slow") {
        value("\(traces["failureCount"]?.int ?? 0) · \(traces["interruptionCount"]?.int ?? 0) · \(traces["slowSpanCount"]?.int ?? 0)")
      }
      ForEach((traces["commonFailures"]?.array ?? []).prefix(5), id: \.["name"]?.string) { failure in
        SettingsRow("\(failure["name"]?.string ?? "") ×\(failure["count"]?.int ?? 0)", description: failure["cause"]?.string)
      }
      // Read-only snapshot rows with no id of their own; position is identity enough.
      ForEach(Array((traces["latestWarningAndErrorLogs"]?.array ?? []).prefix(5).enumerated()), id: \.offset) { _, log in
        SettingsRow(log["level"]?.string ?? "", description: log["message"]?.string)
      }
      if let path = traces["traceFilePath"]?.string {
        SettingsRow("Trace file") {
          Text(path).font(Theme.Text.mono).foregroundStyle(Theme.mutedForeground).textSelection(.enabled).lineLimit(1).truncationMode(.middle)
        }
      }
    }
    SettingsSection("OpenTelemetry export") {
      let traces = observability["otlpTracesUrl"]?.string ?? ""
      let metrics = observability["otlpMetricsUrl"]?.string ?? ""
      let logs = observability["otlpLogsUrl"]?.string ?? ""
      SettingsRow("Traces URL") {
        SettingsTextField(value: traces, placeholder: "Off") {
          await model.updateSettings(SettingsPatch.observability(traces: $0, metrics: metrics, logs: logs))
        }
      }
      SettingsRow("Metrics URL") {
        SettingsTextField(value: metrics, placeholder: "Off") {
          await model.updateSettings(SettingsPatch.observability(traces: traces, metrics: $0, logs: logs))
        }
      }
      SettingsRow("Logs URL") {
        SettingsTextField(value: logs, placeholder: "Off") {
          await model.updateSettings(SettingsPatch.observability(traces: traces, metrics: metrics, logs: $0))
        }
      }
    }
    SettingsErrorRow(model: model)
  }

  static func percent(_ value: Double?) -> String { value.map { String(format: "%.1f%%", $0) } ?? "—" }

  private func value(_ text: String) -> some View {
    Text(text).font(Theme.Text.xs).foregroundStyle(Theme.mutedForeground).monospacedDigit()
  }

  private func load() async {
    guard let connection = model.viewConnection else { return }
    loading = true
    defer { loading = false }
    async let processes = try? connection.call("server.getProcessDiagnostics", payload: [:])
    async let history = try? connection.call(
      "server.getResourceTelemetryHistory", payload: ["windowMs": 3_600_000, "bucketMs": 300_000])
    async let traces = try? connection.call("server.getTraceDiagnostics", payload: [:])
    self.processes = await processes ?? .null
    self.history = await history ?? .null
    self.traces = await traces ?? .null
  }
}

/// Seconds for a background interval; 0 turns it off. Needs a server with the
/// RpcAuthorization fix: older ones answer Duration patches with a Defect.
struct IntervalField: View {
  let model: AppModel
  let seconds: Int
  let patch: (Int) -> JSON

  var body: some View {
    SettingsTextField(value: String(seconds), width: 80) { text in
      guard let value = Int(text.trimmingCharacters(in: .whitespaces)), value >= 0 else { return }
      await model.updateSettings(patch(value))
    }
    Text(seconds == 0 ? "seconds (off)" : "seconds").font(Theme.Text.xs).foregroundStyle(Theme.mutedForeground)
  }
}
