import AuthenticationServices
import SwiftUI
import os
import T3Core
import T3Net

/// T3 Connect: Clerk sign-in, the account's environments from the relay, and
/// connecting to one through its tunnel (components/cloud/CloudEnvironmentConnectList.tsx,
/// client-runtime/src/relay/discovery.ts).
@MainActor @Observable
final class T3Connect {
  static let shared = T3Connect()

  enum Phase: Equatable {
    case signedOut
    case restoring
    case working
    case emailCode(signInId: String)
    case secondFactor(signInId: String, strategies: [String])
    case signedIn
  }

  enum Availability: Equatable {
    case checking, online, offline, error
  }

  struct Row: Identifiable, Equatable {
    let environment: Relay.Environment
    var availability: Availability = .checking
    var id: String { environment.environmentId }
  }

  var phase: Phase = .signedOut
  var user: Clerk.User?
  var rows: [Row] = []
  var loading = false
  var listError: String?
  var error: String?
  var connecting: Set<String> = []

  @ObservationIgnored let clerk = Clerk()
  @ObservationIgnored private(set) lazy var relay = Relay(
    url: Debug.environment["T3_RELAY_URL"].flatMap(URL.init(string:)) ?? Relay.defaultURL,
    clerkToken: { [weak self] in
      guard let self else { throw ClerkError.rejected("Signed out") }
      return try await self.clerkToken()
    })
  @ObservationIgnored private var authSession: ASWebAuthenticationSession?
  @ObservationIgnored private let anchor = AuthAnchor()

  /// `T3_CONNECT_CLERK_TOKEN` stands in for a Clerk session in scripted runs
  /// against a local relay (harness/fake-relay.ts).
  private static let scriptedToken = Debug.environment["T3_CONNECT_CLERK_TOKEN"]

  private init() {
    if Self.scriptedToken != nil {
      user = Clerk.User(sessionId: "scripted", userId: "scripted", name: "Scripted", email: "scripted@localhost")
      phase = .signedIn
    } else if clerk.hasClient {
      phase = .restoring
      Task { await restore() }
    }
  }

  private func clerkToken() async throws -> String {
    if let token = Self.scriptedToken { return token }
    guard let session = user?.sessionId else { throw ClerkError.rejected("Sign in to T3 Connect first.") }
    return try await clerk.token(sessionId: session)
  }

  private func restore() async {
    do {
      user = try await clerk.currentUser()
      phase = user == nil ? .signedOut : .signedIn
    } catch {
      // Offline at launch: keep the client and try again when the list is opened.
      phase = .signedOut
      self.error = "\(error)"
    }
  }

  // MARK: Sign-in

  static let providers: [(strategy: String, name: String)] = [
    ("oauth_github", "GitHub"), ("oauth_google", "Google"), ("oauth_apple", "Apple"), ("oauth_microsoft", "Microsoft"),
  ]

  func signIn(strategy: String) async {
    phase = .working
    error = nil
    do {
      let (signInId, url) = try await clerk.startOAuth(strategy: strategy)
      let callback = try await openAuthSession(url)
      await finish(try await clerk.finishOAuth(signInId: signInId, callback: callback))
    } catch {
      fail(error)
    }
  }

  func signIn(email: String) async {
    phase = .working
    error = nil
    do { await finish(try await clerk.startEmail(email.trimmingCharacters(in: .whitespaces))) } catch { fail(error) }
  }

  func submit(code: String) async {
    let trimmed = code.trimmingCharacters(in: .whitespaces)
    let current = phase
    phase = .working
    error = nil
    do {
      switch current {
      case .emailCode(let id): await finish(try await clerk.attemptEmailCode(signInId: id, code: trimmed))
      case .secondFactor(let id, let strategies):
        let strategy = trimmed.count == 6 && strategies.contains("totp") ? "totp" : "backup_code"
        await finish(try await clerk.attemptSecondFactor(signInId: id, strategy: strategy, code: trimmed))
      default: phase = current
      }
    } catch {
      phase = current
      self.error = "\(error)"
    }
  }

  func cancelSignIn() {
    authSession?.cancel()
    phase = .signedOut
    error = nil
  }

  private func finish(_ step: Clerk.Step) async {
    switch step {
    case .complete:
      do {
        user = try await clerk.currentUser()
        phase = user == nil ? .signedOut : .signedIn
        if user == nil { error = "Clerk finished the sign-in without an active session." }
        await refresh()
      } catch {
        fail(error)
      }
    case .needsEmailCode(let id): phase = .emailCode(signInId: id)
    case .needsSecondFactor(let id, let strategies): phase = .secondFactor(signInId: id, strategies: strategies)
    }
  }

