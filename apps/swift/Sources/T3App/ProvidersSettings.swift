import AppKit
import SwiftUI
import T3Core

/// What each driver's settings schema shows in the Runtime card
/// (packages/contracts/src/settings.ts, packages/provider-*/src/settings.ts).
enum ProviderDriver {
  struct Field: Identifiable {
    let key: String
    let title: String
    var description: String?
    var placeholder = ""
    /// `clearWhenEmpty: "persist"` keeps an empty string instead of removing the key.
    var persistEmpty = false
    var secret = false
    var options: [(value: String, label: String)] = []
    var id: String { key }
  }

  /// providerDriverMeta.ts order.
  static let order = ["codex", "claudeAgent", "cursor", "grok", "opencode", "antigravity", "muse", "pi", "acpRegistry"]

  static func label(_ driver: String) -> String? {
    [
      "codex": "Codex", "claudeAgent": "Claude", "cursor": "Cursor", "grok": "Grok", "opencode": "OpenCode",
      "antigravity": "Antigravity", "muse": "Muse Code", "pi": "Pi", "acpRegistry": "ACP Registry",
    ][driver]
  }

  static func badge(_ driver: String) -> String? { driver == "muse" ? "Beta" : nil }

  /// `DEFAULT_DISABLED_PROVIDER_DRIVERS`.
  static func enabledByDefault(_ driver: String) -> Bool {
    !["cursor", "grok", "muse", "pi", "opencode", "antigravity"].contains(driver)
  }

  /// Environment variables with their own Setup row (`environmentFields`).
  static func environmentFields(_ driver: String) -> [Field] {
    driver == "cursor"
      ? [Field(key: "CURSOR_API_KEY", title: "Cursor API key", description: "Optional. Overrides browser sign-in for this provider.", placeholder: "Paste API key", secret: true)]
      : []
  }

  static func fields(_ driver: String, config: JSON?) -> [Field] {
    let binary = { (description: String, placeholder: String) in
      Field(key: "binaryPath", title: "Binary path", description: description, placeholder: placeholder)
    }
    switch driver {
    case "codex":
      return [
        binary("Path to the Codex binary used by this instance.", "codex"),
        Field(key: "homePath", title: "CODEX_HOME path", description: "Custom Codex home and config directory.", placeholder: "~/.codex"),
        Field(
          key: "shadowHomePath", title: "Shadow home path",
          description: "Account-specific Codex home. Keeps auth.json separate while sharing state from CODEX_HOME.",
          placeholder: "~/.codex-t3/personal"),
        Field(key: "launchArgs", title: "Launch arguments", description: "Additional CLI arguments passed to codex app-server on session start."),
      ]
    case "claudeAgent":
      return [
        binary("Path to the Claude binary used by this instance.", "claude"),
        Field(
          key: "homePath", title: "CLAUDE_CONFIG_DIR path",
          description: "Custom Claude home and config directory. Keeps .claude.json and .claude separate.", placeholder: "~/.claude"),
        Field(
          key: "shadowHomePath", title: "Account directory",
          description: "Account-specific Claude config directory. Keeps this login separate while sharing conversations and settings from the CLAUDE_CONFIG_DIR path.",
          placeholder: "~/.claude-t3/personal"),
        Field(
          key: "autoCompactWindow", title: "Auto-compact after",
          description: "Compact after 100,000 to 1,000,000 tokens. Leave empty to use Claude's default.", placeholder: "e.g. 300000"),
        Field(key: "launchArgs", title: "Launch arguments", description: "Additional CLI arguments passed on session start.", placeholder: "e.g. --chrome"),
      ]
    case "grok": return [binary("Path to the Grok CLI binary.", "grok")]
    case "muse": return [binary("Path to the Muse Code binary on this environment. Sign in with muse login on that host.", "muse")]
    case "pi":
      return [
        binary("Path to the Pi coding agent binary.", "pi"),
        Field(key: "launchArgs", title: "Launch arguments", description: "Additional CLI arguments passed to pi --mode rpc on session start."),
      ]
    case "opencode":
      return [
        binary("Path to the OpenCode binary.", "opencode"),
        Field(key: "serverUrl", title: "Server URL", description: "Leave blank to let T3 Code spawn the server when needed.", placeholder: "http://127.0.0.1:4096"),
        Field(key: "serverPassword", title: "Server password", description: "Stored separately on the host.", placeholder: "Optional", secret: true),
      ]
    case "antigravity":
      return [
        Field(
          key: "authMethod", title: "Sign-in method", description: "Google accounts use your subscription; API keys and Agent Platform bill usage.",
          options: [
            ("oauth-personal", "Google account"), ("oauth-business", "Gemini Enterprise"), ("gemini-api-key", "Gemini API key"),
            ("agent-platform", "Agent Platform (Vertex AI)"),
          ]),
        Field(key: "apiKey", title: "API key", description: "Gemini or Vertex AI express key. Stored separately on the host.", placeholder: "Optional", secret: true),
        Field(
          key: "gcpProject", title: "GCP project", description: "Required for Gemini Enterprise. Agent Platform uses it when no API key is set.",
          placeholder: "my-project-id"),
        Field(key: "gcpLocation", title: "GCP location", description: "Region for Gemini Enterprise or Agent Platform.", placeholder: "us-central1"),
        Field(
          key: "binaryPath", title: "Binary path", description: "Custom ACP executable. Leave empty to select automatically.",
          placeholder: "Automatic", persistEmpty: true),
      ]
    case "acpRegistry":
      let source = Field(key: "source", title: "ACP source", options: [("registry", "ACP Registry"), ("local", "Local command")])
      if config?["source"]?.string == "local" {
        return [source, Field(key: "commandPath", title: "Executable", description: "Executable name or path on this environment.", placeholder: "e.g. dsh")]
      }
      return [
        source,
        Field(
          key: "agentId", title: "Registry agent ID", description: "Agent identifier from the official ACP Registry, for example 'devin'.",
          placeholder: "devin", persistEmpty: true),
        Field(
          key: "commandPath", title: "Executable override",
          description: "Executable on this environment. For registry agents, this overrides the distribution executable while keeping its arguments and environment.",
          placeholder: "Registry default"),
        Field(
          key: "authMethodId", title: "Authentication method",
          description: "Optional ACP authentication method ID. By default, the first agent-managed method is selected.", placeholder: "auto"),
      ]
    default: return []
    }
  }

