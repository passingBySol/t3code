import AppKit
import SwiftUI
import T3Core

/// AddProviderInstanceDialog.tsx: choose a provider (or an ACP Registry agent),
/// name the instance, then configure it. Codex can instead start a managed
/// ChatGPT account.
struct AddProviderSheet: View {
  let model: AppModel
  let done: (String?) -> Void
  @State private var step = 0
  @State private var option = "codex"
  @State private var identities: [String: Identity] = [:]
  @State private var configs: [String: [String: JSON]] = [:]
  @State private var selectedAcp: JSON?
  @State private var manualAcp = false
  @State private var preparing = false
  @State private var attempted = false
  @State private var saving = false
  @State private var addingChatGpt = false

  struct Identity {
    var label: String
    var accentColor: String?
    var idOverride: String?
  }

  private static let deepSeek = "deepseekHarness"
  private static let options = ProviderDriver.order.filter { $0 != "acpRegistry" } + [deepSeek]

  private var driver: String { option == Self.deepSeek ? "acpRegistry" : option }
  private var isAcp: Bool { driver == "acpRegistry" }
  private var driverLabel: String { ProviderDriver.label(driver) ?? driver }
  private var identity: Identity { identities[driver] ?? Identity(label: driverLabel) }
  private var config: [String: JSON] { configs[driver] ?? [:] }
  private var isLocalAcp: Bool { isAcp && manualAcp && config["source"]?.string == "local" }
  private var localAcpLabel: String { option == Self.deepSeek ? "DeepSeek Harness" : "Local ACP command" }

  /// Codex and Claude run at their default slots before they are configured, so those ids stay reserved.
  private var existing: Set<String> {
    Set(["codex", "claudeAgent"]).union((model.serverSettings["providerInstances"]?.object ?? [:]).keys)
  }

  private var instanceId: String {
    if let id = identity.idOverride { return id }
    let label = identity.label
    if label.trimmingCharacters(in: .whitespaces).isEmpty || label == driverLabel {
      return Self.available(isAcp ? "\(driver)_custom" : driver, existing)
    }
    return Self.available(Self.derive(driver, label), existing)
  }

  private var instanceIdError: String? {
    let id = instanceId
    if id.isEmpty { return "Instance ID is required." }
    if id.count > 64 { return "Instance ID must be 64 characters or fewer." }
    if id.wholeMatch(of: /[a-zA-Z][a-zA-Z0-9_-]*/) == nil {
      return "Instance ID must start with a letter and use only letters, digits, '-', or '_'."
    }
    if existing.contains(id) { return "An instance named '\(id)' already exists." }
    return nil
  }

  private var acpSelectionError: String? {
    if isLocalAcp {
      return (config["commandPath"]?.string ?? "").trimmingCharacters(in: .whitespaces).isEmpty ? "Executable is required." : nil
    }
    let manualId = (config["agentId"]?.string ?? "").trimmingCharacters(in: .whitespaces)
    return selectedAcp != nil || (manualAcp && !manualId.isEmpty) ? nil : "Select an ACP or configure one manually."
  }

  private var steps: [String] {
    isAcp ? (isLocalAcp ? ["Provider", "Identity"] : ["Provider", "Identity", "Sign in"]) : ["Provider", "Identity", "Config"]
  }