  private func fail(_ error: Error) {
    phase = .signedOut
    if let auth = error as? ASWebAuthenticationSessionError, auth.code == .canceledLogin { return }
    self.error = "\(error)"
  }

  /// The provider page in the user's browser, returning on `t3code://app/`.
  private func openAuthSession(_ url: URL) async throws -> URL {
    try await withCheckedThrowingContinuation { continuation in
      // A session that fails to start may still call its completion handler.
      let pending = OSAllocatedUnfairLock<CheckedContinuation<URL, Error>?>(initialState: continuation)
      let resume: @Sendable (Result<URL, Error>) -> Void = { result in
        pending.withLock { pending in
          defer { pending = nil }
          return pending
        }?.resume(with: result)
      }
      let session = ASWebAuthenticationSession(url: url, callback: .customScheme("t3code")) { callback, error in
        if let callback { resume(.success(callback)) } else {
          resume(.failure(error ?? ClerkError.rejected("The sign-in window closed.")))
        }
      }
      session.presentationContextProvider = anchor
      authSession = session
      if !session.start() { resume(.failure(ClerkError.rejected("Could not open the sign-in window."))) }
    }
  }

  /// Sign-out also drops the environments reached through it, as the web does.
  func signOut(state: AppState) async {
    for model in state.environments where model.lease != nil { state.remove(model) }
    RelayLease.forgetAll()
    relay.reset()
    rows = []
    user = nil
    phase = .signedOut
    await clerk.signOut()
  }

  // MARK: Environments

  /// List first with every row checking, then one status call each (discovery.ts).
  func refresh() async {
    guard phase == .signedIn else { return }
    loading = true
    defer { loading = false }
    do {
      let environments = try await relay.environments()
      rows = environments.map { environment in
        rows.first { $0.id == environment.environmentId && $0.environment == environment } ?? Row(environment: environment)
      }
      listError = nil
    } catch {
      listError = "\(error)"
      return
    }
    await withTaskGroup(of: (String, Availability).self) { group in
      for row in rows {
        group.addTask { [relay] in
          let availability: Availability =
            switch try? await relay.status(environmentId: row.id) {
            case .online: .online
            case .offline: .offline
            case nil: .error
            }
          return (row.id, availability)
        }
      }
      for await (id, availability) in group {
        if let index = rows.firstIndex(where: { $0.id == id }) { rows[index].availability = availability }
      }
    }
  }

  func connect(_ environment: Relay.Environment, state: AppState) async {
    connecting.insert(environment.environmentId)
    defer { connecting.remove(environment.environmentId) }
    do {
      let grant = try await relay.connect(environmentId: environment.environmentId)
      let lease = RelayLease(environmentId: environment.environmentId, grant: grant)
      lease.save()
      if let existing = state.environment(grant.server.httpBase.absoluteString) { state.remove(existing, forget: false) }
      state.add(AppModel(server: grant.server, bearer: grant.bearer, lease: lease))
      state.selectedKey = grant.server.httpBase.absoluteString
      error = nil
    } catch {
      self.error = "Could not connect to \(environment.label): \(error)"
    }
  }

  func isConnected(_ environment: Relay.Environment, state: AppState) -> Bool {
    state.environments.contains { $0.lease?.environmentId == environment.environmentId }
  }
}

/// The hour-long environment token a relay connect grants, renewed through
/// the relay a minute before it lapses (`DPOP_ACCESS_TOKEN_REFRESH_SKEW_MS`).
/// An open socket outlives its token, so renewal only swaps the credential
/// HTTP calls and the next reconnect use.
@MainActor
final class RelayLease {
  let environmentId: String
  let server: ServerAddress
  private(set) var bearer: String
  private(set) var expiresAt: Date
  /// The connection to hand each renewed credential to.
  var onRenew: ((String) -> Void)?
  private var timer: Task<Void, Never>?
  private var renewal: Task<String, Error>?
  private var cancelled = false

  /// `T3_LEASE_RENEW_BEFORE=3590` renews ten seconds in, for scripted checks.
  static let skew = Double(Debug.environment["T3_LEASE_RENEW_BEFORE"] ?? "") ?? 60
  private static let storeKey = "t3connect.leases"

  init(environmentId: String, grant: Relay.Grant) {
    self.environmentId = environmentId
    server = grant.server
    bearer = grant.bearer
    expiresAt = grant.expiresAt
    schedule()
  }

  private init(environmentId: String, server: ServerAddress, bearer: String, expiresAt: Date) {
    self.environmentId = environmentId
    self.server = server
    self.bearer = bearer
    self.expiresAt = expiresAt
    schedule()
  }

  var needsRenewal: Bool { expiresAt.timeIntervalSinceNow < Self.skew }