  /// ProviderSettingsForm.tsx `nextProviderConfigWithFieldValue`.
  static func config(_ config: JSON?, setting field: Field, to value: String) -> JSON? {
    var base = config?.object ?? [:]
    let empty = value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    base[field.key] = empty && !field.persistEmpty ? nil : .string(value)
    return base.isEmpty ? nil : .object(base)
  }
}

/// One instance in the list: a driver's default slot or an added instance
/// (ProviderSettingsPanel.tsx `rows`).
struct ProviderInstanceRow: Identifiable {
  let id: String
  let driver: String
  /// `nil` for a default slot never configured.
  let explicit: JSON?
  let isDefault: Bool
  let live: JSON?

  var instance: JSON { explicit ?? ["driver": .string(driver)] }
  var known: Bool { ProviderDriver.label(driver) != nil }
  var name: String {
    instance["displayName"]?.string.flatMap { $0.isEmpty ? nil : $0 } ?? ProviderDriver.label(driver) ?? driver
  }

  /// `resolveProviderInstanceEnabled`.
  var enabled: Bool {
    let flag = instance["enabled"]?.bool
    let configFlag = instance["config"]?["enabled"]?.bool
    if flag == false || configFlag == false { return false }
    return flag ?? configFlag ?? ProviderDriver.enabledByDefault(driver)
  }

  static func rows(settings: JSON, live: [JSON]) -> [ProviderInstanceRow] {
    let instances = settings["providerInstances"]?.object ?? [:]
    let liveById = Dictionary(live.compactMap { p in p["instanceId"]?.string.map { ($0, p) } }, uniquingKeysWith: { a, _ in a })
    // Settings arrive as an unordered map; the server's provider order is stable.
    let rank = Dictionary(live.enumerated().compactMap { i, p in p["instanceId"]?.string.map { ($0, i) } }, uniquingKeysWith: { a, _ in a })
    let sorted = instances.sorted { (rank[$0.key] ?? .max, $0.key) < (rank[$1.key] ?? .max, $1.key) }
    let visible = ProviderDriver.order.filter { $0 != "cursor" || liveById["cursor"] != nil }
    var rows: [ProviderInstanceRow] = []
    for driver in visible {
      let explicit = instances[driver]
      let slot = ProviderInstanceRow(id: driver, driver: driver, explicit: explicit, isDefault: true, live: liveById[driver])
      if (driver != "acpRegistry" || explicit != nil)
        && (driver == "codex" || driver == "claudeAgent" || explicit != nil || slot.enabled)
      {
        rows.append(slot)
      }
      for (id, instance) in sorted where id != driver && instance["driver"]?.string == driver {
        rows.append(ProviderInstanceRow(id: id, driver: driver, explicit: instance, isDefault: false, live: liveById[id]))
      }
    }
    for (id, instance) in sorted where !visible.contains(instance["driver"]?.string ?? "") {
      let driver = instance["driver"]?.string ?? ""
      rows.append(ProviderInstanceRow(id: id, driver: driver, explicit: instance, isDefault: id == driver, live: liveById[id]))
    }
    return rows
  }
}

/// providerStatus.ts: headline, dot, version label and update advisory.
enum ProviderStatus {
  enum Key { case disabled, error, neutral, ready, warning }

  private static func signInUnchecked(_ p: JSON) -> Bool {
    let type = p["auth"]?["type"]?.string
    return p["driver"]?.string == "antigravity" && p["installed"]?.bool == true && p["status"]?.string == "warning"
      && p["auth"]?["status"]?.string == "unknown" && (type == nil || type == "oauth-personal" || type == "oauth-business")
  }

  static func key(_ p: JSON?, enabled: Bool) -> Key {
    guard enabled else { return .disabled }
    guard let p else { return .warning }
    if signInUnchecked(p) { return .neutral }
    switch p["status"]?.string {
    case "ready": return .ready
    case "error": return .error
    case "disabled": return .disabled
    default: return .warning
    }
  }

  static func dot(_ key: Key) -> Color? {
    switch key {
    case .warning: Theme.warning
    case .error: Theme.error
    default: nil
    }
  }

  static func summary(_ p: JSON?, enabled: Bool) -> (headline: String, detail: String?) {
    guard enabled else { return ("Disabled", nil) }
    guard let p else {
      return ("Checking provider status", "Waiting for the server to report installation and authentication details.")
    }
    let message = p["message"]?.string
    let authLabel = p["auth"]?["label"]?.string ?? p["auth"]?["type"]?.string
    if p["status"]?.string == "disabled" {
      return ("Disabled", message ?? "This provider is installed but disabled for new sessions in T3 Code.")
    }
    if p["installed"]?.bool == false { return ("Not found", message ?? "CLI not detected on PATH.") }
    if p["auth"]?["status"]?.string == "unauthenticated" {
      return (authLabel.map { "Not authenticated · \($0)" } ?? "Not authenticated", message)
    }
    if signInUnchecked(p) { return ("Installed · Sign-in not checked", message) }
    if p["status"]?.string == "warning" {
      return ("Needs attention", message ?? "The provider is installed, but the server could not fully verify it.")
    }
    if p["status"]?.string == "error" { return ("Unavailable", message ?? "The provider failed its startup checks.") }
    if p["auth"]?["status"]?.string == "authenticated" {
      return (authLabel.map { "Authenticated · \($0)" } ?? "Authenticated", message)
    }
    return ("Available", message)
  }

  static func versionLabel(_ version: String?) -> String? {
    guard let version, !version.isEmpty else { return nil }
    // Antigravity reports a release tag such as `agy_acp_server_20260818_01_RC01`.
    if let match = version.wholeMatch(of: /agy_acp_server_(\d{4})(\d{2})(\d{2})_\d+(?:_(\w+))?/) {
      return "\(match.1)-\(match.2)-\(match.3)" + (match.4.map { " \($0)" } ?? "")
    }
    return version.first?.isNumber == true ? "v\(version)" : version
  }

  struct Advisory {
    let title: String
    let detail: String
    let updateCommand: String?
    let strong: Bool
    let targetVersion: String?
    let compatibilityWarning: Bool
  }

