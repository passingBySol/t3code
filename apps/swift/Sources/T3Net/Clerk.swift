import Foundation
import Security
import T3Core

/// T3 Connect sign-in through Clerk's Native API, the mode `@clerk/electron`
/// runs the desktop app in: every Frontend API call carries `_is_native=1`
/// and the client JWT as a bearer, and Clerk rotates that JWT through the
/// response's `Authorization` header. No cookies, no hosted page.
///
/// OAuth returns to `t3code://app/`, which the T3 instance already allows
/// for the Electron app (docs/operations/connect-setup.md).
public final class Clerk: @unchecked Sendable {
  /// `T3CODE_CLERK_PUBLISHABLE_KEY` (`.env.example`); its payload names the Frontend API host.
  public static let publishableKey = "pk_live_Y2xlcmsudDMuY29kZXMk"
  /// `T3CODE_CLERK_JWT_TEMPLATE`: the relay only accepts this audience.
  public static let relayTemplate = "t3-relay"
  public static let redirectURL = "t3code://app/"
  static let apiVersion = "2026-05-12"
  static let clientAccount = "clerk-client"

  public let frontendAPI: URL
  private let lock = NSLock()
  private var clientToken: String?

  public init(publishableKey: String = Clerk.publishableKey) {
    frontendAPI = Clerk.frontendAPI(publishableKey) ?? URL(string: "https://clerk.t3.codes")!
    clientToken = Keychain.read(Clerk.clientAccount)
  }

  /// `clerkFrontendApiUrlFromPublishableKey`: base64 after `pk_live_` / `pk_test_`, ending in `$`.
  public static func frontendAPI(_ key: String) -> URL? {
    guard let encoded = key.split(separator: "_").last else { return nil }
    var base64 = String(encoded)
    base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
    guard let data = Data(base64Encoded: base64), let host = String(data: data, encoding: .utf8), host.hasSuffix("$")
    else { return nil }
    return URL(string: "https://\(host.dropLast())")
  }

  public var hasClient: Bool { lock.withLock { clientToken != nil } }

  // MARK: Session

  public struct User: Sendable, Equatable {
    public let sessionId: String
    public let userId: String
    public let name: String
    public let email: String

    public init(sessionId: String, userId: String, name: String, email: String) {
      self.sessionId = sessionId
      self.userId = userId
      self.name = name
      self.email = email
    }
  }

  /// The signed-in user, or nil. Fails only when Clerk is unreachable.
  public func currentUser() async throws -> User? {
    guard hasClient else { return nil }
    let client = try await send("GET", "v1/client")["response"] ?? .null
    return Self.activeUser(client)
  }

  static func activeUser(_ client: JSON) -> User? {
    let sessionId = client["last_active_session_id"]?.string
    guard let session = client["sessions"]?.array?.first(where: { $0["id"]?.string == sessionId }),
      session["status"]?.string == "active", let sessionId, let user = session["user"]
    else { return nil }
    let primary = user["primary_email_address_id"]?.string
    let emails = user["email_addresses"]?.array ?? []
    let email = (emails.first { $0["id"]?.string == primary } ?? emails.first)?["email_address"]?.string ?? ""
    let name = [user["first_name"]?.string, user["last_name"]?.string].compactMap { $0 }.joined(separator: " ")
    return User(sessionId: sessionId, userId: user["id"]?.string ?? "", name: name, email: email)
  }

  /// `session.getToken({ template, skipCache: true })`: a fresh JWT per relay call.
  public func token(sessionId: String, template: String = Clerk.relayTemplate) async throws -> String {
    let result = try await send("POST", "v1/client/sessions/\(sessionId)/tokens/\(template)")
    guard let jwt = result["jwt"]?.string else { throw ClerkError.unexpected("no token in the response") }
    return jwt
  }

  /// `client.removeSessions()`, then forget the client.
  public func signOut() async {
    _ = try? await send("DELETE", "v1/client/sessions")
    lock.withLock { clientToken = nil }
    Keychain.delete(Clerk.clientAccount)
  }

