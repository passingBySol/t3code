import Foundation
import Security
import T3Core

public struct ServerAddress: Sendable, Codable, Hashable {
  public var httpBase: URL

  public init(httpBase: URL) { self.httpBase = httpBase }

  /// `orchestrationProtocol=2` is mandatory; without it the upgrade gets 426.
  public var socketURL: URL {
    var components = URLComponents(url: httpBase, resolvingAgainstBaseURL: false)!
    components.scheme = components.scheme == "https" ? "wss" : "ws"
    components.path = "/ws"
    components.queryItems = [
      URLQueryItem(name: "orchestrationProtocol", value: "2"),
      URLQueryItem(name: "clientSurface", value: "desktop"),
      URLQueryItem(name: "clientOs", value: "macOS"),
    ]
    return components.url!
  }
}

public enum Auth {
  /// Splits `http://host:port/pair#token=XXXX` into the server origin and the
  /// one-time pairing credential. Hosted links
  /// (`https://app.t3.codes/pair?host=<environment>#token=XXXX`, how T3 Connect
  /// tunnels are shared) name the environment in `host`.
  public static func parsePairingURL(_ text: String) -> (ServerAddress, String)? {
    guard let url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
      var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
    else { return nil }
    let params = (URLComponents(string: "x:?\(url.fragment ?? "")")?.queryItems ?? []) + (components.queryItems ?? [])
    guard let token = params.first(where: { $0.name == "token" })?.value else { return nil }
    if let host = params.first(where: { $0.name == "host" })?.value, let hostURL = URL(string: host) {
      return (ServerAddress(httpBase: hostURL), token)
    }
    components.path = ""
    components.fragment = nil
    components.query = nil
    return (ServerAddress(httpBase: components.url!), token)
  }

  /// RFC 8693 token exchange: pairing credential → 30-day bearer token.
  /// With `dpop`, the server binds a 1-hour token to that key instead; it is
  /// returned (and stored) as `"DPoP <token>"` so `RpcConnection` signs requests.
  public static func exchange(server: ServerAddress, credential: String, dpop: DPoPKey? = nil) async throws -> String {
    try await exchangeWithExpiry(server: server, credential: credential, dpop: dpop).bearer
  }

  /// `exchange`, plus when the token lapses (`expires_in`).
  public static func exchangeWithExpiry(
    server: ServerAddress, credential: String, dpop: DPoPKey? = nil
  ) async throws -> (bearer: String, expiresAt: Date) {
    var request = URLRequest(url: server.httpBase.appendingPathComponent("oauth/token"))
    request.httpMethod = "POST"
    if let dpop { request.setValue(dpop.proof(method: "POST", url: request.url!), forHTTPHeaderField: "DPoP") }
    request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
    let fields = [
      ("grant_type", "urn:ietf:params:oauth:grant-type:token-exchange"),
      ("subject_token", credential),
      ("subject_token_type", "urn:t3:params:oauth:token-type:environment-bootstrap"),
      ("requested_token_type", "urn:ietf:params:oauth:token-type:access_token"),
      ("client_label", Host.current().localizedName ?? "Mac"),
      ("client_device_type", "desktop"),
      ("client_os", "macOS"),
    ]
    var body = URLComponents()
    body.queryItems = fields.map { URLQueryItem(name: $0.0, value: $0.1) }
    request.httpBody = Data(body.percentEncodedQuery!.replacingOccurrences(of: "+", with: "%2B").utf8)
    let (data, response) = try await URLSession.shared.data(for: request)
    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
    let issued = status == 200 ? try JSON.parse(data) : .null
    guard let token = issued["access_token"]?.string else {
      throw RpcError.http(status, String(decoding: data, as: UTF8.self))
    }
    let expiresAt = Date().addingTimeInterval(issued["expires_in"]?.number ?? 30 * 86_400)
    return (dpop == nil ? token : "DPoP \(token)", expiresAt)
  }
}

/// Saved servers and their bearer tokens, one login-keychain item each.
public enum CredentialStore {
  static let service = "codes.t3.swift"
  static let listKey = "servers"

  static func query(_ account: String) -> [String: Any] {
    [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: account,
    ]
  }

  static var accounts: [String] {
    var list = UserDefaults.standard.stringArray(forKey: listKey) ?? []
    // Single-server versions stored one account under "server".
    if let legacy = UserDefaults.standard.string(forKey: "server"), !list.contains(legacy) {
      list.append(legacy)
      UserDefaults.standard.set(list, forKey: listKey)
      UserDefaults.standard.removeObject(forKey: "server")
    }
    return list
  }

  public static func save(server: ServerAddress, bearer: String) {
    let account = server.httpBase.absoluteString
    SecItemDelete(query(account) as CFDictionary)
    var item = query(account)
    item[kSecValueData as String] = Data(bearer.utf8)
    SecItemAdd(item as CFDictionary, nil)
    var list = accounts
    if !list.contains(account) { list.append(account) }
    UserDefaults.standard.set(list, forKey: listKey)
  }

  public static func loadAll() -> [(ServerAddress, String)] {
    accounts.compactMap { account in
      guard let url = URL(string: account) else { return nil }
      var lookup = query(account)
      lookup[kSecReturnData as String] = true
      var result: AnyObject?
      guard SecItemCopyMatching(lookup as CFDictionary, &result) == errSecSuccess, let data = result as? Data
      else { return nil }
      return (ServerAddress(httpBase: url), String(decoding: data, as: UTF8.self))
    }
  }

  public static func remove(server: ServerAddress) {
    let account = server.httpBase.absoluteString
    SecItemDelete(query(account) as CFDictionary)
    UserDefaults.standard.set(accounts.filter { $0 != account }, forKey: listKey)
  }
}