  /// `getProviderVersionAdvisoryPresentation`.
  static func advisory(_ p: JSON?, enabled: Bool) -> Advisory? {
    guard let p else { return nil }
    let advisory = p["versionAdvisory"]
    let compatibility = enabled ? p["compatibilityAdvisory"] : nil
    let latestStatus = compatibility?["latestVersionStatus"]?.string
    let latestIncompatible = latestStatus == "broken" || latestStatus == "unsupported"
    let titles = ["graceful": "Limited support", "unsupported": "Unsupported version", "broken": "Known broken version"]
    if let compatibility, let status = compatibility["status"]?.string, let title = titles[status] {
      let target = compatibility["recommendedVersion"]?.string
      let recommendation = versionLabel(target) ?? compatibility["recommendedRange"]?.string
      let alreadyLatest = advisory?["status"]?.string == "current"
      return Advisory(
        title: title,
        detail: compatibility["message"]?.string
          ?? (recommendation.map { "Use \($0) for full support." } ?? "Update for full support."),
        updateCommand: target != nil || latestIncompatible || alreadyLatest ? nil : advisory?["updateCommand"]?.string,
        strong: status != "graceful", targetVersion: target, compatibilityWarning: true)
    }
    guard let advisory, let status = advisory["status"]?.string, status != "current", status != "unknown", !latestIncompatible
    else { return nil }
    let latest = versionLabel(advisory["latestVersion"]?.string)
    return Advisory(
      title: "Update available",
      detail: advisory["message"]?.string
        ?? (latest.map { "Update available: install \($0)." } ?? "Update available: install the latest provider version."),
      updateCommand: advisory["updateCommand"]?.string, strong: false, targetVersion: nil, compatibilityWarning: false)
  }

  static func updateActive(_ p: JSON?) -> Bool {
    ["queued", "running"].contains(p?["updateState"]?["status"]?.string ?? "")
  }

  /// `isProviderUpdateCandidate`.
  static func updateCandidate(_ p: JSON) -> Bool {
    let latestStatus = p["compatibilityAdvisory"]?["latestVersionStatus"]?.string
    return p["enabled"]?.bool == true && latestStatus != "broken" && latestStatus != "unsupported"
      && p["versionAdvisory"]?["status"]?.string == "behind_latest" && p["versionAdvisory"]?["latestVersion"]?.string != nil
  }

  /// One per driver, each updatable in one click (ProviderUpdatesAction.tsx).
  static func updateAllCandidates(_ providers: [JSON]) -> [JSON] {
    var byDriver: [String: JSON] = [:]
    for p in providers where updateCandidate(p) {
      let driver = p["driver"]?.string ?? ""
      if let current = byDriver[driver], (current["checkedAt"]?.string ?? "") > (p["checkedAt"]?.string ?? "") { continue }
      byDriver[driver] = p
    }
    return byDriver.values.filter { candidate in
      guard !updateActive(candidate) else { return false }
      var commands: Set<String> = []
      for p in providers where p["driver"] == candidate["driver"] && updateCandidate(p) {
        guard p["versionAdvisory"]?["canUpdate"]?.bool == true, let command = p["versionAdvisory"]?["updateCommand"]?.string
        else { return false }
        commands.insert(command)
      }
      return commands.count == 1
    }
    .sorted { ($0["driver"]?.string ?? "") < ($1["driver"]?.string ?? "") }
  }

  /// `formatRelativeElapsed`.
  static func relative(_ iso: String, now: Date) -> String? {
    guard
      let date = (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(iso))
        ?? (try? Date.ISO8601FormatStyle().parse(iso))
    else { return nil }
    let minutes = Int(now.timeIntervalSince(date) / 60)
    if minutes < 1 { return "just now" }
    if minutes < 60 { return "\(minutes)m ago" }
    if minutes < 1440 { return "\(minutes / 60)h ago" }
    return "\(minutes / 1440)d ago"
  }
}

/// Settings → Providers (ProviderSettingsPanel.tsx): instance list beside the
/// selected instance's editor.
struct ProvidersSettingsView: View {
  let model: AppModel
  /// The project scope; empty edits the environment itself.
  let projectIds: [String]
  @State private var selectedId: String?
  @State private var refreshing = false
  @State private var updatingAll = false
  @State private var updating: Set<String> = []
  @State private var adding = false

  private var live: [JSON] { model.config["providers"]?.array ?? [] }

  var body: some View {
    let rows = ProviderInstanceRow.rows(settings: model.serverSettings, live: live)
    let selected = rows.first { $0.id == selectedId } ?? rows.first
    VStack(alignment: .leading, spacing: 10) {
      header
      HStack(spacing: 0) {
        list(rows, selected: selected?.id)
          .frame(width: 272)
          .background(Theme.muted.opacity(0.1))
        Rectangle().fill(Theme.border.opacity(0.6)).frame(width: 1)
        ScrollView {
          if let selected {
            ProviderInstanceEditor(
              model: model, row: selected, updating: updating.contains(selected.id) || ProviderStatus.updateActive(selected.live),
              runUpdate: { target in Task { await runUpdate(selected, target: target) } }
            )
            .id(selected.id)
            .padding(16)
          } else {
            Text("No providers configured.").font(Theme.Text.sm).foregroundStyle(Theme.mutedForeground)
              .frame(maxWidth: .infinity, alignment: .leading).padding(24)
          }
        }
        .frame(maxWidth: .infinity)
      }
      .containerRelativeFrame(.vertical) { height, _ in max(512, min(704, height - 176)) }
      .settingsCardStyle()
      SettingsErrorRow(model: model)
      UsageProvidersSection(model: model)
        .padding(.top, 22)
      SettingsSection("Advanced") {
        SettingsRow("Health check interval", description: "Refresh provider status, versions, and models in the background. Set to 0 to disable.") {
          IntervalField(
            model: model, seconds: SettingsPatch.intervalSeconds(model.serverSettings, "providerHealthRefreshInterval"),
            patch: SettingsPatch.providerHealthInterval)
        }
      }
      .padding(.top, 22)
    }
    .sheet(isPresented: $adding) {
      AddProviderSheet(model: model) { created in
        adding = false
        if let created { selectedId = created }
      }
    }
  }

