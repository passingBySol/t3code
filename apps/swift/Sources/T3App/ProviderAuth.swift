import AppKit
import SwiftUI
import T3Core
import T3Net

extension AppModel {
  /// A provider setup RPC (`provider.auth.*`, `provider.install.*`, ACP registry).
  /// Errors stay with the caller, which shows them next to the control.
  func setupCall(_ method: String, _ payload: JSON) async throws -> JSON {
    guard let connection = viewConnection else { throw RpcError.closed("Not connected") }
    return try await connection.call(method, payload: payload)
  }
}

/// The readable part of an RPC failure: a ProviderSetupError's `detail`, or any `message`.
func setupErrorMessage(_ error: Error, fallback: String) -> String {
  func find(_ value: JSON) -> String? {
    if let detail = value["detail"]?.string, !detail.isEmpty { return detail }
    if let message = value["message"]?.string, !message.isEmpty { return message }
    for child in value.object?.values.map({ $0 }) ?? value.array ?? [] {
      if let found = find(child) { return found }
    }
    return nil
  }
  if case .failure(let cause) = error as? RpcError, let message = find(cause) { return message }
  return fallback
}

func openExternal(_ url: String) {
  if let url = URL(string: url) { NSWorkspace.shared.open(url) }
}

func copyToPasteboard(_ text: String) {
  NSPasteboard.general.clearContents()
  NSPasteboard.general.setString(text, forType: .string)
}

/// Auth and install state for one instance, pushed by `provider.auth.subscribe`
/// and `provider.install.subscribe`. Views follow them only while visible.
@MainActor @Observable
final class ProviderSetupFeed {
  var auth: JSON?
  var authFailed = false
  var install: JSON?
  var installFailed = false

  func followAuth(_ model: AppModel, instanceId: String) async {
    guard let connection = model.viewConnection else { return }
    do {
      for try await values in connection.stream("provider.auth.subscribe", payload: ProviderSetupPayload.instance(instanceId)) {
        if let last = values.last { auth = last }
        authFailed = false
      }
    } catch {
      if !Task.isCancelled { authFailed = true }
    }
  }

  func followInstall(_ model: AppModel, instanceId: String) async {
    guard let connection = model.viewConnection else { return }
    do {
      for try await values in connection.stream("provider.install.subscribe", payload: ProviderSetupPayload.instance(instanceId)) {
        if let last = values.last { install = last }
        installFailed = false
      }
    } catch {
      if !Task.isCancelled { installFailed = true }
    }
  }
}

/// One in-flight setup command at a time, with its error (the web's `run`).
@MainActor @Observable
final class SetupRunner {
  var pending = false
  var error: String?

  @discardableResult
  func run(_ fallback: String, _ work: () async throws -> Void) async -> Bool {
    guard !pending else { return false }
    pending = true
    error = nil
    defer { pending = false }
    do {
      try await work()
      return true
    } catch {
      self.error = setupErrorMessage(error, fallback: fallback)
      return false
    }
  }
}

/// The Setup section's "Account" row (ProviderAuthenticationSection.tsx).
struct ProviderAuthSection: View {
  let model: AppModel
  let instanceId: String
  let provider: JSON
  @State private var feed = ProviderSetupFeed()
  @State private var runner = SetupRunner()
  @State private var methodId = ""
  @State private var values: [String: String] = [:]
  @State private var draftId = ""
  @State private var terminalInput = ""
  @State private var confirmingSignOut = false