  var body: some View {
    if addingChatGpt {
      AddChatGptAccountView(model: model, done: done)
    } else {
      VStack(alignment: .leading, spacing: 16) {
        header
        ScrollView {
          Group {
            switch step {
            case 0: providerStep
            case 1: identityStep
            default: configStep
            }
          }
          .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(minHeight: 240, maxHeight: 520)
        .fixedSize(horizontal: false, vertical: true)
        footer
      }
      .padding(20)
      .frame(width: 600)
    }
  }

  private var header: some View {
    VStack(alignment: .leading, spacing: 6) {
      Text("Add provider").font(.headline)
      Text("Add an account or configure a provider on \(model.label).").font(Theme.Text.sm).foregroundStyle(Theme.mutedForeground)
      HStack(spacing: 6) {
        ForEach(Array(steps.enumerated()), id: \.offset) { index, title in
          if index > 0 { Image(systemName: "chevron.right").font(.system(size: 9)).foregroundStyle(Theme.mutedForeground) }
          Text(title).font(Theme.Text.xs.weight(index == step ? .semibold : .regular))
            .foregroundStyle(index == step ? Theme.foreground : Theme.mutedForeground)
        }
      }
      .padding(.top, 4)
    }
  }

  @ViewBuilder private var providerStep: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text("Provider").font(Theme.Text.sm.weight(.medium))
      LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 8) {
        ForEach(Self.options, id: \.self) { candidate in optionCard(candidate) }
      }
      .disabled(preparing)
      HStack(spacing: 12) {
        Rectangle().fill(Theme.border.opacity(0.7)).frame(height: 1)
        Text(isAcp && manualAcp ? "Configuration" : "Or choose from ACP Registry").font(Theme.Text.xs).foregroundStyle(Theme.mutedForeground)
          .fixedSize()
        Rectangle().fill(Theme.border.opacity(0.7)).frame(height: 1)
      }
      .padding(.top, 4)
      if isAcp && manualAcp {
        manualAcpForm
      } else {
        AcpRegistrySearch(
          model: model, preparing: $preparing,
          configured: { agentId in
            (model.serverSettings["providerInstances"]?.object ?? [:]).values.contains {
              $0["driver"]?.string == "acpRegistry" && $0["config"]?["source"]?.string != "local" && $0["config"]?["agentId"]?.string == agentId
            }
          },
          onPrepared: acpPrepared, onManual: manualConfiguration, onLocal: { localConfiguration(deepSeek: false) })
      }
      if isAcp && attempted, let acpSelectionError {
        Text(acpSelectionError).font(Theme.Text.xxs).foregroundStyle(Theme.error)
      }
    }
  }

  private func optionCard(_ candidate: String) -> some View {
    let selected = option == candidate
    let label = candidate == Self.deepSeek ? "DeepSeek Harness" : ProviderDriver.label(candidate) ?? candidate
    return Button {
      if candidate == Self.deepSeek {
        localConfiguration(deepSeek: true)
      } else {
        option = candidate
        manualAcp = false
        attempted = false
      }
    } label: {
      HStack(spacing: 10) {
        ProviderMarkView(driver: candidate == Self.deepSeek ? "acpRegistry" : candidate).frame(width: 16, height: 16)
        Text(label).font(Theme.Text.sm.weight(.medium)).foregroundStyle(Theme.foreground).lineLimit(1)
        Spacer(minLength: 0)
        if let badge = ProviderDriver.badge(candidate) {
          Text(badge).font(Theme.Text.xxs.weight(.medium)).foregroundStyle(Theme.warning)
            .padding(.horizontal, 6).padding(.vertical, 1).background(Theme.warning.opacity(0.12), in: Capsule())
        }
        if selected {
          Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.primary)
        }
      }
      .padding(.horizontal, 12)
      .padding(.vertical, 10)
      .background(selected ? Theme.primary.opacity(0.1) : Theme.card, in: RoundedRectangle(cornerRadius: 8))
      .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(selected ? Theme.primary : Theme.border.opacity(0.6), lineWidth: selected ? 2 : 1))
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
  }

  @ViewBuilder private var manualAcpForm: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack(alignment: .top) {
        VStack(alignment: .leading, spacing: 2) {
          Text(isLocalAcp ? localAcpLabel : "Enter manually").font(Theme.Text.sm.weight(.medium))
          Text(
            isLocalAcp && option == Self.deepSeek
              ? "Install and configure DeepSeek Harness on \(model.label), then choose its executable below."
              : isLocalAcp ? "Run an installed ACP executable on \(model.label)."
              : "Enter an official registry ID and any local executable or auth override."
          )
          .font(Theme.Text.xs).foregroundStyle(Theme.mutedForeground)
          if isLocalAcp && option == Self.deepSeek {
            Button("DeepSeek Harness setup guide") { openExternal("https://github.com/deepseek-ai/deepseek-harness") }
              .buttonStyle(.link).font(Theme.Text.xs)
          }
        }
        Spacer()
        Button("Search registry") {
          option = "acpRegistry"
          manualAcp = false
          attempted = false
        }
        .buttonStyle(.borderless)
        .font(Theme.Text.xs)
      }
      configFields
    }
  }

  @ViewBuilder private var configFields: some View {
    let fields = ProviderDriver.fields(driver, config: .object(config))
    SettingsCard {
      ForEach(fields) { field in
        let current = config[field.key]?.string ?? ""
        SettingsRow(field.title, description: field.description, stacked: field.options.isEmpty) {
          if !field.options.isEmpty {
            let fallback = field.options.first?.value ?? ""
            Picker(field.title, selection: Binding(
              get: { current.isEmpty ? fallback : current },
              set: { setConfig(field, $0 == fallback ? "" : $0) })
            ) {
              ForEach(field.options.indices, id: \.self) { Text(field.options[$0].label).tag(field.options[$0].value) }
            }
            .settingsPicker()
          } else {
            SettingsTextField(value: current, placeholder: field.placeholder, width: nil, secure: field.secret) { setConfig(field, $0) }
          }
        }
      }
      if isLocalAcp {
        CommandArgumentsEditor(args: (config["commandArgs"]?.array ?? []).compactMap(\.string)) { args in
          configs[driver, default: [:]]["commandArgs"] = .array(args.map(JSON.string))
        }
      }
    }
  }

  @ViewBuilder private var identityStep: some View {
    VStack(alignment: .leading, spacing: 12) {
      if isAcp, let agent = selectedAcp {
        HStack(alignment: .top) {
          VStack(alignment: .leading, spacing: 2) {
            Text(agent["name"]?.string ?? "").font(Theme.Text.sm.weight(.medium))
            Text("v\(agent["version"]?.string ?? "") · \(agent["distribution"]?.string ?? "")").font(Theme.Text.xs).foregroundStyle(Theme.mutedForeground)
          }
          Spacer()
          if let website = agent["website"]?.string { Button("Docs") { openExternal(website) }.buttonStyle(.link).font(Theme.Text.xxs) }
          if let repository = agent["repository"]?.string { Button("Source") { openExternal(repository) }.buttonStyle(.link).font(Theme.Text.xxs) }
        }
        SettingsHairline()
      }
      SettingsCard {
        SettingsRow("Label", description: "Shown in the provider list.") {
          TextField("", text: Binding(get: { identity.label }, set: { value in updateIdentity { $0.label = value } }), prompt: Text("e.g. Work"))
            .textFieldStyle(.roundedBorder).frame(width: 224)
        }
        SettingsRow("Instance ID", description: "Letters, digits, '-', or '_'.", status: {
          if attempted, let instanceIdError { Text(instanceIdError).foregroundStyle(Theme.error) }
        }) {
          TextField("", text: Binding(get: { instanceId }, set: { value in updateIdentity { $0.idOverride = value } }), prompt: Text("\(driver)_work"))
            .textFieldStyle(.roundedBorder).font(Theme.Text.mono).frame(width: 224)
        }
        SettingsRow("Accent color", description: "Optional marker shown in the picker.") {
          ProviderAccentColorControl(value: identity.accentColor) { hex in updateIdentity { $0.accentColor = hex } }
        }
      }
    }
  }

  @ViewBuilder private var configStep: some View {
    if ProviderDriver.fields(driver, config: .object(config)).isEmpty {
      Text("This driver has no required configuration. You can add the instance now.").font(Theme.Text.sm).foregroundStyle(Theme.mutedForeground)
    } else {
      configFields
    }
  }

  @ViewBuilder private var footer: some View {
    HStack(spacing: 8) {
      if let error = model.actionError, attempted { Text(error).font(Theme.Text.xs).foregroundStyle(Theme.error).lineLimit(2) }
      Spacer()
      Button(step == 0 ? "Cancel" : "Back") {
        if step == 0 { done(nil) } else { step -= 1 }
      }
      .keyboardShortcut(.cancelAction)
      .disabled(saving || preparing)
      if step == 0 && driver == "codex" {
        Button("Configure manually") { next() }
        ChatGptButton { addingChatGpt = true }
      } else if step < (isAcp ? 1 : 2) {
        Button("Next", action: next).keyboardShortcut(.defaultAction).disabled(preparing)
      } else {
        Button(saving ? "Adding..." : isAcp && !isLocalAcp ? "Continue to sign-in" : "Add instance") { Task { await save() } }
          .keyboardShortcut(.defaultAction)
          .disabled(saving)
      }
    }
  }

  /// `resolveWizardNavigation`: the ACP choice gates the Provider step, the id gates Identity.
  private func next() {
    if step == 0, isAcp, acpSelectionError != nil {
      attempted = true
      return
    }
    if step == 1, instanceIdError != nil {
      attempted = true
      return
    }
    step += 1
  }

  private func updateIdentity(_ change: (inout Identity) -> Void) {
    var next = identity
    change(&next)
    identities[driver] = next
  }

  private func setConfig(_ field: ProviderDriver.Field, _ value: String) {
    let next = ProviderDriver.config(.object(config), setting: field, to: value)
    configs[driver] = next?.object
  }

  private func acpPrepared(_ agent: JSON) {
    option = "acpRegistry"
    let name = agent["name"]?.string ?? ""
    selectedAcp = agent
    manualAcp = false
    identities["acpRegistry"] = Identity(label: name, idOverride: Self.available(Self.derive("acpRegistry", name), existing))
    var config: [String: JSON] = ["agentId": agent["id"] ?? .null, "distribution": "auto"]
    if let icon = AcpRegistrySearch.officialIconURL(agent["icon"]?.string) { config["registryIconUrl"] = .string(icon.absoluteString) }
    configs["acpRegistry"] = config
    attempted = false
    step = 1
  }

  private func manualConfiguration() {
    option = "acpRegistry"
    selectedAcp = nil
    manualAcp = true
    configs["acpRegistry"] = nil
    identities["acpRegistry"] = Identity(label: "")
    attempted = false
  }

  private func localConfiguration(deepSeek: Bool) {
    option = deepSeek ? Self.deepSeek : "acpRegistry"
    selectedAcp = nil
    manualAcp = true
    var config: [String: JSON] = ["source": "local", "commandArgs": deepSeek ? ["--profile", "acp"] : []]
    if deepSeek { config["commandPath"] = "dsh" }
    configs["acpRegistry"] = config
    identities["acpRegistry"] = Identity(label: deepSeek ? "DeepSeek Harness" : "Local ACP")
    attempted = false
  }

  private func save() async {
    guard !saving else { return }
    attempted = true
    guard instanceIdError == nil, !isAcp || acpSelectionError == nil else { return }
    var config = self.config
    if driver == "codex" { config["setupMode"] = "existing" }
    // `withClaudeAccountDirectory`: a new Claude account shares conversations with the default home.
    let blank = { (key: String) in (config[key]?.string ?? "").trimmingCharacters(in: .whitespaces).isEmpty }
    if driver == "claudeAgent", blank("homePath"), blank("shadowHomePath") { config["shadowHomePath"] = .string("~/.claude-t3/\(instanceId)") }
    var instance: [String: JSON] = ["driver": .string(driver), "enabled": true]
    let label = identity.label.trimmingCharacters(in: .whitespacesAndNewlines)
    if !label.isEmpty { instance["displayName"] = .string(label) }
    if let accent = SettingsPatch.normalizedAccentColor(identity.accentColor) { instance["accentColor"] = .string(accent) }
    if !config.isEmpty { instance["config"] = .object(config) }
    let id = instanceId
    saving = true
    await model.updateSettings(SettingsPatch.providerInstance("create", instanceId: id, instance: .object(instance)))
    saving = false
    // An ACP agent's sign-in shows in the editor's Account row once it is selected.
    if model.actionError == nil { done(id) }
  }

  /// `deriveInstanceId`: the driver and a 48-character slug of the label.
  static func derive(_ driver: String, _ label: String) -> String {
    let slug = label.lowercased().replacing(/[^a-z0-9]+/, with: "_").trimmingCharacters(in: CharacterSet(charactersIn: "_")).prefix(48)
    return slug.isEmpty ? "" : "\(driver)_\(slug)"
  }

  /// `deriveAvailableInstanceId`: `_2`, `_3`… until the id is free.
  static func available(_ base: String, _ existing: Set<String>) -> String {
    guard !base.isEmpty, existing.contains(base) else { return base }
    var suffix = 2
    while true {
      let candidate = "\(base.prefix(64 - "_\(suffix)".count))_\(suffix)"
      if !existing.contains(candidate) { return candidate }
      suffix += 1
    }
  }
}

