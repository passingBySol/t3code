import Foundation
import T3Core

/// T3 Connect client (packages/client-runtime/src/relay/managedRelay.ts and
/// authorization/service.ts). The relay never carries traffic: it hands out a
/// short-lived bootstrap credential for an environment's tunnel endpoint, and
/// the client exchanges that at the environment for a token bound to its key.
///
/// Every call needs a Clerk session JWT minted with the relay's JWT template
/// (`getToken({ template })` in the TS clients); `clerkToken` fetches a fresh one.
public final class Relay: @unchecked Sendable {
  public static let defaultURL = URL(string: "https://relay.t3.codes")!

  public struct Environment: Sendable, Hashable, Identifiable {
    public let environmentId: String
    public let label: String
    public let server: ServerAddress
    public var id: String { environmentId }
  }

  public enum Availability: Sendable, Equatable {
    case online
    case offline(String?)
  }

  /// An environment credential from `connect`: `"DPoP <token>"`, valid for an hour.
  public struct Grant: Sendable {
    public let server: ServerAddress
    public let bearer: String
    public let expiresAt: Date
  }

  public let url: URL
  public let key: DPoPKey
  private let clerkToken: @Sendable () async throws -> String
  private let lock = NSLock()
  private var cached: (token: String, expiresAt: Date)?
  private var inFlight: Task<String, Error>?

  /// Discovery asks for both so one token covers status and connect (discovery.ts).
  static let scope = "environment:connect environment:status"

  public init(url: URL = Relay.defaultURL, key: DPoPKey = .stored, clerkToken: @escaping @Sendable () async throws -> String) {
    self.url = url
    self.key = key
    self.clerkToken = clerkToken
  }

  /// `GET /v1/environments`, Clerk bearer.
  public func environments() async throws -> [Environment] {
    var request = URLRequest(url: url.appendingPathComponent("v1/environments"))
    request.setValue("Bearer \(try await clerkToken())", forHTTPHeaderField: "Authorization")
    request.timeoutInterval = 10
    return try await Self.send(request)["environments"]?.array?.compactMap { record in
      guard let id = record["environmentId"]?.string, let base = record["endpoint"]?["httpBaseUrl"]?.string,
        let url = URL(string: base)
      else { return nil }
      return Environment(environmentId: id, label: record["label"]?.string ?? id, server: ServerAddress(httpBase: url))
    } ?? []
  }

  /// `POST /v1/environments/:id/status`.
  public func status(environmentId: String) async throws -> Availability {
    let result = try await dpopRequest(path: "v1/environments/\(environmentId)/status", body: nil)
    if result["status"]?.string == "online" { return .online }
    return .offline(result["offlineReason"]?.string ?? result["error"]?.string)
  }

  /// Relay credential → environment bootstrap credential → environment DPoP token.
  public func connect(environmentId: String) async throws -> Grant {
    let connected = try await dpopRequest(
      path: "v1/environments/\(environmentId)/connect",
      body: ["clientProofKeyThumbprint": .string(key.thumbprint)])
    guard connected["environmentId"]?.string == environmentId,
      let base = connected["endpoint"]?["httpBaseUrl"]?.string, let url = URL(string: base),
      let credential = connected["credential"]?.string
    else { throw RpcError.failure(connected) }
    let server = ServerAddress(httpBase: url)
    // The tunnel must belong to the environment the relay named.
    var descriptor = URLRequest(url: url.appendingPathComponent(".well-known/t3/environment"))
    descriptor.timeoutInterval = 15
    let actual = try await Self.send(descriptor)["environmentId"]?.string
    guard actual == environmentId else {
      throw RpcError.closed("the endpoint belongs to environment \(actual ?? "unknown"), not \(environmentId)")
    }
    let (bearer, expiresAt) = try await Auth.exchangeWithExpiry(server: server, credential: credential, dpop: key)
    return Grant(server: server, bearer: bearer, expiresAt: expiresAt)
  }