  private var auth: JSON? { feed.auth }
  private var interaction: JSON? { auth?["interaction"].flatMap { $0.isNull ? nil : $0 } }
  private var phase: String? { auth?["phase"]?.string }
  private var active: Bool { ["starting", "waiting", "verifying"].contains(phase ?? "") }
  private var authStatus: String? { provider["auth"]?["status"]?.string }
  private var signedIn: Bool { authStatus == "authenticated" || (authStatus == "unknown" && phase == "succeeded") }
  private var methods: [JSON]? { auth?["methods"]?.array }
  private var isDiscovering: Bool {
    provider["driver"]?.string == "acpRegistry" && !active && !signedIn && !feed.authFailed && methods == nil
  }
  private var needsExternalSetup: Bool {
    !active && !signedIn
      && (provider["setup"]?["canAuthenticate"]?.bool == false
        || (provider["driver"]?.string == "acpRegistry" && methods?.isEmpty == true))
  }
  private var url: String? {
    let type = interaction?["type"]?.string
    return type == "browser" || type == "deviceCode" ? interaction?["url"]?.string : auth?["authorizationUrl"]?.string
  }
  private var disabled: Bool { runner.pending || feed.authFailed || isDiscovering }
  private var currentDraft: String { "\(auth?["flowId"]?.string ?? ""):\(interaction?["id"]?.string ?? "")" }
  private var acceptsCallback: Bool {
    guard url != nil else { return false }
    guard let interaction else { return true }
    return interaction["type"]?.string == "browser" && interaction["acceptsCallback"]?.bool == true
  }