  private var header: some View {
    HStack(spacing: 4) {
      Text("Providers").font(Theme.Text.sm).foregroundStyle(Theme.foreground.opacity(0.7))
      SettingsIconButton(icon: "plus", label: "Add provider") { adding = true }
      Spacer()
      let candidates = ProviderStatus.updateAllCandidates(live)
      if !candidates.isEmpty || updatingAll {
        SettingsGhostButton(title: updatingAll ? "Updating…" : "Update all") { Task { await updateAll(candidates) } }
          .disabled(updatingAll)
          .help(candidates.compactMap { ProviderDriver.label($0["driver"]?.string ?? "") }.joined(separator: ", "))
      }
      SettingsGhostButton(icon: "arrow.clockwise") {
        Task {
          refreshing = true
          await model.providerCall("server.refreshProviders", ["refreshModels": true])
          refreshing = false
        }
      } label: {
        if refreshing {
          Text("Refreshing providers")
        } else if let checked = live.compactMap({ $0["checkedAt"]?.string }).max() {
          // Ticks once a minute while visible, like `useRelativeTimeState`.
          TimelineView(.everyMinute) { context in
            Text(ProviderStatus.relative(checked, now: context.date).map { "Checked \($0)" } ?? "Checked unavailable")
          }
        }
      }
      .disabled(refreshing)
      .help("Refresh provider status")
    }
    .frame(minHeight: 28)
    .padding(.horizontal, 16)
  }

  private func list(_ rows: [ProviderInstanceRow], selected: String?) -> some View {
    ScrollView {
      VStack(spacing: 0) {
        ForEach(rows) { row in
          ProviderListRow(
            model: model, row: row, projectIds: projectIds, selected: row.id == selected,
            updating: updating.contains(row.id) || ProviderStatus.updateActive(row.live),
            runUpdate: { target in Task { await runUpdate(row, target: target) } }
          ) { selectedId = row.id }
          SettingsHairline()
        }
        AddProviderRow { adding = true }
      }
    }
  }

  private func runUpdate(_ row: ProviderInstanceRow, target: String?) async {
    guard !updating.contains(row.id) else { return }
    updating.insert(row.id)
    var input: [String: JSON] = ["provider": .string(row.driver), "instanceId": .string(row.id)]
    input["targetVersion"] = target.map(JSON.string)
    await model.providerCall("server.updateProvider", .object(input))
    updating.remove(row.id)
  }

  private func updateAll(_ candidates: [JSON]) async {
    updatingAll = true
    let model = model
    await withTaskGroup(of: Void.self) { group in
      for candidate in candidates {
        let input: JSON = ["provider": candidate["driver"] ?? .null, "instanceId": candidate["instanceId"] ?? .null]
        group.addTask { await model.providerCall("server.updateProvider", input) }
      }
    }
    updatingAll = false
  }
}

/// A list row: mark, name, version, status, and the enable switch.
private struct ProviderListRow: View {
  let model: AppModel
  let row: ProviderInstanceRow
  let projectIds: [String]
  let selected: Bool
  let updating: Bool
  let runUpdate: (String?) -> Void
  let select: () -> Void
  @State private var hovered = false

  var body: some View {
    let override = projectIds.first.flatMap {
      model.serverSettings["projectSettingsOverrides"]?[$0]?["providerInstances"]?[row.id]?["enabled"]?.bool
    }
    let enabled = override ?? row.enabled
    let key = ProviderStatus.key(row.live, enabled: enabled)
    let summary = ProviderStatus.summary(row.live, enabled: enabled)
    let attention = key == .warning || key == .error
    HStack(spacing: 12) {
      HStack(alignment: .top, spacing: 12) {
        ProviderInstanceMark(row: row).frame(width: 16, height: 16).frame(width: 20, height: 20)
        VStack(alignment: .leading, spacing: 2) {
          HStack(spacing: 8) {
            Text(row.name).font(Theme.Text.sm.weight(.medium)).foregroundStyle(Theme.foreground).lineLimit(1)
            if let version = ProviderStatus.versionLabel(row.live?["version"]?.string) {
              Text(version).font(Theme.Text.mono).foregroundStyle(Theme.mutedForeground).lineLimit(1).frame(maxWidth: 96, alignment: .leading)
                .fixedSize()
            }
            ProviderAdvisoryButton(row: row, enabled: enabled, updating: updating, small: true, runUpdate: runUpdate)
          }
          HStack(alignment: .firstTextBaseline, spacing: 6) {
            if let dot = ProviderStatus.dot(key), !updating { Circle().fill(dot).frame(width: 6, height: 6).alignmentGuide(.firstTextBaseline) { $0[.bottom] - 1 } }
            Text(statusText(summary, attention: attention))
              .font(Theme.Text.xs).foregroundStyle(Theme.mutedForeground.opacity(0.8)).lineLimit(2)
          }
        }
        Spacer(minLength: 0)
      }
      .opacity(!enabled && !selected && !hovered ? 0.6 : 1)
      .contentShape(Rectangle())
      // Not a Button: the row holds the advisory button, and buttons do not nest.
      .onTapGesture(perform: select)
      .accessibilityElement(children: .combine)
      .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
      .accessibilityAction(.default, select)
      if override != nil {
        SettingsIconButton(icon: "arrow.uturn.backward", label: "Reset to the device setting") { setEnabled(nil) }
      }
      SettingsSwitch(isOn: Binding(get: { enabled }, set: { setEnabled($0) }))
    }
    .padding(.horizontal, 16)
    .padding(.vertical, 12)
    .frame(minHeight: 72)
    .background(selected ? Theme.accent : hovered ? Theme.muted.opacity(0.25) : .clear)
    .onHover { hovered = $0 }
  }

  private func statusText(_ summary: (headline: String, detail: String?), attention: Bool) -> String {
    if updating { return "Updating · \(row.live?["updateState"]?["message"]?.string ?? "Starting update")" }
    if attention, let detail = summary.detail { return "\(summary.headline) · \(detail)" }
    return summary.headline
  }

  /// With a project in scope the switch writes that project's override and
  /// leaves the environment's instance alone.
  private func setEnabled(_ value: Bool?) {
    if !projectIds.isEmpty {
      Task {
        await model.updateSettings(SettingsPatch.projectProviderEnabled(
          current: model.serverSettings["projectSettingsOverrides"], projectIds: projectIds, instanceId: row.id, enabled: value))
      }
      return
    }
    guard let value else { return }
    // Disabling the text-generation instance falls back to the default model.
    let clearsTextGeneration = !value && row.enabled
      && model.serverSettings["textGenerationModelSelection"]?["instanceId"]?.string == row.id
    let patch: JSON = clearsTextGeneration ? ["textGenerationModelSelection": ProviderInstanceEditor.defaultTextGeneration] : [:]
    Task {
      await model.updateSettings(SettingsPatch.providerInstance(
        "upsert", instanceId: row.id, instance: row.instance.setting("enabled", .bool(value)), patch: patch))
    }
  }
}