/// AddCodexAccountDialog.tsx: name a managed Codex instance, then sign in to it.
private struct AddChatGptAccountView: View {
  let model: AppModel
  let done: (String?) -> Void
  @State private var name = "Personal"
  @State private var instanceId: String?
  @State private var pending = false

  private var displayName: String { "ChatGPT - \(name.trimmingCharacters(in: .whitespaces))" }

  var body: some View {
    let provider = model.config["providers"]?.array?.first { $0["instanceId"]?.string == instanceId }
    VStack(alignment: .leading, spacing: 16) {
      VStack(alignment: .leading, spacing: 4) {
        Text(instanceId != nil ? displayName : "Add ChatGPT account").font(.headline)
        Text("Each account has its own Codex instance and sign-in. Choose the other account on the sign-in page.")
          .font(Theme.Text.sm).foregroundStyle(Theme.mutedForeground)
      }
      SettingsCard {
        if let instanceId {
          if let provider, provider["setup"] != nil {
            CodexManagedSetup(model: model, instanceId: instanceId, provider: provider, enabled: true, autoStart: true) { done(instanceId) }
          } else {
            SettingsRow("Codex runtime", description: "Preparing managed setup.")
          }
        } else {
          SettingsRow("Account name", description: "Shown in the provider list and model picker.") {
            TextField("", text: $name, prompt: Text("e.g. Personal or Work")).textFieldStyle(.roundedBorder).frame(width: 224)
              .disabled(pending).onSubmit { Task { await create() } }
          }
        }
      }
      HStack {
        if let error = model.actionError { Text(error).font(Theme.Text.xs).foregroundStyle(Theme.error).lineLimit(2) }
        Spacer()
        if let instanceId {
          Button("Finish later") { done(instanceId) }
        } else {
          Button("Cancel") { done(nil) }.keyboardShortcut(.cancelAction).disabled(pending)
          Button(pending ? "Adding account…" : "Continue") { Task { await create() } }
            .keyboardShortcut(.defaultAction)
            .disabled(pending || name.trimmingCharacters(in: .whitespaces).isEmpty)
        }
      }
    }
    .padding(20)
    .frame(width: 600)
    .onChange(of: provider?["auth"]?["status"]?.string) { _, status in
      if status == "authenticated", let instanceId { done(instanceId) }
    }
  }