  private var accountDescription: String {
    if active {
      if phase == "starting" { return "Starting sign-in…" }
      if phase == "verifying" { return "Checking your account…" }
      switch interaction?["type"]?.string {
      case "terminal": return "Complete sign-in in the terminal below."
      case "credentials": return "Enter your credentials below."
      default: return "Finish signing in in your browser."
      }
    }
    if signedIn { return "Signed in." }
    if isDiscovering { return "Discovering sign-in methods…" }
    if needsExternalSetup { return "No in-app sign-in advertised. Follow the provider's docs to finish setup." }
    return "Sign in on \(model.label)."
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      SettingsRow("Account", status: { status }) { controls }
      details
    }
    .task(id: instanceId) { await feed.followAuth(model, instanceId: instanceId) }
    .alert("Sign out?", isPresented: $confirmingSignOut) {
      Button("Cancel", role: .cancel) {}
      Button("Sign out", role: .destructive) {
        Task { await runner.run("Provider sign-in failed. Try again.") { _ = try await model.setupCall("provider.auth.logout", ProviderSetupPayload.instance(instanceId)) } }
      }
    } message: {
      Text(
        "Sign out of \(provider["displayName"]?.string ?? provider["driver"]?.string ?? instanceId) on \(model.label)? This stops running threads that share this sign-in. Thread history is kept."
      )
    }
  }

  @ViewBuilder private var status: some View {
    let email = provider["auth"]?["email"]?.string?.trimmingCharacters(in: .whitespaces) ?? ""
    if signedIn && !active && !email.isEmpty {
      HStack(spacing: 4) {
        Text("Signed in as")
        RedactedEmail(value: email)
      }
    } else {
      Text(accountDescription)
    }
    if phase == "failed", let message = auth?["message"]?.string {
      Text(message).fixedSize(horizontal: false, vertical: true)
    }
  }

  @ViewBuilder private var controls: some View {
    if !active, let methods, methods.count > 1 {
      let known = methods.contains { $0["id"]?.string == methodId }
      Picker("Sign-in method", selection: Binding(get: { known ? methodId : "" }, set: { methodId = $0 })) {
        Text("Provider default").tag("")
        ForEach(methods.indices, id: \.self) { index in
          Text(methods[index]["name"]?.string ?? "").tag(methods[index]["id"]?.string ?? "")
        }
      }
      .settingsPicker()
      .disabled(disabled)
    }
    if let url {
      Button("Open browser") { Task { await openBrowser(url) } }.disabled(disabled)
      SettingsIconButton(icon: "doc.on.doc", label: "Copy sign-in link") {
        copyToPasteboard(url)
        // The link only works once consent is recorded.
        if interaction?["type"]?.string == "browser", interaction?["requiresConsent"]?.bool == true {
          Task { _ = await send(["type": "browser", "action": "accept"]) }
        }
      }
      .disabled(disabled)
    }
    if needsExternalSetup, let docs = provider["setup"]?["documentationUrl"]?.string {
      Button("Open docs") { openExternal(docs) }
    } else if active, let flowId = auth?["flowId"]?.string {
      Button("Cancel") {
        Task { await runner.run("Provider sign-in failed. Try again.") { _ = try await model.setupCall("provider.auth.cancel", ProviderSetupPayload.authCancel(instanceId: instanceId, flowId: flowId)) } }
      }
      .buttonStyle(.borderless)
      .disabled(disabled)
    } else if !active && !needsExternalSetup && provider["setup"]?["canAuthenticate"]?.bool != false {
      Button(signedIn ? "Change account" : phase == "failed" || phase == "cancelled" ? "Retry sign-in" : "Sign in") {
        Task { await start() }
      }
      .disabled(disabled || provider["enabled"]?.bool == false || provider["installed"]?.bool == false || auth == nil)
    }
    if !active && signedIn && (provider["auth"]?["canLogout"]?.bool ?? provider["setup"]?["canAuthenticate"]?.bool ?? false) {
      Button("Sign out") { confirmingSignOut = true }
        .buttonStyle(.borderless)
        .disabled(disabled || auth == nil)
    }
  }

  @ViewBuilder private var details: some View {
    let type = interaction?["type"]?.string
    let fieldValues = draftId == currentDraft ? values : [:]
    VStack(alignment: .leading, spacing: 8) {
      if type == "deviceCode", let code = interaction?["userCode"]?.string {
        HStack(spacing: 4) {
          Text("Enter code").foregroundStyle(Theme.mutedForeground)
          Text(code).font(Theme.Text.mono).foregroundStyle(Theme.foreground).textSelection(.enabled)
          Text("in your browser.").foregroundStyle(Theme.mutedForeground)
        }
        .font(Theme.Text.sm)
      }
      if type == "terminal" { terminal }
      if type == "credentials" {
        ForEach(interaction?["fields"]?.array ?? [], id: \.["name"]?.string) { field in
          let name = field["name"]?.string ?? ""
          VStack(alignment: .leading, spacing: 4) {
            Text(field["label"]?.string ?? name).font(Theme.Text.sm)
            draftField(name, secret: field["secret"]?.bool == true, values: fieldValues)
          }
        }
        Button("Connect") {
          Task { if await send(["type": "credentials", "values": .object(fieldValues.mapValues(JSON.string))]) { values = [:] } }
        }
        .disabled(disabled)
      }
      if acceptsCallback, let flowId = auth?["flowId"]?.string {
        Text("If the final localhost page does not load, paste its full URL here.").font(Theme.Text.sm)
        draftField("callback", secret: false, values: fieldValues)
        let callback = fieldValues["callback"]?.trimmingCharacters(in: .whitespaces) ?? ""
        Button("Continue") {
          Task {
            let sent = await runner.run("Provider sign-in failed. Try again.") {
              _ = try await model.setupCall(
                "provider.auth.complete",
                ProviderSetupPayload.authComplete(instanceId: instanceId, flowId: flowId, callbackUrl: callback))
            }
            if sent { values = [:] }
          }
        }
        .disabled(disabled || callback.isEmpty)
      }
      if let error = runner.error ?? (feed.authFailed ? "Could not read sign-in status. Reconnect and try again." : nil) {
        Text(error).font(Theme.Text.xs).foregroundStyle(Theme.error).fixedSize(horizontal: false, vertical: true)
      }
    }
    .padding(.horizontal, 16)
    .padding(.bottom, 4)
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  /// Not a terminal emulator: the latest output, and a line sent with Return.
  @ViewBuilder private var terminal: some View {
    let output = interaction?["output"]?.string ?? ""
    ScrollView {
      Text(output.isEmpty ? " " : output).font(Theme.Text.mono).textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading).padding(8)
    }
    .defaultScrollAnchor(.bottom)
    .frame(height: 160)
    .background(Theme.background, in: RoundedRectangle(cornerRadius: 8))
    .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.input) }
    TextField("", text: $terminalInput, prompt: Text("Type a response and press Return"))
      .textFieldStyle(.roundedBorder)
      .font(Theme.Text.mono)
      .disabled(disabled)
      .onSubmit {
        let line = terminalInput + "\r"
        terminalInput = ""
        Task { await sendTerminal(line) }
      }
  }

  private func draftField(_ name: String, secret: Bool, values fieldValues: [String: String]) -> some View {
    let binding = Binding(
      get: { fieldValues[name] ?? "" },
      set: { value in
        if draftId != currentDraft { values = [:] }
        draftId = currentDraft
        values[name] = String(value.prefix(16_384))
      })
    return Group {
      if secret { SecureField("", text: binding) } else { TextField("", text: binding) }
    }
    .textFieldStyle(.roundedBorder)
    .disabled(disabled)
  }

  private func start() async {
    let known = !methodId.isEmpty && methods?.contains(where: { $0["id"]?.string == methodId }) == true
    await runner.run("Provider sign-in failed. Try again.") {
      _ = try await model.setupCall(
        "provider.auth.start", ProviderSetupPayload.authStart(instanceId: instanceId, methodId: known ? methodId : nil))
    }
  }

  private func send(_ response: JSON) async -> Bool {
    guard let flowId = auth?["flowId"]?.string, let interactionId = interaction?["id"]?.string else { return false }
    return await runner.run("Provider sign-in failed. Try again.") {
      _ = try await model.setupCall(
        "provider.auth.respond",
        ProviderSetupPayload.authRespond(
          instanceId: instanceId, flowId: flowId, interactionId: interactionId, response: response))
    }
  }

  /// Terminal input goes in 4 KB chunks, in order.
  private func sendTerminal(_ text: String) async {
    guard let flowId = auth?["flowId"]?.string, let interactionId = interaction?["id"]?.string else { return }
    var rest = Substring(text)
    repeat {
      let chunk = rest.prefix(4_096)
      rest = rest.dropFirst(chunk.count)
      do {
        _ = try await model.setupCall(
          "provider.auth.respond",
          ProviderSetupPayload.authRespond(
            instanceId: instanceId, flowId: flowId, interactionId: interactionId,
            response: ["type": "terminal", "data": .string(String(chunk))]))
      } catch {
        runner.error = "The provider sign-in terminal is no longer available."
        return
      }
    } while !rest.isEmpty
  }

  private func openBrowser(_ url: String) async {
    if interaction?["type"]?.string == "browser", interaction?["requiresConsent"]?.bool == true {
      guard await send(["type": "browser", "action": "accept"]) else { return }
    }
    openExternal(url)
  }
}

