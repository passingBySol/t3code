import Foundation

/// `server.updateSettings` payloads for the Settings window: `{patch}` is a
/// ServerSettingsPatch (packages/contracts/src/settings.ts). `t3-parity
/// settings-patches` prints `catalog` so `harness/check-commands.ts` can decode it.
public enum SettingsPatch {
  public static func set(_ fields: [String: JSON]) -> JSON { ["patch": .object(fields)] }
  public static func set(_ key: String, _ value: JSON) -> JSON { set([key: value]) }

  public static func selection(instanceId: String, model: String) -> JSON {
    ["instanceId": .string(instanceId), "model": .string(model)]
  }

  /// `nil` turns age-based settling off; otherwise 1–90 days.
  public static func autoSettleAfterDays(_ days: Int?) -> JSON {
    set("sidebarAutoSettleAfterDays", days.map { .number(Double(min(max($0, 1), 90))) } ?? .null)
  }

  public static func backgroundProfile(_ profile: String) -> JSON {
    set("backgroundActivity", ["schemaVersion": 1, "profile": .string(profile), "overrides": [:]])
  }

  /// The server folds this into a custom background activity profile and keeps
  /// the other overrides (serverSettings.ts `applyServerSettingsPatch`).
  public static func gitFetchInterval(seconds: Int) -> JSON {
    set("automaticGitFetchInterval", .number(Double(max(seconds, 0) * 1000)))
  }

  /// Like `gitFetchInterval`; 0 turns background provider checks off.
  public static func providerHealthInterval(seconds: Int) -> JSON {
    set("providerHealthRefreshInterval", .number(Double(max(seconds, 0) * 1000)))
  }

  /// backgroundActivitySettings.ts `resolveServerBackgroundActivitySettings`
  /// for one interval (`automaticGitFetchInterval` or
  /// `providerHealthRefreshInterval`), in seconds: a custom profile's override,
  /// else the base profile's preset. Settings saved before profiles existed
  /// keep their top-level value.
  public static func intervalSeconds(_ settings: JSON, _ key: String) -> Int {
    let presets: [String: [String: Int]] = [
      "performance": ["automaticGitFetchInterval": 15, "providerHealthRefreshInterval": 60],
      "balanced": ["automaticGitFetchInterval": 30, "providerHealthRefreshInterval": 300],
      "battery-saver": ["automaticGitFetchInterval": 0, "providerHealthRefreshInterval": 900],
    ]
    let activity = settings["backgroundActivity"]
    let profile = activity?["profile"]?.string ?? "balanced"
    let overrides = activity?["overrides"]?.object ?? [:]
    if profile == "balanced", overrides.isEmpty, activity?["baseProfile"] == nil,
      let legacy = settings[key]?.number
    {
      return Int(legacy / 1000)
    }
    let base = profile == "custom" ? activity?["baseProfile"]?.string ?? "balanced" : profile
    if profile == "custom", let override = overrides[key]?.number { return Int(override / 1000) }
    return presets[base]?[key] ?? presets["balanced"]![key]!
  }

  /// Options are cleared because they belong to the previous model.
  public static func textGenerationModel(instanceId: String, model: String) -> JSON {
    set("textGenerationModelSelection", selection(instanceId: instanceId, model: model).setting("options", []))
  }

  public static func writingStyle(mode: String, customInstructions: String, followTemplates: Bool) -> JSON {
    set("sourceControlWritingStyle", [
      "mode": .string(mode), "customInstructions": .string(trimmed(customInstructions)),
      "followChangeRequestTemplates": .bool(followTemplates),
    ])
  }

  public static func observability(traces: String, metrics: String, logs: String) -> JSON {
    set("observability", [
      "otlpTracesUrl": .string(trimmed(traces)), "otlpMetricsUrl": .string(trimmed(metrics)),
      "otlpLogsUrl": .string(trimmed(logs)),
    ])
  }

  /// The token map travels whole: the other saved tokens keep their redaction
  /// markers, which the server reads as "unchanged". An empty token removes it.
  public static func githubToken(current: JSON?, host: String, token: String) -> JSON {
    var tokens = current?.object ?? [:]
    tokens[normalizedHost(host)] = .string(trimmed(token))
    return set("sourceControlHosts", ["github": ["tokens": .object(tokens)]])
  }