private struct AddProviderRow: View {
  let action: () -> Void
  @State private var hovered = false

  var body: some View {
    Button(action: action) {
      HStack(spacing: 12) {
        Image(systemName: "plus").font(.system(size: 13)).frame(width: 20)
        Text("Add provider").font(Theme.Text.sm)
        Spacer()
      }
      .foregroundStyle(hovered ? Theme.foreground : Theme.mutedForeground)
      .padding(.horizontal, 16)
      .padding(.vertical, 12)
      .background(hovered ? Theme.muted.opacity(0.25) : .clear)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .onHover { hovered = $0 }
  }
}

/// The version advisory icon and its details popover.
private struct ProviderAdvisoryButton: View {
  let row: ProviderInstanceRow
  let enabled: Bool
  let updating: Bool
  let small: Bool
  let runUpdate: (String?) -> Void
  @State private var open = false

  /// Install a recommended version, or run the plain update (ProviderSettingsPanel.tsx).
  private func updateAction(_ advisory: ProviderStatus.Advisory, live: JSON) -> (() -> Void)? {
    if let target = advisory.targetVersion {
      let installable = live["compatibilityAdvisory"]?["message"]?.string != nil
        && live["versionAdvisory"]?["canInstallVersion"]?.bool == true
      return installable ? { runUpdate(target) } : nil
    }
    let updatable = enabled && live["versionAdvisory"]?["status"]?.string == "behind_latest"
      && live["versionAdvisory"]?["canUpdate"]?.bool == true && advisory.updateCommand != nil
    return updatable ? { runUpdate(nil) } : nil
  }

  var body: some View {
    if let advisory = ProviderStatus.advisory(row.live, enabled: enabled) {
      let live = row.live ?? .null
      let action = updateAction(advisory, live: live)
      let problem = updating ? nil : ["failed", "unchanged"].contains(live["updateState"]?["status"]?.string ?? "")
        ? live["updateState"]?["message"]?.string : nil
      Button { open.toggle() } label: {
        // Static glyph while updating: a spinner would repaint for the whole update.
        Image(systemName: updating ? "hourglass" : advisory.compatibilityWarning ? "exclamationmark.triangle" : "arrow.up.circle")
          .font(.system(size: small ? 12 : 13))
          .foregroundStyle(advisory.compatibilityWarning ? Theme.warning : Theme.mutedForeground)
          .frame(width: small ? 18 : 24, height: small ? 18 : 24)
          .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .help(updating ? "Updating" : advisory.title)
      .popover(isPresented: $open, arrowEdge: .bottom) {
        VStack(alignment: .leading, spacing: 12) {
          VStack(alignment: .leading, spacing: 2) {
            Text(advisory.title).font(Theme.Text.sm.weight(.semibold))
            Text(advisory.detail).font(Theme.Text.xs)
              .foregroundStyle(advisory.strong ? Theme.warning : Theme.mutedForeground)
              .fixedSize(horizontal: false, vertical: true)
          }
          if let action {
            Button(action: action) {
              Label(
                updating ? "Updating" : advisory.targetVersion.flatMap(ProviderStatus.versionLabel).map { "Install \($0)" } ?? "Update now",
                systemImage: "arrow.down.circle"
              )
              .frame(maxWidth: .infinity)
            }
            .controlSize(.small)
            .disabled(updating)
          }
          if let message = updating ? row.live?["updateState"]?["message"]?.string ?? "Starting update" : problem {
            Text(message).font(Theme.Text.xs).foregroundStyle(problem != nil ? Theme.warning : Theme.mutedForeground)
              .fixedSize(horizontal: false, vertical: true)
          }
          if let command = advisory.updateCommand {
            if action != nil {
              Text("OR, UPDATE MANUALLY USING").font(.system(size: 10, weight: .medium)).foregroundStyle(Theme.mutedForeground)
                .frame(maxWidth: .infinity)
            }
            HStack(spacing: 4) {
              Text(command).font(.system(size: 11, design: .monospaced)).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
              Spacer(minLength: 0)
              SettingsIconButton(icon: "doc.on.doc", label: "Copy command") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(command, forType: .string)
              }
            }
            .padding(.leading, 8)
            .background(Theme.muted, in: RoundedRectangle(cornerRadius: Theme.radiusSmall))
          }
        }
        .padding(14)
        .frame(width: 300)
      }
    }
  }
}

/// The selected instance's editor (ProviderInstanceCard.tsx, editor mode).
struct ProviderInstanceEditor: View {
  let model: AppModel
  let row: ProviderInstanceRow
  let updating: Bool
  let runUpdate: (String?) -> Void

  /// `DEFAULT_UNIFIED_SETTINGS.textGenerationModelSelection`.
  static let defaultTextGeneration: JSON = [
    "instanceId": "codex", "model": "gpt-6-luna", "options": [["id": "reasoningEffort", "value": "low"]],
  ]

