import CryptoKit
import Foundation
import Security
import T3Core

/// RFC 9449 proof-of-possession key, matching the TS signer
/// (apps/mobile/src/features/cloud/dpop.ts) and the verifier
/// (packages/shared/src/dpop.ts): ES256 over P-256, public JWK in the header.
public struct DPoPKey: Sendable {
  public let privateKey: P256.Signing.PrivateKey

  public init(privateKey: P256.Signing.PrivateKey = .init()) { self.privateKey = privateKey }

  /// One key per install, kept in the keychain next to the saved tokens:
  /// environment tokens minted through T3 Connect are bound to it.
  public static let stored: DPoPKey = {
    if Keychain.disabled { return DPoPKey() }
    let account = "dpop-key"
    var lookup = CredentialStore.query(account)
    lookup[kSecReturnData as String] = true
    var result: AnyObject?
    if SecItemCopyMatching(lookup as CFDictionary, &result) == errSecSuccess, let data = result as? Data,
      let key = try? P256.Signing.PrivateKey(rawRepresentation: data)
    {
      return DPoPKey(privateKey: key)
    }
    let key = DPoPKey()
    var item = CredentialStore.query(account)
    item[kSecValueData as String] = key.privateKey.rawRepresentation
    SecItemAdd(item as CFDictionary, nil)
    return key
  }()

  var coordinates: (x: String, y: String) {
    let raw = privateKey.publicKey.rawRepresentation
    return (base64URL(raw.prefix(32)), base64URL(raw.suffix(32)))
  }

  /// RFC 7638 thumbprint; members in lexicographic order.
  public var thumbprint: String {
    let (x, y) = coordinates
    return base64URL(Data(SHA256.hash(data: Data(#"{"crv":"P-256","kty":"EC","x":"\#(x)","y":"\#(y)"}"#.utf8))))
  }

  /// A one-time proof for `method url`; `accessToken` adds the `ath` binding.
  public func proof(method: String, url: URL, accessToken: String? = nil, now: Date = Date()) -> String {
    let (x, y) = coordinates
    let header: JSON = ["typ": "dpop+jwt", "alg": "ES256", "jwk": ["kty": "EC", "crv": "P-256", "x": .string(x), "y": .string(y)]]
    var claims: [String: JSON] = [
      "htm": .string(method.uppercased()),
      "htu": .string(DPoPKey.htu(url)),
      "jti": .string(UUID().uuidString.lowercased()),
      "iat": .number(now.timeIntervalSince1970.rounded(.down)),
    ]
    if let accessToken { claims["ath"] = .string(base64URL(Data(SHA256.hash(data: Data(accessToken.utf8))))) }
    let input = base64URL(header.data()) + "." + base64URL(JSON.object(claims).data())
    let signature = try! privateKey.signature(for: Data(input.utf8)).rawRepresentation
    return input + "." + base64URL(signature)
  }

  /// `normalizeDpopHtu`: the WHATWG serialization without query or fragment.
  /// WebSocket upgrades are signed as the HTTP request the server sees.
  static func htu(_ url: URL) -> String {
    var components = URLComponents(url: url, resolvingAgainstBaseURL: false)!
    components.scheme = switch components.scheme?.lowercased() {
    case "wss": "https"
    case "ws": "http"
    case let scheme: scheme
    }
    components.host = components.host?.lowercased()
    if components.port == (components.scheme == "https" ? 443 : 80) { components.port = nil }
    if components.path.isEmpty { components.path = "/" }
    components.query = nil
    components.fragment = nil
    return components.string!
  }
}

func base64URL(_ data: Data) -> String {
  data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
    .replacingOccurrences(of: "=", with: "")
}