  private func create() async {
    guard !pending, !name.trimmingCharacters(in: .whitespaces).isEmpty else { return }
    pending = true
    let id = "codex_\(UUID().uuidString.lowercased())"
    await model.updateSettings(SettingsPatch.managedCodexAccount(instanceId: id, name: name))
    if model.actionError == nil { instanceId = id }
    pending = false
  }
}

/// AcpRegistrySearchStep.tsx: `server.searchAcpRegistry` as the query settles,
/// then `server.prepareAcpRegistryAgent` for the chosen agent.
struct AcpRegistrySearch: View {
  let model: AppModel
  @Binding var preparing: Bool
  let configured: (String) -> Bool
  let onPrepared: (JSON) -> Void
  let onManual: () -> Void
  let onLocal: () -> Void
  @State private var query = ""
  @State private var submitted = ""
  @State private var results: [JSON]?
  @State private var loading = false
  @State private var error: String?
  @State private var preparingId: String?

  /// `ACP_REGISTRY_MAX_AGENTS`: an empty query lists the whole registry.
  private static let maxAgents = 512

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack(spacing: 8) {
        HStack(spacing: 6) {
          Image(systemName: "magnifyingglass").foregroundStyle(Theme.mutedForeground)
          TextField("", text: $query, prompt: Text("Search agents…"))
            .textFieldStyle(.plain)
            .onSubmit { submitted = query.trimmingCharacters(in: .whitespaces) }
            .accessibilityLabel("Search ACP Registry")
        }
        .font(Theme.Text.sm)
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(Theme.background, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.input))
        Button("Enter manually", action: onManual).buttonStyle(.borderless)
        Button("Local ACP command", action: onLocal)
      }
      .disabled(preparingId != nil)
      if let error { Text(error).font(Theme.Text.xs).foregroundStyle(Theme.error) }
      if loading && results == nil {
        Text("Searching the registry...").font(Theme.Text.sm).foregroundStyle(Theme.mutedForeground)
          .frame(maxWidth: .infinity, minHeight: 80)
      }
      if let results {
        if results.isEmpty {
          VStack(spacing: 4) {
            Text("No compatible agents found").font(Theme.Text.sm.weight(.medium))
            Text("Try a broader search.").font(Theme.Text.xs).foregroundStyle(Theme.mutedForeground)
          }
          .frame(maxWidth: .infinity, minHeight: 112)
          .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(Theme.border, style: StrokeStyle(lineWidth: 1, dash: [4])))
        } else {
          // Lazy, so only rows scrolled into view load their icons.
          ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
              ForEach(results, id: \.self) { agent in row(agent) }
            }
            .padding(.trailing, 10)
          }
          .frame(height: 256)
        }
      }
    }
    .task(id: query) {
      try? await Task.sleep(for: .milliseconds(300))
      if !Task.isCancelled { submitted = query.trimmingCharacters(in: .whitespaces) }
    }
    .task(id: submitted) { await search(submitted) }
    .onDisappear { preparing = false }
  }

  private func row(_ agent: JSON) -> some View {
    let id = agent["id"]?.string ?? ""
    let name = agent["name"]?.string ?? id
    let added = configured(id)
    let isPreparing = preparingId == id
    let about = agent["website"]?.string ?? agent["repository"]?.string
    return HStack(spacing: 12) {
      AcpAgentIcon(url: Self.officialIconURL(agent["icon"]?.string)).frame(width: 24, height: 24)
      VStack(alignment: .leading, spacing: 2) {
        Text(name).font(Theme.Text.sm.weight(.medium)).lineLimit(1)
        if let description = agent["description"]?.string, !description.isEmpty {
          Text(description).font(Theme.Text.xs).foregroundStyle(Theme.mutedForeground).lineLimit(1)
        }
      }
      Spacer(minLength: 8)
      if let about { SettingsIconButton(icon: "arrow.up.right.square", label: "About \(name)") { openExternal(about) } }
      Button(added ? "Added" : isPreparing ? (agent["distribution"]?.string == "binary" ? "Downloading" : "Preparing") : "Add") {
        Task { await prepare(agent) }
      }
      .controlSize(.small)
      .disabled(added || preparingId != nil)
    }
    .padding(.vertical, 8)
  }

  private func search(_ text: String) async {
    loading = true
    error = nil
    let payload: JSON = text.isEmpty ? ["query": "", "limit": .number(Double(Self.maxAgents))] : ["query": .string(String(text.prefix(120)))]
    do {
      let result = try await model.setupCall("server.searchAcpRegistry", payload)
      if !Task.isCancelled { results = result["agents"]?.array ?? [] }
    } catch {
      if !Task.isCancelled { self.error = setupErrorMessage(error, fallback: "Could not search the ACP Registry.") }
    }
    loading = false
  }

  private func prepare(_ agent: JSON) async {
    guard let id = agent["id"]?.string, preparingId == nil else { return }
    error = nil
    preparingId = id
    preparing = true
    defer {
      preparingId = nil
      preparing = false
    }
    do {
      let prepared = try await model.setupCall("server.prepareAcpRegistryAgent", ["agentId": .string(id)])
      onPrepared(agent.setting("id", prepared["agentId"]).setting("version", prepared["version"]).setting("distribution", prepared["distribution"]))
    } catch {
      self.error = setupErrorMessage(error, fallback: "The ACP could not be prepared.")
    }
  }

  /// `resolveOfficialAcpRegistryIconUrl`: only the official CDN over HTTPS.
  static func officialIconURL(_ icon: String?) -> URL? {
    guard let icon, let url = URL(string: icon), url.scheme == "https", url.host == "cdn.agentclientprotocol.com",
      url.port == nil, url.user == nil, url.password == nil
    else { return nil }
    return url
  }
}

/// A registry agent's icon, or the generic mark while it loads or if it fails.
/// Registry icons are SVG, which `AsyncImage` does not decode but `NSImage` does.
struct AcpAgentIcon: View {
  let url: URL?
  @State private var image: NSImage?

  @MainActor private static let cache = NSCache<NSURL, NSImage>()

  var body: some View {
    Group {
      if let image {
        Image(nsImage: image).renderingMode(.template).resizable().scaledToFit()
      } else {
        Image(systemName: "cpu")
      }
    }
    .foregroundStyle(Theme.mutedForeground)
    .task(id: url) {
      guard let url else { return }
      if let cached = Self.cache.object(forKey: url as NSURL) {
        image = cached
        return
      }
      // AcpRegistryIcon.tsx: images only, at most 512 KB.
      guard let (data, response) = try? await URLSession.shared.data(from: url),
        (response as? HTTPURLResponse)?.statusCode == 200, response.mimeType?.hasPrefix("image/") == true,
        data.count <= 512 * 1024, let loaded = NSImage(data: data)
      else { return }
      Self.cache.setObject(loaded, forKey: url as NSURL)
      image = loaded
    }
  }
}