/// Blurred until clicked (RedactedSensitiveText.tsx).
struct RedactedEmail: View {
  let value: String
  @State private var revealed = false

  var body: some View {
    Button { revealed.toggle() } label: {
      Text(value).lineLimit(1).blur(radius: revealed ? 0 : 3.5)
    }
    .buttonStyle(.plain)
    .help(revealed ? "Click to hide email" : "Click to reveal email")
    .accessibilityLabel(revealed ? value : "Hidden email")
  }
}

/// `CHATGPT_USAGE_URL` (packages/shared/src/usageLimits.ts).
let chatGptUsageURL = "https://chatgpt.com/#settings/Usage"

/// "ChatGPT account" for a managed Codex instance (CodexSetupSection.tsx
/// `ManagedCodexSetup`, settings presentation). T3 Code installs Codex, then
/// signs in with `methodId: "chatgpt"`.
///
/// `callbackMode` follows the web client without a desktop bridge: a server on
/// this Mac runs its own loopback callback (`server`), so the browser returns
/// to it; a remote server cannot receive that redirect, so the flow uses
/// `client` and the user pastes the final localhost URL back here.
struct CodexManagedSetup: View {
  let model: AppModel
  let instanceId: String
  let provider: JSON?
  let enabled: Bool
  var autoStart = false
  var onSignInCancelled: (() -> Void)?
  @State private var feed = ProviderSetupFeed()
  @State private var runner = SetupRunner()
  @State private var awaitingProvider = false
  @State private var continueWithSignIn: String?
  @State private var openRequested = false
  @State private var openedFlow: String?
  @State private var requestedMethodId = "chatgpt"
  @State private var callbackDraft = (flowId: "", value: "")
  @State private var callbackHelpOpen = false
  @State private var accountPickerOpen = false
  @State private var autoStartHandled = false