  var body: some View {
    let instance = row.instance
    let enabled = row.enabled
    let fields = ProviderDriver.fields(row.driver, config: instance["config"])
    let environmentFields = ProviderDriver.environmentFields(row.driver)
    let dedicated = Set(environmentFields.map(\.key))
    let environment = instance["environment"]?.array ?? []
    VStack(alignment: .leading, spacing: 24) {
      VStack(alignment: .leading, spacing: 10) {
        HStack(spacing: 8) {
          ProviderInstanceMark(row: row).frame(width: 16, height: 16)
          Text(row.name).font(Theme.Text.sm).foregroundStyle(Theme.foreground.opacity(0.7))
          Spacer(minLength: 0)
          if let badge = ProviderDriver.badge(row.driver) {
            Text(badge).font(Theme.Text.xxs.weight(.medium)).foregroundStyle(Theme.warning)
              .padding(.horizontal, 6).padding(.vertical, 1).background(Theme.warning.opacity(0.12), in: Capsule())
          }
          if let version = ProviderStatus.versionLabel(row.live?["version"]?.string) {
            Text(version).font(Theme.Text.mono).foregroundStyle(Theme.mutedForeground)
          }
          ProviderAdvisoryButton(row: row, enabled: enabled, updating: updating, small: false, runUpdate: runUpdate)
          if row.isDefault && row.explicit != nil {
            SettingsIconButton(icon: "arrow.uturn.backward", label: "Reset \(ProviderDriver.label(row.driver) ?? row.driver) provider settings") {
              save(SettingsPatch.providerInstance("remove", instanceId: row.id))
            }
          }
          if !row.isDefault {
            SettingsIconButton(icon: "trash", label: "Delete instance \(row.id)", destructive: true) {
              save(SettingsPatch.providerInstance("remove", instanceId: row.id))
            }
          }
        }
        .frame(minHeight: 28)
        .padding(.horizontal, 16)
        SettingsCard {
          SettingsRow("Display name", stacked: true, status: { status(enabled: enabled) }) {
            ProviderAccentColorControl(value: SettingsPatch.normalizedAccentColor(instance["accentColor"]?.string), delay: .milliseconds(120)) { hex in
              save(SettingsPatch.accentColor(instance: row.instance, instanceId: row.id, hex: hex))
            }
            SettingsTextField(value: instance["displayName"]?.string ?? "", placeholder: ProviderDriver.label(row.driver) ?? "Instance label", width: nil) {
              let trimmed = $0.trimmingCharacters(in: .whitespacesAndNewlines)
              await upsert(instance.setting("displayName", trimmed.isEmpty ? nil : .string(trimmed)))
            }
          }
        }
      }
      if hasSetup || !environmentFields.isEmpty {
        SettingsSection("Setup") {
          setup
          ForEach(environmentFields) { field in
            let variable = environment.first { $0["name"]?.string == field.key }
            SettingsRow(field.title, description: field.description, stacked: true) {
              SecretFieldControl(field: field, configured: variable != nil) { value in
                var next = environment.filter { $0["name"]?.string != field.key }
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { next.append(["name": .string(field.key), "value": .string(trimmed), "sensitive": true]) }
                await upsert(instance.setting("environment", next.isEmpty ? nil : .array(next)))
              }
            }
          }
        }
      }
      if !row.known {
        SettingsSection("Runtime") {
          SettingsRow("Driver", description: "This instance uses \(row.driver), which is not available in this build. Its configuration is preserved.")
        }
      } else if codexManaged {
        FoldedSection(title: "Runtime") {
          CodexManagedRuntimeFields(model: model, instanceId: row.id, provider: row.live)
        }
      } else if !fields.isEmpty {
        SettingsSection("Runtime") {
          ForEach(fields) { field in runtimeRow(field, config: instance["config"]) }
          if row.driver == "acpRegistry", instance["config"]?["source"]?.string == "local" {
            CommandArgumentsEditor(args: (instance["config"]?["commandArgs"]?.array ?? []).compactMap(\.string)) { args in
              let config = (row.instance["config"] ?? [:]).setting("commandArgs", .array(args.map(JSON.string)))
              save(SettingsPatch.providerInstance("upsert", instanceId: row.id, instance: row.instance.setting("config", config)))
            }
          }
        }
      }
      SettingsSection("Environment") {
        ProviderEnvironmentEditor(environment: environment.filter { !dedicated.contains($0["name"]?.string ?? "") }) { generic in
          let next = environment.filter { dedicated.contains($0["name"]?.string ?? "") } + generic
          await upsert(instance.setting("environment", next.isEmpty ? nil : .array(next)))
        }
      }
      if row.known {
        SettingsSection("Models") {
          ProviderModelsSection(model: model, instanceId: row.id, driver: row.driver)
        }
      }
    }
  }

  private var codexManaged: Bool { row.driver == "codex" && row.instance["config"]?["setupMode"]?.string == "managed" }

  /// ProviderSettingsPanel.tsx `setup`: managed Codex, then in-app sign-in, then
  /// Cursor's API-key note. Antigravity's installer is not ported.
  private var hasSetup: Bool {
    guard row.driver != "antigravity" else { return false }
    let setup = row.live?["setup"]
    return codexManaged || setup?["canAuthenticate"]?.bool == true
      || (row.live?["driver"]?.string == "acpRegistry" && row.live?["installed"]?.bool == true)
      || (row.driver == "cursor" && setup?["canAuthenticate"]?.bool == false)
  }

  @ViewBuilder private var setup: some View {
    let live = row.live
    if row.driver == "antigravity" {
      EmptyView()
    } else if codexManaged {
      if live?["setup"]?["canAuthenticate"]?.bool == true {
        CodexManagedSetup(model: model, instanceId: row.id, provider: live, enabled: row.enabled)
      } else {
        SettingsRow("ChatGPT account", description: "Preparing sign-in.")
      }
    } else if let live, live["setup"]?["canAuthenticate"]?.bool == true || (live["driver"]?.string == "acpRegistry" && live["installed"]?.bool == true) {
      ProviderAuthSection(model: model, instanceId: row.id, provider: live)
    } else if row.driver == "cursor", live?["setup"]?["canAuthenticate"]?.bool == false {
      SettingsRow("Cursor account", description: "Using CURSOR_API_KEY. Remove it from this provider's environment to use browser sign-in.")
    }
  }

  @ViewBuilder private func status(enabled: Bool) -> some View {
    let live = row.live
    let summary = ProviderStatus.summary(live, enabled: enabled)
    let dot = ProviderStatus.dot(ProviderStatus.key(live, enabled: enabled))
    HStack(spacing: 6) {
      if let dot { Circle().fill(dot).frame(width: 6, height: 6) }
      if enabled, live?["auth"]?["status"]?.string == "authenticated", let email = live?["auth"]?["email"]?.string, !email.isEmpty {
        Text("Authenticated as")
        RedactedEmail(value: email)
        if let label = live?["auth"]?["label"]?.string ?? live?["auth"]?["type"]?.string { Text("· \(label)") }
      } else {
        Text(summary.headline)
      }
      if let detail = summary.detail { Text("· \(detail)").lineLimit(2) }
    }
    .padding(.top, 2)
  }

