import Foundation

/// What a new thread starts with: packages/shared/src/projectSettings.ts
/// `resolveProjectSettings` + `resolveNewThreadEnvMode`, as useHandleNewThread.ts
/// applies them. Checked against the TS by `harness/check-new-thread-defaults.ts`.
public struct NewThreadDefaults: Equatable {
  /// `nil`: no default model, so the composer picks the first ready provider.
  public let modelSelection: JSON?
  public let runtimeMode: String
  /// `local` or `worktree`.
  public let envMode: String

  /// `settings` is `server.getSettings`; `project` the shell project, whose
  /// legacy `defaultModelSelection` / `defaultThreadEnvMode` still count until
  /// the server folds them into `projectSettingsOverrides`. The repository's
  /// t3.json is not read, so an inherited workspace mode means "local".
  public static func resolve(
    settings: JSON, projectId: String, project: JSON?, projectHasThreads: Bool, newProjectsRoot: String?
  ) -> NewThreadDefaults {
    let stored = settings["projectSettingsOverrides"]?[projectId]?.object ?? [:]
    var overrides: [String: JSON] = [:]
    if let project, settings["projectSettingsFolded"]?.bool != true {
      for key in ["defaultModelSelection", "defaultThreadEnvMode"] {
        if let value = project[key], !value.isNull { overrides[key] = value }
      }
    }
    overrides.merge(stored) { _, new in new }

    var model = settings["defaultModelSelection"].flatMap { $0.isNull ? nil : $0 }
    if let value = overrides["defaultModelSelection"] {
      if value.isNull {
        model = nil
      } else if let instance = value["instanceId"]?.string, instanceEnabled(settings, projectId, instance) {
        model = value
      }
    }
    let runtime = overrides["defaultRuntimeMode"]?.string ?? settings["defaultRuntimeMode"]?.string ?? "full-access"

    let projectEnv = overrides["defaultThreadEnvMode"]?.string
    let configured = projectEnv ?? settings["defaultThreadEnvMode"]?.string ?? "local"
    var env = configured
    if configured == "worktree", projectEnv == nil, !projectHasThreads,
      let root = newProjectsRoot, let folder = project?["workspaceRoot"]?.string
    {
      let prefix = root.hasSuffix("/") ? root : root + "/"
      if folder.hasPrefix(prefix), folder.count > prefix.count, !folder.dropFirst(prefix.count).contains("/") {
        env = "local"
      }
    }
    return NewThreadDefaults(modelSelection: model, runtimeMode: runtime, envMode: env)
  }

  /// settings.ts `resolveProjectProviderInstanceEnabled`.
  static func instanceEnabled(_ settings: JSON, _ projectId: String, _ instanceId: String) -> Bool {
    if let enabled = settings["projectSettingsOverrides"]?[projectId]?["providerInstances"]?[instanceId]?["enabled"]?.bool {
      return enabled
    }
    guard let instance = settings["providerInstances"]?[instanceId], !instance.isNull else {
      return ["codex", "claudeAgent"].contains(instanceId)
    }
    let enabled = instance["enabled"]?.bool
    let configEnabled = instance["config"]?["enabled"]?.bool
    if enabled == false || configEnabled == false { return false }
    let offByDefault = ["cursor", "grok", "muse", "pi", "opencode", "antigravity"]
    return enabled ?? configEnabled ?? !offByDefault.contains(instance["driver"]?.string ?? "")
  }
}