  private var auth: JSON? { feed.auth }
  private var install: JSON? { feed.install }
  private var phase: String? { auth?["phase"]?.string }
  private var methods: [JSON] { auth?["methods"]?.array ?? [] }
  private var url: String? {
    auth?["interaction"]?["type"]?.string == "browser" ? auth?["interaction"]?["url"]?.string : auth?["authorizationUrl"]?.string
  }
  private var remote: Bool { !model.serverIsLocal }
  private var installed: Bool { install?["installedVersion"]?.string != nil }
  private var authenticated: Bool { provider?["auth"]?["status"]?.string == "authenticated" }
  private var updateAvailable: Bool {
    installed && install?["source"]?.string != "local" && install?["version"]?.string != nil
      && install?["version"] != install?["installedVersion"]
  }
  private var finishingSignIn: Bool { awaitingProvider && !authenticated && phase == "succeeded" }
  private var waitingForAuthState: Bool { awaitingProvider && !authenticated && (auth == nil || phase == "idle") }
  private var authInProgress: Bool {
    finishingSignIn || waitingForAuthState || ["starting", "waiting", "verifying"].contains(phase ?? "")
  }
  private var installActive: Bool { ["downloading", "extracting", "verifying"].contains(install?["phase"]?.string ?? "") }
  private var startingAutomatically: Bool { autoStart && !autoStartHandled }
  private var authActive: Bool { startingAutomatically || authInProgress || (runner.pending && !installActive) }
  private var unavailable: Bool { !enabled || runner.pending || feed.authFailed || feed.installFailed }
  private var busy: Bool { runner.pending || authInProgress || installActive }
  private var hasSavedAccount: Bool { methods.contains { $0["id"]?.string?.hasPrefix("chatgpt-profile:") == true } }
  private var canStart: Bool {
    installed ? provider?["setup"]?["canAuthenticate"]?.bool == true : provider?["setup"]?["canInstall"]?.bool == true
  }

  private var runtimeDescription: String {
    switch install?["phase"]?.string {
    case "downloading":
      let downloaded = String(format: "%.1f", (install?["downloadedBytes"]?.number ?? 0) / 1_000_000)
      let total = install?["totalBytes"]?.number.map { " of " + String(format: "%.1f", $0 / 1_000_000) } ?? ""
      return "Downloading \(downloaded)\(total) MB."
    case "extracting": return "Installing Codex."
    case "verifying": return "Checking Codex."
    default:
      if installed {
        let source = install?["source"]?.string == "local" ? "Using your installed Codex" : "Managed by T3 Code"
        return "\(source)\(install?["installedVersion"]?.string.map { " · v\($0)" } ?? "")."
      }
      return install?["message"]?.string ?? "T3 Code downloads and manages Codex for you."
    }
  }