  /// The current token, renewed first when it is about to lapse.
  func fresh() async throws -> String {
    needsRenewal ? try await renew() : bearer
  }

  /// Concurrent callers share one renewal.
  func renew() async throws -> String {
    if let renewal { return try await renewal.value }
    let running = Task { @MainActor in
      let grant = try await T3Connect.shared.relay.connect(environmentId: self.environmentId)
      // Cancelled while renewing: the environment is gone, so keep nothing.
      guard !self.cancelled else { throw CancellationError() }
      self.bearer = grant.bearer
      self.expiresAt = grant.expiresAt
      self.save()
      self.onRenew?(grant.bearer)
      self.schedule()
      return grant.bearer
    }
    renewal = running
    defer { renewal = nil }
    return try await running.value
  }

  /// One wakeup per token lifetime; the continuous clock fires promptly after sleep.
  /// A failed renewal retries after 5 s, doubling up to 5 minutes.
  private func schedule(attempt: Int = 0) {
    timer?.cancel()
    guard !cancelled else { return }
    let delay = attempt == 0 ? max(0, expiresAt.timeIntervalSinceNow - Self.skew) : min(300, 5 * pow(2, Double(attempt - 1)))
    timer = Task { [weak self] in
      try? await Task.sleep(for: .seconds(delay), tolerance: .seconds(5))
      guard !Task.isCancelled, let self else { return }
      Debug.trace("renewing T3 Connect token for \(self.environmentId)")
      do {
        _ = try await self.renew()
      } catch {
        guard !Task.isCancelled else { return }
        self.schedule(attempt: attempt + 1)
      }
    }
  }

  func cancel() {
    cancelled = true
    timer?.cancel()
    renewal?.cancel()
  }

  // MARK: Persistence: the token in the keychain with the other servers, the rest here.

  func save() {
    // Scripted runs never touch the keychain, as in `AppState.init`.
    guard Debug.environment["T3_PAIRING_URL"] == nil else { return }
    CredentialStore.save(server: server, bearer: bearer)
    var all = UserDefaults.standard.dictionary(forKey: Self.storeKey) ?? [:]
    all[server.httpBase.absoluteString] = ["environmentId": environmentId, "expiresAt": expiresAt.timeIntervalSince1970]
    UserDefaults.standard.set(all, forKey: Self.storeKey)
  }

  static func restore(server: ServerAddress, bearer: String) -> RelayLease? {
    guard let record = UserDefaults.standard.dictionary(forKey: storeKey)?[server.httpBase.absoluteString] as? [String: Any],
      let environmentId = record["environmentId"] as? String, let expiresAt = record["expiresAt"] as? Double
    else { return nil }
    return RelayLease(
      environmentId: environmentId, server: server, bearer: bearer, expiresAt: Date(timeIntervalSince1970: expiresAt))
  }

  static func forget(_ server: ServerAddress) {
    var all = UserDefaults.standard.dictionary(forKey: storeKey) ?? [:]
    all[server.httpBase.absoluteString] = nil
    UserDefaults.standard.set(all, forKey: storeKey)
  }

  static func forgetAll() { UserDefaults.standard.removeObject(forKey: storeKey) }
}

private final class AuthAnchor: NSObject, ASWebAuthenticationPresentationContextProviding {
  func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
    MainActor.assumeIsolated { NSApp.keyWindow ?? NSApp.windows.first { $0.isVisible } ?? ASPresentationAnchor() }
  }
}

// MARK: - Views

/// App menu → T3 Connect…, for adding environments once some are paired.
struct T3ConnectMenuItem: View {
  @Environment(\.openWindow) private var openWindow
  var body: some View {
    Button("T3 Connect…") { openWindow(id: T3ConnectWindow.id) }
  }
}

struct T3ConnectWindow: Scene {
  static let id = "t3-connect"
  let state: AppState
  var body: some Scene {
    Window("T3 Connect", id: Self.id) {
      ScrollView { T3ConnectView(state: state).padding(20) }.frame(width: 520, height: 420)
    }
    .windowResizability(.contentSize)
  }
}