  /// GitHubAccountSettings.logic.ts `nextGitHubHosts`: an enabled host that
  /// follows gh's active login needs no entry. `account: .some(nil)` clears it.
  public static func githubHost(current: JSON?, host: String, enabled: Bool? = nil, account: String?? = nil) -> JSON {
    var hosts = current?.object ?? [:]
    let previous = hosts[host]
    let isEnabled = enabled ?? previous?["enabled"]?.bool ?? true
    let chosen: String? = account == nil ? previous?["account"]?.string : account!
    hosts[host] = nil
    if !isEnabled || chosen != nil {
      var entry: [String: JSON] = ["enabled": .bool(isEnabled)]
      if let chosen { entry["account"] = .string(chosen) }
      hosts[host] = .object(entry)
    }
    return set("sourceControlHosts", ["github": ["hosts": .object(hosts)]])
  }

  /// Entries replace the project's whole override set, so this sends the stored
  /// entry with one key changed. `nil` inherits the environment value.
  public static func projectOverride(current: JSON?, projectId: String, key: String, value: JSON?) -> JSON {
    var entry = current?.object ?? [:]
    entry[key] = value
    return set("projectSettingsOverrides", [projectId: entry.isEmpty ? .null : .object(entry)])
  }

  public static func favorite(provider: String, model: String, _ favorite: Bool) -> JSON {
    set("setModelFavorites", [["provider": .string(provider), "model": .string(model), "favorite": .bool(favorite)]])
  }

  public static func hidden(provider: String, model: String, _ hidden: Bool) -> JSON {
    set("setModelsHidden", [["provider": .string(provider), "model": .string(model), "hidden": .bool(hidden)]])
  }

  /// An instance upsert with `config.customModels` changed. Entries are slugs
  /// or `{slug, name?, capabilities?}`; a new one is a bare slug.
  public static func customModels(instance: JSON, instanceId: String, add: String? = nil, remove: String? = nil) -> JSON {
    let config = instance["config"] ?? .object([:])
    var models = (config["customModels"]?.array ?? []).filter { entry in
      (entry.string ?? entry["slug"]?.string) != remove
    }
    if let add = add.map(trimmed), !add.isEmpty,
      !models.contains(where: { ($0.string ?? $0["slug"]?.string) == add })
    {
      models.append(.string(add))
    }
    return [
      "patch": [:],
      "providerInstanceMutation": [
        "operation": "upsert", "instanceId": .string(instanceId),
        "instance": instance.setting("config", config.setting("customModels", .array(models))),
      ],
    ]
  }

  /// A `ProviderInstanceMutation`: `create` / `upsert` send the whole instance, `remove` none.
  public static func providerInstance(_ operation: String, instanceId: String, instance: JSON? = nil, patch: JSON = [:]) -> JSON {
    var mutation: [String: JSON] = ["operation": .string(operation), "instanceId": .string(instanceId)]
    mutation["instance"] = instance
    return ["patch": patch, "providerInstanceMutation": .object(mutation)]
  }

  /// ProviderSettingsPanel.logic.ts `buildProviderInstanceOverridePatch`: each project's
  /// whole override entry with one instance's `enabled` set, or cleared by `nil`.
  public static func projectProviderEnabled(current: JSON?, projectIds: [String], instanceId: String, enabled: Bool?) -> JSON {
    var entries: [String: JSON] = [:]
    for projectId in projectIds {
      var entry = current?[projectId]?.object ?? [:]
      var instances = entry.removeValue(forKey: "providerInstances")?.object ?? [:]
      var instance = instances[instanceId]?.object ?? [:]
      instance["enabled"] = enabled.map(JSON.bool)
      instances[instanceId] = instance.isEmpty ? nil : .object(instance)
      entry["providerInstances"] = .object(instances)
      entries[projectId] = entry.count == 1 && instances.isEmpty ? .null : .object(entry)
    }
    return set("projectSettingsOverrides", .object(entries))
  }