  private var accountDescription: String? {
    if finishingSignIn { return "Finishing sign-in..." }
    if installActive { return runtimeDescription }
    if authActive || phase == "failed" || phase == "cancelled" {
      let email = methods.first { $0["id"]?.string == requestedMethodId }?["accountEmail"]?.string
      if phase == "waiting", let email { return "Continue as \(email) on OpenAI." }
      return auth?["message"]?.string ?? "Finish signing in in your browser."
    }
    if authenticated { return nil }
    return methods.first { $0["id"]?.string == "chatgpt" }?["accountEmail"]?.string ?? "Use your ChatGPT subscription."
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      SettingsRow("ChatGPT account", status: { status }) { controls }
      if authenticated {
        HStack {
          Spacer()
          SettingsGhostButton(icon: "arrow.up.right.square", action: { openExternal(chatGptUsageURL) }) { Text("Manage usage") }
        }
        .padding(.horizontal, 16).padding(.bottom, 6)
      }
      footer
    }
    .task(id: instanceId) { await feed.followAuth(model, instanceId: instanceId) }
    .task(id: instanceId) { await feed.followInstall(model, instanceId: instanceId) }
    .onChange(of: phase) { _, now in
      if awaitingProvider, now == "succeeded" {
        Task { await model.providerCall("server.refreshProviders", ["instanceId": .string(instanceId)]) }
      }
      if now == "failed" || now == "cancelled" { awaitingProvider = false }
      openPageIfRequested()
    }
    .onChange(of: authenticated) { _, now in if now { awaitingProvider = false } }
    .onChange(of: url) { openPageIfRequested() }
    .onChange(of: installed) { continueAfterInstall() }
    .onChange(of: install?["phase"]?.string) { continueAfterInstall() }
    .onChange(of: feed.install == nil) { startAutomaticallyIfReady() }
    .onChange(of: provider?["setup"]?["canInstall"]?.bool) { startAutomaticallyIfReady() }
    .onAppear(perform: startAutomaticallyIfReady)
    .sheet(isPresented: $accountPickerOpen) {
      ChatGptAccountPicker(methods: methods) { methodId in
        accountPickerOpen = false
        if let methodId {
          Task { await setup(methods.contains { $0["id"]?.string == methodId } ? methodId : "chatgpt-change-account") }
        }
      }
    }
  }

  @ViewBuilder private var status: some View {
    if let accountDescription {
      Text(accountDescription).fixedSize(horizontal: false, vertical: true)
    } else if let email = provider?["auth"]?["email"]?.string?.trimmingCharacters(in: .whitespaces), !email.isEmpty {
      HStack(spacing: 4) {
        Text("Signed in as")
        RedactedEmail(value: email)
      }
    } else {
      Text("Signed in with ChatGPT.")
    }
  }

  @ViewBuilder private var controls: some View {
    if authActive {
      Button(waitingLabel) { if let url { openExternal(url) } }
        .buttonStyle(.borderedProminent).tint(remote ? Theme.primary : Theme.muted)
        .disabled(url == nil || phase != "waiting")
      if !finishingSignIn {
        Button("Cancel") {
          openRequested = false
          awaitingProvider = false
          guard let flowId = auth?["flowId"]?.string else { return }
          Task {
            await runner.run("Codex setup failed. Try again.") {
              _ = try await model.setupCall("provider.auth.cancel", ProviderSetupPayload.authCancel(instanceId: instanceId, flowId: flowId))
            }
          }
          onSignInCancelled?()
        }
        .buttonStyle(.borderless)
        .disabled(runner.pending)
      }
    } else if installActive {
      Button("Cancel") {
        guard let operationId = install?["operationId"]?.string else { return }
        continueWithSignIn = nil
        Task {
          await runner.run("Codex setup failed. Try again.") {
            _ = try await model.setupCall(
              "provider.install.cancel", ProviderSetupPayload.installCancel(instanceId: instanceId, operationId: operationId))
          }
        }
      }
      .buttonStyle(.borderless)
      .disabled(runner.pending)
    } else if authenticated {
      Button("Change account") { accountPickerOpen = true }.disabled(unavailable || busy)
      Button("Disconnect") {
        Task {
          await runner.run("Codex setup failed. Try again.") {
            _ = try await model.setupCall("provider.auth.logout", ProviderSetupPayload.instance(instanceId))
          }
        }
      }
      .buttonStyle(.borderless)
      .disabled(unavailable || busy)
    } else {
      ChatGptButton(title: runner.pending ? "Setting up..." : hasSavedAccount ? "Reconnect account" : "Continue with ChatGPT") {
        if hasSavedAccount { accountPickerOpen = true } else { Task { await setup() } }
      }
      .disabled(unavailable || busy || !canStart)
      if hasSavedAccount {
        Button("Use a different account") { Task { await setup("chatgpt-change-account") } }
          .buttonStyle(.borderless)
          .disabled(unavailable || busy)
      }
    }
  }

  private var waitingLabel: String {
    if finishingSignIn { return "Finishing sign-in..." }
    if phase == "waiting" { return remote ? "Open ChatGPT sign-in" : "Open sign-in page" }
    return "Signing in..."
  }

  @ViewBuilder private var footer: some View {
    VStack(alignment: .leading, spacing: 8) {
      if phase == "idle", let message = auth?["message"]?.string, message.hasPrefix("Signed out locally.") {
        Text(message).font(Theme.Text.xs).foregroundStyle(Theme.mutedForeground)
      }
      if phase == "waiting", let url, let flowId = auth?["flowId"]?.string {
        if !remote {
          Button {
            callbackHelpOpen.toggle()
          } label: {
            HStack(spacing: 6) {
              Text("Having trouble signing in?")
              Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold)).rotationEffect(.degrees(callbackHelpOpen ? 90 : 0))
            }
          }
          .buttonStyle(.plain)
          .font(Theme.Text.xs)
          .foregroundStyle(Theme.mutedForeground)
        }
        if remote || callbackHelpOpen { callbackCompletion(url: url, flowId: flowId) }
      }
      let failure = install?["phase"]?.string == "failed" ? install?["message"]?.string : nil
      if let error = runner.error ?? failure
        ?? (feed.authFailed || feed.installFailed ? "Could not read Codex setup status. Reconnect and try again." : nil)
      {
        Text(error).font(Theme.Text.xs).foregroundStyle(Theme.error).fixedSize(horizontal: false, vertical: true)
      }
    }
    .padding(.horizontal, 16)
    .padding(.bottom, 8)
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  @ViewBuilder private func callbackCompletion(url: String, flowId: String) -> some View {
    let value = callbackDraft.flowId == flowId ? callbackDraft.value : ""
    VStack(alignment: .leading, spacing: 8) {
      Text("If sign-in doesn't return to T3 Code, paste the URL from the final localhost page.")
        .font(Theme.Text.xs).foregroundStyle(Theme.mutedForeground)
      HStack(spacing: 8) {
        SecureField(
          "", text: Binding(get: { value }, set: { callbackDraft = (flowId, String($0.prefix(16_384))) }),
          prompt: Text("Paste the URL from the sign-in tab")
        )
        .textFieldStyle(.roundedBorder)
        .accessibilityLabel("ChatGPT sign-in redirect URL")
        Button("Connect") {
          let trimmed = value.trimmingCharacters(in: .whitespaces)
          Task {
            let connected = await runner.run("Codex setup failed. Try again.") {
              _ = try await model.setupCall(
                "provider.auth.complete",
                ProviderSetupPayload.authComplete(instanceId: instanceId, flowId: flowId, callbackUrl: trimmed))
            }
            if connected { callbackDraft = (flowId, "") }
          }
        }
        .disabled(runner.pending || value.trimmingCharacters(in: .whitespaces).isEmpty)
      }
      if !remote {
        SettingsGhostButton(icon: "arrow.up.right.square", action: { openExternal(url) }) { Text("Try sign-in in your browser") }
      }
    }
  }

  private func signIn(_ methodId: String = "chatgpt") async {
    guard !runner.pending else { return }
    openRequested = true
    requestedMethodId = methodId
    let started = await runner.run("Codex setup failed. Try again.") {
      _ = try await model.setupCall(
        "provider.auth.start",
        ProviderSetupPayload.authStart(instanceId: instanceId, methodId: methodId, callbackMode: remote ? "client" : "server"))
    }
    if started { awaitingProvider = true } else { openRequested = false }
  }

  private func setup(_ methodId: String = "chatgpt") async {
    guard !unavailable, !busy else { return }
    if installed && !updateAvailable {
      await signIn(methodId)
      return
    }
    continueWithSignIn = methodId
    let started = await runner.run("Codex setup failed. Try again.") {
      _ = try await model.setupCall("provider.install.start", ProviderSetupPayload.instance(instanceId))
    }
    if !started { continueWithSignIn = nil }
  }

  private func continueAfterInstall() {
    guard let methodId = continueWithSignIn, !runner.pending, !installActive else { return }
    let phase = install?["phase"]?.string
    if phase == "failed" || phase == "cancelled" {
      continueWithSignIn = nil
    } else if installed {
      continueWithSignIn = nil
      Task { await signIn(methodId) }
    }
  }

  /// A remote server's page cannot return here, so the user opens it from the button.
  private func openPageIfRequested() {
    guard openRequested, phase == "waiting", let flowId = auth?["flowId"]?.string, let url, openedFlow != flowId else { return }
    openedFlow = flowId
    openRequested = false
    if !remote { openExternal(url) }
  }

  private func startAutomaticallyIfReady() {
    guard autoStart, !autoStartHandled, !unavailable, !busy, feed.install != nil,
      provider?["setup"]?["canInstall"]?.bool == true
    else { return }
    autoStartHandled = true
    Task { await setup() }
  }
}