  @ViewBuilder private func runtimeRow(_ field: ProviderDriver.Field, config: JSON?) -> some View {
    let current = config?[field.key]?.string ?? ""
    SettingsRow(field.title, description: field.description, stacked: field.options.isEmpty) {
      if !field.options.isEmpty {
        let fallback = field.options.first?.value ?? ""
        Picker(field.title, selection: Binding(
          get: { current.isEmpty ? fallback : current },
          set: { value in Task { await setConfig(field, value == fallback ? "" : value) } })
        ) {
          ForEach(field.options.indices, id: \.self) { Text(field.options[$0].label).tag(field.options[$0].value) }
        }
        .settingsPicker()
      } else if field.secret {
        SecretFieldControl(field: field, configured: !current.isEmpty) { await setConfig(field, $0) }
      } else {
        SettingsTextField(value: current, placeholder: field.placeholder, width: nil) { await setConfig(field, $0) }
      }
    }
  }

  private func setConfig(_ field: ProviderDriver.Field, _ value: String) async {
    await upsert(row.instance.setting("config", ProviderDriver.config(row.instance["config"], setting: field, to: value)))
  }

  private func upsert(_ next: JSON) async {
    await model.updateSettings(SettingsPatch.providerInstance("upsert", instanceId: row.id, instance: next))
  }

  private func save(_ payload: JSON) { Task { await model.updateSettings(payload) } }
}

/// SecretInput: a saved value never comes back, so the field stays empty and
/// shows that one is configured; the clear button removes it.
private struct SecretFieldControl: View {
  let field: ProviderDriver.Field
  let configured: Bool
  let commit: (String) async -> Void

  var body: some View {
    HStack(spacing: 6) {
      SettingsTextField(value: "", placeholder: configured ? "••••••••" : field.placeholder, width: nil, secure: true, commit: commit)
      if configured {
        SettingsIconButton(icon: "xmark", label: "Clear \(field.title)", destructive: true) { Task { await commit("") } }
      }
    }
  }
}

/// ProviderEnvironmentSection: per-instance variables, sensitive by default.
private struct ProviderEnvironmentEditor: View {
  let environment: [JSON]
  let onChange: ([JSON]) async -> Void
  @State private var rows: [Variable] = []

  struct Variable: Identifiable, Equatable {
    var id = UUID()
    var name: String
    var value: String
    var sensitive: Bool
    var redacted: Bool?
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      SettingsRow("Variables", description: "API keys, base URLs, and other per-instance CLI settings.") {
        Button {
          rows.append(Variable(name: "", value: "", sensitive: true))
        } label: {
          Label("Add variable", systemImage: "plus").font(Theme.Text.xs)
        }
        .controlSize(.small)
      }
      if !rows.isEmpty {
        VStack(alignment: .leading, spacing: 8) {
          ForEach($rows) { $variable in
            HStack(spacing: 6) {
              SettingsTextField(value: variable.name, placeholder: "VARIABLE_NAME", width: 176, mono: true) {
                variable.name = $0.trimmingCharacters(in: .whitespaces)
                await publish()
              }
              Text("=").font(Theme.Text.xs).foregroundStyle(Theme.mutedForeground)
              SettingsTextField(
                value: variable.redacted == true ? "" : variable.value, placeholder: variable.redacted == true ? "••••••••" : "value",
                width: nil, mono: true, secure: variable.sensitive
              ) {
                variable.value = $0
                variable.redacted = false
                await publish()
              }
              SettingsIconButton(icon: variable.sensitive ? "lock" : "lock.open", label: variable.sensitive ? "Sensitive, stored separately" : "Plain text") {
                variable.sensitive.toggle()
                if !variable.sensitive, variable.redacted != nil { variable.redacted = false }
                Task { await publish() }
              }
              SettingsIconButton(icon: "xmark", label: "Remove environment variable", destructive: true) {
                let id = variable.id
                rows.removeAll { $0.id == id }
                Task { await publish() }
              }
            }
          }
          Text("Sensitive values are stored separately and never returned to the app.")
            .font(Theme.Text.xs).foregroundStyle(Theme.mutedForeground)
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 12)
      }
    }
    .onAppear(perform: load)
    .onChange(of: environment) { load() }
  }

  /// Server state wins; rows still waiting for a name stay. A row keeps its id
  /// by name, so a save does not rebuild the field being edited.
  private func load() {
    let previous = rows
    rows = environment.map { item in
      let name = item["name"]?.string ?? ""
      return Variable(
        id: previous.first { !name.isEmpty && $0.name == name }?.id ?? UUID(),
        name: name, value: item["value"]?.string ?? "", sensitive: item["sensitive"]?.bool ?? true,
        redacted: item["valueRedacted"]?.bool)
    } + previous.filter { $0.name.isEmpty }
  }

  /// Publishes only when every named row is valid; blank rows wait for a name.
  private func publish() async {
    var out: [JSON] = []
    for row in rows {
      if row.name.isEmpty { continue }
      guard row.name.wholeMatch(of: /[a-zA-Z_][a-zA-Z0-9_]*/) != nil else { return }
      var entry: [String: JSON] = ["name": .string(row.name), "value": .string(row.value), "sensitive": .bool(row.sensitive)]
      entry["valueRedacted"] = row.redacted.map(JSON.bool)
      out.append(.object(entry))
    }
    await onChange(out)
  }
}

/// Favorites, hidden models and custom models (ProviderModelsSection.tsx).
struct ProviderModelsSection: View {
  let model: AppModel
  let instanceId: String
  let driver: String
  @State private var newModel = ""
  @FocusState private var addingModel: Bool