  static func trimmed(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
  static func normalizedHost(_ host: String) -> String { trimmed(host).lowercased() }

  public static var catalog: [JSON] {
    let codex = selection(instanceId: "codex", model: "gpt-5")
    let hosts: JSON = ["github.com": ["enabled": true, "account": "work"], "ghe.acme.dev": ["enabled": false]]
    return [
      set("defaultModelSelection", codex), set("defaultModelSelection", .null),
      set("defaultRuntimeMode", "approval-required"), set("defaultThreadEnvMode", "worktree"),
      set("defaultThreadEnvMode", .null), set("worktreeSubmodules", "top-level"), set("worktreeSubmodules", .null),
      set("autoResetCodexUsage", true), set("autoResumeLimitedThreads", true), set("snoozeLimitedThreads", false),
      set("switchLimitedAccounts", true), set("spreadDelegatedTasks", true), set("compactIdleThreads", true),
      set("sidebarAutoSettleOnMerge", false), autoSettleAfterDays(7), autoSettleAfterDays(500), autoSettleAfterDays(nil),
      set("sidebarAutoSettleKeepPullRequests", true), set("responseStreamingMode", "turn"),
      set("enableProviderUpdateChecks", false), set("continueThreadsAfterServerUpdate", false),
      backgroundProfile("battery-saver"), set("newWorktreesStartFromOrigin", false),
      set("addProjectBaseDirectory", "~/code"), textGenerationModel(instanceId: "claudeAgent", model: "claude-haiku"),
      set("enableAgentBrowserAccess", false), set("defaultAutoPull", true), set("removeAgentCreditsOnMerge", true),
      set("pullRequestMergeMethod", "squash"), set("pullRequestMergeMethod", .null), gitFetchInterval(seconds: 60), providerHealthInterval(seconds: 0),
      providerHealthInterval(seconds: 600),
      githubToken(current: ["github.com": "••••redacted"], host: " GHE.Acme.dev ", token: "ghp_example"),
      githubToken(current: nil, host: "github.com", token: ""),
      githubHost(current: hosts, host: "github.com", account: .some(nil)),
      githubHost(current: hosts, host: "ghe.acme.dev", enabled: true),
      githubHost(current: nil, host: "github.com", enabled: false),
      set(["branchNamingMode": "custom", "branchNamePrefix": "me", "branchNameInstructions": "Use ticket ids"]),
      writingStyle(mode: "custom", customInstructions: " Be terse ", followTemplates: false),
      set("sourceControlWriterModelSelection", codex), set("sourceControlWriterModelSelection", .null),
      set("reviewGuidesEnabled", true), set("reviewGuideModelSelection", codex), set("reviewGuideInstructions", "Focus on risk"),
      projectOverride(current: ["defaultThreadEnvMode": "worktree"], projectId: "p1", key: "defaultModelSelection", value: codex),
      projectOverride(current: ["defaultThreadEnvMode": "worktree"], projectId: "p1", key: "defaultThreadEnvMode", value: nil),
      observability(traces: "http://localhost:4318/v1/traces", metrics: "", logs: ""),
      favorite(provider: "codex", model: "gpt-5", true), hidden(provider: "codex", model: "gpt-4", true),
      customModels(instance: ["driver": "codex", "config": ["customModels": ["old", ["slug": "named", "name": "Named"]]]],
        instanceId: "codex", add: "my-model", remove: "old"),
      customModels(instance: ["driver": "claudeAgent"], instanceId: "claudeAgent", add: "claude-x"),
      providerInstance("upsert", instanceId: "codex", instance: [
        "driver": "codex", "enabled": false, "displayName": "Work",
        "config": ["binaryPath": "/opt/codex", "launchArgs": "--verbose"],
        "environment": [["name": "OPENAI_BASE_URL", "value": "http://proxy", "sensitive": false]],
      ]),
      providerInstance(
        "upsert", instanceId: "codex", instance: ["driver": "codex", "enabled": false],
        patch: ["textGenerationModelSelection": ["instanceId": "codex", "model": "gpt-6-luna", "options": [["id": "reasoningEffort", "value": "low"]]]]),
      providerInstance("create", instanceId: "claudeAgent_work", instance: [
        "driver": "claudeAgent", "enabled": true, "displayName": "Work",
        "config": ["shadowHomePath": "~/.claude-t3/claudeAgent_work"],
      ]),
      providerInstance("remove", instanceId: "codex_personal"),
      projectProviderEnabled(current: ["p1": ["defaultThreadEnvMode": "worktree"]], projectIds: ["p1", "p2"], instanceId: "codex", enabled: false),
      projectProviderEnabled(current: ["p1": ["providerInstances": ["codex": ["enabled": false]]]], projectIds: ["p1"], instanceId: "codex", enabled: nil),
    ] + providerSetupCatalog
  }
}

// MARK: - Provider setup (accent colors, managed Codex, usage hubs)

extension SettingsPatch {
  /// providerInstanceDisplay.ts `normalizeProviderAccentColor`: `#rrggbb` only.
  public static func normalizedAccentColor(_ value: String?) -> String? {
    guard let trimmed = value.map(trimmed), trimmed.wholeMatch(of: /#[0-9a-fA-F]{6}/) != nil else { return nil }
    return trimmed
  }

  /// An instance upsert with `accentColor` set, or removed when `hex` is not a color.
  public static func accentColor(instance: JSON, instanceId: String, hex: String?) -> JSON {
    providerInstance(
      "upsert", instanceId: instanceId, instance: instance.setting("accentColor", normalizedAccentColor(hex).map(JSON.string)))
  }

  /// AddCodexAccountDialog.tsx: each ChatGPT account is its own managed Codex
  /// instance. The id is routing identity; the name stays editable.
  public static func managedCodexAccount(instanceId: String, name: String) -> JSON {
    providerInstance("create", instanceId: instanceId, instance: [
      "driver": "codex", "displayName": .string("ChatGPT - \(trimmed(name))"), "enabled": true,
      "config": ["enabled": true, "setupMode": "managed"],
    ])
  }

  /// AddUsageLimitSourceDialog.tsx `sourceIdFromUrl`: the host (with port),
  /// dots and dashes kept, anything else folded to a dash.
  public static func usageLimitSourceId(url: String) -> String {
    var host = url
    if let components = URLComponents(string: url), let name = components.host, !name.isEmpty {
      host = name + (components.port.map { ":\($0)" } ?? "")
    }
    let slug = host.lowercased().replacing(/[^a-z0-9.-]+/, with: "-").trimmingCharacters(in: CharacterSet(charactersIn: "-"))
    return "cliproxy-\(slug.isEmpty ? "hub" : slug)"
  }

  /// `usageLimitSources` patches merge per entry on the server; `null` removes one.
  public static func usageLimitSource(url: String, managementKey: String, label: String) -> JSON {
    var source: [String: JSON] = [
      "kind": "cliproxy", "url": .string(trimmed(url)), "managementKey": .string(trimmed(managementKey)), "enabled": true,
    ]
    if !trimmed(label).isEmpty { source["label"] = .string(trimmed(label)) }
    return set("usageLimitSources", [usageLimitSourceId(url: trimmed(url)): .object(source)])
  }

  public static func removeUsageLimitSource(_ id: String) -> JSON { set("usageLimitSources", [id: .null]) }

  static var providerSetupCatalog: [JSON] {
    let acp: JSON = ["driver": "acpRegistry", "enabled": true, "displayName": "Local ACP"]
    return [
      accentColor(instance: ["driver": "codex", "enabled": true], instanceId: "codex", hex: " #2563eb "),
      accentColor(instance: ["driver": "codex", "accentColor": "#2563eb"], instanceId: "codex", hex: ""),
      managedCodexAccount(instanceId: "codex_0d6f1b9e-5c1a-4b7e-9a51-1f6c3e2d4b8a", name: " Personal "),
      providerInstance("create", instanceId: "acpRegistry_devin", instance: [
        "driver": "acpRegistry", "enabled": true, "displayName": "Devin", "accentColor": "#10b981",
        "config": ["agentId": "devin", "distribution": "auto", "registryIconUrl": "https://cdn.agentclientprotocol.com/registry/v1/latest/devin.svg"],
      ]),
      providerInstance("create", instanceId: "acpRegistry_local_acp", instance: acp.setting(
        "config", ["source": "local", "commandPath": "dsh", "commandArgs": ["--profile", "acp"]])),
      set("cursorKeychainUsageEnabled", true),
      usageLimitSource(url: " https://hub.example.ts.net:8318 ", managementKey: "secret", label: ""),
      usageLimitSource(url: "https://hub.example.ts.net", managementKey: "secret", label: "Team hub"),
      removeUsageLimitSource("cliproxy-hub.example.ts.net-8318"),
    ]
  }
}