/// "Continue with ChatGPT" with the OpenAI mark (ChatGptConnectionButton.tsx).
struct ChatGptButton: View {
  var title = "Continue with ChatGPT"
  let action: () -> Void

  var body: some View {
    Button(action: action) {
      HStack(spacing: 6) {
        ProviderMarkView(driver: "codex").frame(width: 14, height: 14).foregroundStyle(.white)
        Text(title)
      }
    }
    .buttonStyle(.borderedProminent)
    .tint(Theme.primary)
  }
}

/// "Reconnect ChatGPT" (ChatGptAccountPicker.tsx): a saved profile or a different account.
private struct ChatGptAccountPicker: View {
  let methods: [JSON]
  let done: (String?) -> Void
  @State private var selection: String?

  var body: some View {
    let profiles = methods.filter { $0["id"]?.string?.hasPrefix("chatgpt-profile:") == true }
    let selected = selection ?? profiles.first?["id"]?.string ?? "chatgpt-change-account"
    VStack(alignment: .leading, spacing: 16) {
      VStack(alignment: .leading, spacing: 4) {
        Text("Reconnect ChatGPT").font(.headline)
        Text("On OpenAI, sign in with the account you choose here.").font(Theme.Text.sm).foregroundStyle(Theme.mutedForeground)
      }
      Picker("ChatGPT account to connect", selection: Binding(get: { selected }, set: { selection = $0 })) {
        ForEach(profiles, id: \.id) { profile in
          Text(profile["name"]?.string ?? "").tag(profile["id"]?.string ?? "")
        }
        Text("Use a different account").tag("chatgpt-change-account")
      }
      .pickerStyle(.radioGroup)
      .labelsHidden()
      HStack {
        Spacer()
        Button("Cancel") { done(nil) }.keyboardShortcut(.cancelAction)
        ChatGptButton { done(selected) }.keyboardShortcut(.defaultAction)
      }
    }
    .padding(20)
    .frame(width: 400)
  }
}