  // MARK: Sign-in

  /// Where a sign-in attempt stands after each step.
  public enum Step: Sendable, Equatable {
    case complete(sessionId: String)
    case needsEmailCode(signInId: String)
    case needsSecondFactor(signInId: String, strategies: [String])
  }

  /// `signIn.create({ strategy, redirectUrl, actionCompleteRedirectUrl })`: the
  /// provider page to open, and the attempt to resume after the redirect.
  public func startOAuth(strategy: String) async throws -> (signInId: String, url: URL) {
    let result = try await send(
      "POST", "v1/client/sign_ins",
      form: ["strategy": strategy, "redirect_url": Self.redirectURL, "action_complete_redirect_url": Self.redirectURL])
    let signIn = result["response"] ?? .null
    guard let id = signIn["id"]?.string,
      let text = signIn["first_factor_verification"]?["external_verification_redirect_url"]?.string,
      let url = URL(string: text)
    else { throw ClerkError.unexpected("Clerk did not return a sign-in page") }
    return (id, url)
  }

  /// The OAuth transport's callback handling (clerk-js `nB`): reload with the
  /// rotating nonce, then sign up instead when the account does not exist yet.
  public func finishOAuth(signInId: String, callback: URL) async throws -> Step {
    let query = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems ?? []
    if query.first(where: { $0.name == "__clerk_status" })?.value == "failed" {
      let code = query.first { $0.name == "__clerk_error_code" }?.value ?? "oauth_callback_failed"
      throw ClerkError.rejected(code == "oauth_access_denied" ? "You did not grant access to your account." : code)
    }
    var search: [String: String] = [:]
    if let nonce = query.first(where: { $0.name == "rotating_token_nonce" })?.value { search["rotating_token_nonce"] = nonce }
    let signIn = try await send("GET", "v1/client/sign_ins/\(signInId)", search: search)["response"] ?? .null
    if signIn["first_factor_verification"]?["status"]?.string == "transferable" {
      let signUp = try await send("POST", "v1/client/sign_ups", form: ["transfer": "true"])["response"] ?? .null
      guard signUp["status"]?.string == "complete", let session = signUp["created_session_id"]?.string else {
        throw ClerkError.rejected("Finish creating your T3 Connect account at app.t3.codes, then sign in here.")
      }
      return .complete(sessionId: session)
    }
    return try Self.step(signIn)
  }

  /// Email sign-in: identify, then have Clerk send a one-time code.
  public func startEmail(_ email: String) async throws -> Step {
    let signIn = try await send("POST", "v1/client/sign_ins", form: ["identifier": email])["response"] ?? .null
    guard let id = signIn["id"]?.string else { throw ClerkError.unexpected("Clerk did not start a sign-in") }
    let factor = signIn["supported_first_factors"]?.array?.first { $0["strategy"]?.string == "email_code" }
    guard let emailId = factor?["email_address_id"]?.string else {
      throw ClerkError.rejected("This account cannot sign in with an email code. Use its provider instead.")
    }
    _ = try await send(
      "POST", "v1/client/sign_ins/\(id)/prepare_first_factor",
      form: ["strategy": "email_code", "email_address_id": emailId])
    return .needsEmailCode(signInId: id)
  }

  public func attemptEmailCode(signInId: String, code: String) async throws -> Step {
    let signIn = try await send(
      "POST", "v1/client/sign_ins/\(signInId)/attempt_first_factor", form: ["strategy": "email_code", "code": code])
    return try Self.step(signIn["response"] ?? .null)
  }

  /// `totp` or `backup_code`.
  public func attemptSecondFactor(signInId: String, strategy: String, code: String) async throws -> Step {
    let signIn = try await send(
      "POST", "v1/client/sign_ins/\(signInId)/attempt_second_factor", form: ["strategy": strategy, "code": code])
    return try Self.step(signIn["response"] ?? .null)
  }