  public func reset() {
    lock.withLock {
      cached = nil
      inFlight = nil
    }
  }

  /// A relay call with a cached DPoP token; a rejected one is replaced once
  /// (`runDpopRequest`).
  private func dpopRequest(path: String, body: JSON?, retry: Bool = true) async throws -> JSON {
    let token = try await accessToken()
    let target = url.appendingPathComponent(path)
    var request = URLRequest(url: target)
    request.httpMethod = "POST"
    request.timeoutInterval = 20
    request.setValue("DPoP \(token)", forHTTPHeaderField: "Authorization")
    request.setValue(key.proof(method: "POST", url: target, accessToken: token), forHTTPHeaderField: "DPoP")
    if let body {
      request.setValue("application/json", forHTTPHeaderField: "Content-Type")
      request.httpBody = body.data()
    }
    do {
      return try await Self.send(request)
    } catch RpcError.http(401, let text) where retry && text.contains("invalid_bearer") {
      lock.withLock { if cached?.token == token { cached = nil } }
      return try await dpopRequest(path: path, body: body, retry: false)
    }
  }

  /// Reused while it has more than 5 s left (managedRelay.ts); the relay issues 30-minute tokens.
  /// Concurrent callers share one fetch.
  func accessToken() async throws -> String {
    let (token, pending) = lock.withLock { () -> (String?, Task<String, Error>?) in
      if let cached, cached.expiresAt > Date().addingTimeInterval(5) { return (cached.token, nil) }
      if inFlight == nil { inFlight = Task { try await self.issueToken() } }
      return (nil, inFlight)
    }
    if let token { return token }
    let fetch = pending!
    defer { lock.withLock { if inFlight == fetch { inFlight = nil } } }
    return try await fetch.value
  }

  private func issueToken() async throws -> String {
    let endpoint = url.appendingPathComponent("v1/client/dpop-token")
    var request = URLRequest(url: endpoint)
    request.httpMethod = "POST"
    request.timeoutInterval = 20
    request.setValue(key.proof(method: "POST", url: endpoint), forHTTPHeaderField: "DPoP")
    request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
    var origin = URLComponents(url: url, resolvingAgainstBaseURL: false)!
    origin.path = ""
    let fields = [
      ("grant_type", "urn:ietf:params:oauth:grant-type:token-exchange"),
      ("subject_token", try await clerkToken()),
      ("subject_token_type", "urn:ietf:params:oauth:token-type:jwt"),
      ("requested_token_type", "urn:ietf:params:oauth:token-type:access_token"),
      // Must equal the relay issuer, which the TS clients send as the bare origin.
      ("resource", origin.string!),
      ("scope", Self.scope),
      ("client_id", "t3-web"),
    ]
    var body = URLComponents()
    body.queryItems = fields.map { URLQueryItem(name: $0.0, value: $0.1) }
    request.httpBody = Data(body.percentEncodedQuery!.replacingOccurrences(of: "+", with: "%2B").utf8)
    let issued = try await Self.send(request)
    guard let token = issued["access_token"]?.string else { throw RpcError.closed("relay issued no token") }
    // A narrower grant than requested would fail one of the calls later.
    let granted = Set((issued["scope"]?.string ?? Self.scope).split(separator: " "))
    guard granted == Set(Self.scope.split(separator: " ")) else {
      throw RpcError.closed("relay granted “\(issued["scope"]?.string ?? "")”, not “\(Self.scope)”")
    }
    let expiresAt = Date().addingTimeInterval(issued["expires_in"]?.number ?? 1800)
    lock.withLock { cached = (token, expiresAt) }
    return token
  }

  static func send(_ request: URLRequest) async throws -> JSON {
    let (data, response) = try await URLSession.shared.data(for: request)
    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
    guard status == 200 else { throw RpcError.http(status, String(decoding: data, as: UTF8.self)) }
    return try JSON.parse(data)
  }
}