/// The managed Codex instance's read-only Runtime fields (`CodexManagedRuntimeFields`).
struct CodexManagedRuntimeFields: View {
  let model: AppModel
  let instanceId: String
  let provider: JSON?
  @State private var feed = ProviderSetupFeed()

  var body: some View {
    let paths = provider?["runtimePaths"]
    let shadow = paths?["shadowHomePath"]?.string
    Group {
      readOnlyRow(
        "Binary path", description: "Selected by T3 Code.", value: feed.install?["executablePath"]?.string,
        placeholder: feed.installFailed ? "Could not read runtime path" : "Not installed")
      readOnlyRow("CODEX_HOME path", description: "Shared Codex config, sessions, and state.", value: paths?["homePath"]?.string, placeholder: "Unavailable")
      readOnlyRow(
        "Shadow home path",
        description: shadow != nil ? "Account-specific home sharing the Codex state above." : "This instance uses the shared Codex home directly.",
        value: shadow, placeholder: paths != nil && paths?.isNull == false ? "Not used" : "Unavailable")
    }
    .task(id: instanceId) { await feed.followInstall(model, instanceId: instanceId) }
  }

  private func readOnlyRow(_ title: String, description: String, value: String?, placeholder: String) -> some View {
    SettingsRow(title, description: description, stacked: true) {
      Text(value ?? placeholder).font(Theme.Text.sm).foregroundStyle(value == nil ? Theme.mutedForeground : Theme.foreground.opacity(0.7))
        .lineLimit(1).truncationMode(.middle).textSelection(.enabled).help(value ?? "")
        .padding(.horizontal, 10).padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.muted.opacity(0.3), in: RoundedRectangle(cornerRadius: 8))
    }
  }
}