/// Sign-in, then the account's environments with Add (CloudEnvironmentConnectRows).
struct T3ConnectView: View {
  let state: AppState
  @State private var connect = T3Connect.shared
  @State private var email = ""
  @State private var code = ""

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack {
        Text("T3 Connect").font(.title3.bold())
        Spacer()
        if let user = connect.user {
          Text(user.email.isEmpty ? user.name : user.email).font(Theme.Text.xs).foregroundStyle(Theme.mutedForeground)
          Button("Sign out") { Task { await connect.signOut(state: state) } }.controlSize(.small)
        }
      }
      switch connect.phase {
      case .signedOut: signIn
      case .restoring, .working:
        HStack(spacing: 8) {
          ProgressView().controlSize(.small)
          Text("Signing in…").foregroundStyle(Theme.mutedForeground)
          Button("Cancel") { connect.cancelSignIn() }.controlSize(.small)
        }
      case .emailCode, .secondFactor: codeEntry
      case .signedIn: environments
      }
      if let error = connect.error {
        Text(error).font(Theme.Text.xs).foregroundStyle(Theme.error).textSelection(.enabled).lineLimit(4)
      }
    }
    .task(id: connect.phase == .signedIn) {
      await connect.refresh()
      // `T3_CONNECT_AUTO=1` adds the first environment, for scripted checks.
      if Debug.environment["T3_CONNECT_AUTO"] != nil, let row = connect.rows.first, !connect.isConnected(row.environment, state: state) {
        await connect.connect(row.environment, state: state)
      }
    }
  }

  private var signIn: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text("Reach your environments from anywhere through T3 Connect tunnels.")
        .font(Theme.Text.sm).foregroundStyle(Theme.mutedForeground)
      HStack {
        ForEach(T3Connect.providers, id: \.strategy) { provider in
          Button(provider.name) { Task { await connect.signIn(strategy: provider.strategy) } }
        }
      }
      HStack {
        TextField("Email address", text: $email).textFieldStyle(.roundedBorder)
          .onSubmit { Task { await connect.signIn(email: email) } }
        Button("Email me a code") { Task { await connect.signIn(email: email) } }.disabled(!email.contains("@"))
      }
    }
  }

  private var codeEntry: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text(
        { if case .secondFactor = connect.phase { "Enter the code from your authenticator app, or a backup code." }
          else { "Enter the code we emailed to \(email)." } }()
      )
      .font(Theme.Text.sm).foregroundStyle(Theme.mutedForeground)
      HStack {
        TextField("Code", text: $code).textFieldStyle(.roundedBorder).frame(maxWidth: 160)
          .onSubmit { Task { await connect.submit(code: code); code = "" } }
        Button("Continue") { Task { await connect.submit(code: code); code = "" } }.disabled(code.isEmpty)
        Button("Cancel") { connect.cancelSignIn() }
      }
    }
  }

  private var environments: some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack {
        Text("Environments").font(Theme.Text.sm.weight(.medium))
        Spacer()
        if connect.loading { ProgressView().controlSize(.small) }
        Button { Task { await connect.refresh() } } label: { Image(systemName: "arrow.clockwise") }
          .buttonStyle(.borderless).help("Refresh").accessibilityLabel("Refresh")
      }
      if let listError = connect.listError {
        HStack {
          Text("Could not load T3 Connect environments").foregroundStyle(Theme.error)
          Button("Retry") { Task { await connect.refresh() } }.controlSize(.small)
        }
        Text(listError).font(Theme.Text.xxs).foregroundStyle(Theme.mutedForeground).lineLimit(2)
      } else if connect.rows.isEmpty, !connect.loading {
        Text("No environments yet. Run `npx t3` on a machine and turn on T3 Connect in Settings → Connections.")
          .font(Theme.Text.sm).foregroundStyle(Theme.mutedForeground)
      }
      ForEach(connect.rows) { row in
        HStack(spacing: 10) {
          Circle().fill(color(row.availability)).frame(width: 7, height: 7)
          VStack(alignment: .leading, spacing: 1) {
            Text(row.environment.label).font(Theme.Text.sm.weight(.medium))
            Text("T3 Connect · \(row.environment.server.httpBase.host ?? "") · \(statusLine(row.availability))")
              .font(Theme.Text.xxs).foregroundStyle(Theme.mutedForeground).lineLimit(1)
          }
          Spacer()
          if connect.isConnected(row.environment, state: state) {
            Text("Added").font(Theme.Text.xs).foregroundStyle(Theme.mutedForeground)
          } else if connect.connecting.contains(row.id) {
            Text("Adding…").font(Theme.Text.xs).foregroundStyle(Theme.mutedForeground)
          } else {
            Button("Add") { Task { await connect.connect(row.environment, state: state) } }
              .controlSize(.small).disabled(row.availability == .offline)
          }
        }
        .padding(.vertical, 4)
      }
    }
  }

  private func color(_ availability: T3Connect.Availability) -> Color {
    switch availability {
    case .checking: Theme.mutedForeground.opacity(0.5)
    case .online: Theme.success
    case .offline: Theme.mutedForeground
    case .error: Theme.warning
    }
  }

  private func statusLine(_ availability: T3Connect.Availability) -> String {
    switch availability {
    case .checking: "Checking relay status…"
    case .online: "Relay online"
    case .offline: "Relay offline"
    case .error: "Relay status unavailable"
    }
  }
}