  var body: some View {
    let provider = model.config["providers"]?.array?.first { $0["instanceId"]?.string == instanceId } ?? .null
    let favorites = Set((model.serverSettings["favorites"]?.array ?? []).compactMap { favorite in
      favorite["provider"]?.string == instanceId ? favorite["model"]?.string : nil
    })
    let hidden = Set((model.serverSettings["providerModelPreferences"]?[instanceId]?["hiddenModels"]?.array ?? []).compactMap(\.string))
    let instance = model.serverSettings["providerInstances"]?[instanceId] ?? ["driver": .string(driver)]
    let custom = Set((instance["config"]?["customModels"]?.array ?? []).compactMap { $0.string ?? $0["slug"]?.string })
    Text("Model preferences and custom models are saved on the selected environment and shared across connected devices.")
      .font(Theme.Text.xs).foregroundStyle(Theme.mutedForeground)
      .padding(.horizontal, 16).padding(.vertical, 12)
    ForEach(provider["models"]?.array ?? [], id: \.["slug"]?.string) { item in
      let slug = item["slug"]?.string ?? ""
      HStack(spacing: 6) {
        Text(item["name"]?.string ?? slug).font(Theme.Text.sm)
          .foregroundStyle(hidden.contains(slug) ? Theme.mutedForeground : Theme.foreground)
        if custom.contains(slug) {
          Text("Custom").font(Theme.Text.xxs).foregroundStyle(Theme.mutedForeground)
        }
        Spacer()
        if custom.contains(slug) {
          SettingsIconButton(icon: "trash", label: "Remove custom model", destructive: true) {
            save(SettingsPatch.customModels(instance: instance, instanceId: instanceId, remove: slug))
          }
        }
        SettingsIconButton(icon: favorites.contains(slug) ? "star.fill" : "star", label: favorites.contains(slug) ? "Remove from favorites" : "Add to favorites") {
          save(SettingsPatch.favorite(provider: instanceId, model: slug, !favorites.contains(slug)))
        }
        SettingsIconButton(icon: hidden.contains(slug) ? "eye.slash" : "eye", label: hidden.contains(slug) ? "Show in the model picker" : "Hide from the model picker") {
          save(SettingsPatch.hidden(provider: instanceId, model: slug, !hidden.contains(slug)))
        }
      }
      .padding(.horizontal, 16)
      .padding(.vertical, 6)
    }
    // Antigravity has no custom models (ProviderInstanceCard.tsx).
    if driver != "antigravity" {
      HStack(spacing: 6) {
        // Bound directly, unlike SettingsTextField, so Add enables while typing.
        TextField("", text: $newModel, prompt: Text("Custom model slug"))
          .textFieldStyle(.plain)
          .font(Theme.Text.mono)
          .focused($addingModel)
          .onSubmit(addCustom)
          .padding(.horizontal, 10)
          .padding(.vertical, 6)
          .background(Theme.background, in: RoundedRectangle(cornerRadius: 8))
          .overlay {
            RoundedRectangle(cornerRadius: 8).strokeBorder(addingModel ? Theme.primary.opacity(0.6) : Theme.input, lineWidth: 1)
          }
        Button("Add", action: addCustom).controlSize(.small).disabled(newModel.trimmingCharacters(in: .whitespaces).isEmpty)
      }
      .padding(.horizontal, 16)
      .padding(.vertical, 10)
    }
  }

  private func addCustom() {
    guard !newModel.trimmingCharacters(in: .whitespaces).isEmpty else { return }
    let instance = model.serverSettings["providerInstances"]?[instanceId] ?? ["driver": .string(driver)]
    save(SettingsPatch.customModels(instance: instance, instanceId: instanceId, add: newModel))
    newModel = ""
  }

  private func save(_ payload: JSON) { Task { await model.updateSettings(payload) } }
}

/// `Button size="icon-xs" variant="ghost-muted"`.
struct SettingsIconButton: View {
  let icon: String
  let label: String
  var destructive = false
  let action: () -> Void
  @State private var hovered = false

  var body: some View {
    Button(action: action) {
      Image(systemName: icon).font(.system(size: 11, weight: .medium))
        .foregroundStyle(hovered ? (destructive ? Theme.error : Theme.foreground) : Theme.mutedForeground)
        .frame(width: 24, height: 24)
        .background(hovered ? Theme.accent : .clear, in: RoundedRectangle(cornerRadius: Theme.radiusSmall))
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .onHover { hovered = $0 }
    .help(label)
    .accessibilityLabel(label)
  }
}

/// `Button size="xs" variant="ghost-muted"` with text.
struct SettingsGhostButton<Label: View>: View {
  var icon: String?
  let action: () -> Void
  @ViewBuilder let label: Label
  @State private var hovered = false

  var body: some View {
    Button(action: action) {
      HStack(spacing: 6) {
        if let icon { Image(systemName: icon).font(.system(size: 11, weight: .medium)) }
        label
      }
      .font(Theme.Text.xs)
      .foregroundStyle(hovered ? Theme.foreground : Theme.mutedForeground)
      .padding(.horizontal, 8)
      .frame(height: 24)
      .background(hovered ? Theme.accent : .clear, in: RoundedRectangle(cornerRadius: Theme.radiusSmall))
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .onHover { hovered = $0 }
  }
}

extension SettingsGhostButton where Label == Text {
  init(title: String, action: @escaping () -> Void) {
    self.init(icon: nil, action: action) { Text(title) }
  }
}

/// An instance's mark: a registry agent's icon for ACP Registry instances, with
/// the accent color's initials badge when one is set.
private struct ProviderInstanceMark: View {
  let row: ProviderInstanceRow

  var body: some View {
    let config = row.instance["config"]
    let registry = row.driver == "acpRegistry" && config?["source"]?.string != "local"
    let agentId = config?["agentId"]?.string ?? ""
    let icon = AcpRegistrySearch.officialIconURL(config?["registryIconUrl"]?.string)
      ?? (agentId.wholeMatch(of: /[a-z0-9][a-z0-9._-]*/) != nil
        ? URL(string: "https://cdn.agentclientprotocol.com/registry/v1/latest/\(agentId).svg") : nil)
    Group {
      if registry, let icon { AcpAgentIcon(url: icon) } else { ProviderMarkView(driver: row.driver) }
    }
    .overlay(alignment: .bottomTrailing) {
      if let accent = SettingsPatch.normalizedAccentColor(row.instance["accentColor"]?.string) {
        ProviderAccentBadge(name: row.name, hex: accent)
      }
    }
  }
}

/// FoldedSettingsSection: a section that starts collapsed behind its title.
private struct FoldedSection<Content: View>: View {
  let title: String
  @ViewBuilder let content: Content
  @State private var open = false

  var body: some View {
    if open {
      SettingsSection(title) { toggle } content: { content }
    } else {
      HStack { Text(title).font(Theme.Text.sm).foregroundStyle(Theme.foreground.opacity(0.7)); Spacer(); toggle }
        .frame(minHeight: 28).padding(.horizontal, 16)
    }
  }

  private var toggle: some View {
    SettingsIconButton(icon: open ? "chevron.up" : "chevron.down", label: open ? "Hide \(title)" : "Show \(title)") { open.toggle() }
  }
}