  static func step(_ signIn: JSON) throws -> Step {
    let id = signIn["id"]?.string ?? ""
    switch signIn["status"]?.string {
    case "complete":
      guard let session = signIn["created_session_id"]?.string else { throw ClerkError.unexpected("no session") }
      return .complete(sessionId: session)
    case "needs_second_factor":
      let strategies = signIn["supported_second_factors"]?.array?.compactMap { $0["strategy"]?.string } ?? ["totp"]
      return .needsSecondFactor(signInId: id, strategies: strategies)
    case "needs_first_factor":
      return .needsEmailCode(signInId: id)
    case let status:
      throw ClerkError.rejected("Sign-in stopped at “\(status ?? "unknown")”. Finish it at app.t3.codes.")
    }
  }

  // MARK: Transport

  @discardableResult
  func send(_ method: String, _ path: String, form: [String: String]? = nil, search: [String: String] = [:]) async throws -> JSON {
    var components = URLComponents(url: frontendAPI.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
    components.queryItems =
      [URLQueryItem(name: "_is_native", value: "1"), URLQueryItem(name: "__clerk_api_version", value: Self.apiVersion)]
      + search.map { URLQueryItem(name: $0.key, value: $0.value) }
    var request = URLRequest(url: components.url!)
    request.httpMethod = method
    if let token = lock.withLock({ clientToken }) { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
    if let form {
      var body = URLComponents()
      body.queryItems = form.map { URLQueryItem(name: $0.key, value: $0.value) }
      request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
      request.httpBody = Data(body.percentEncodedQuery!.replacingOccurrences(of: "+", with: "%2B").utf8)
    }
    let (data, response) = try await URLSession.shared.data(for: request)
    let http = response as? HTTPURLResponse
    if let rotated = http?.value(forHTTPHeaderField: "Authorization"), !rotated.isEmpty {
      let token = rotated.hasPrefix("Bearer ") ? String(rotated.dropFirst(7)) : rotated
      lock.withLock { clientToken = token }
      Keychain.write(Clerk.clientAccount, token)
    }
    let json = (try? JSON.parse(data)) ?? .null
    guard let status = http?.statusCode, (200..<300).contains(status) else {
      let first = json["errors"]?.array?.first
      let message = first?["long_message"]?.string ?? first?["message"]?.string
      if http?.statusCode == 401 {
        // The client was signed out elsewhere or expired.
        lock.withLock { clientToken = nil }
        Keychain.delete(Clerk.clientAccount)
      }
      throw ClerkError.rejected(message ?? "Clerk returned HTTP \(http?.statusCode ?? 0)")
    }
    return json
  }
}

public enum ClerkError: Error, CustomStringConvertible {
  case rejected(String)
  case unexpected(String)

  public var description: String {
    switch self {
    case .rejected(let message), .unexpected(let message): message
    }
  }
}

/// Small login-keychain items next to the saved server credentials.
enum Keychain {
  /// Scripted runs (`T3_PAIRING_URL`) keep everything in memory: each rebuild
  /// changes the binary's signature, and the keychain would prompt for access.
  static let disabled = ProcessInfo.processInfo.environment["T3_PAIRING_URL"] != nil

  static func read(_ account: String) -> String? {
    guard !disabled else { return nil }
    var lookup = CredentialStore.query(account)
    lookup[kSecReturnData as String] = true
    var result: AnyObject?
    guard SecItemCopyMatching(lookup as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
    return String(decoding: data, as: UTF8.self)
  }

  static func write(_ account: String, _ value: String) {
    guard !disabled else { return }
    SecItemDelete(CredentialStore.query(account) as CFDictionary)
    var item = CredentialStore.query(account)
    item[kSecValueData as String] = Data(value.utf8)
    SecItemAdd(item as CFDictionary, nil)
  }

  static func delete(_ account: String) {
    guard !disabled else { return }
    SecItemDelete(CredentialStore.query(account) as CFDictionary)
  }
}
