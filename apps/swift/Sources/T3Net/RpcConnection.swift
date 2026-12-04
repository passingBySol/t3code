import Foundation
import T3Core

public enum RpcError: Error, CustomStringConvertible {
  case failure(JSON)
  case closed(String)
  case http(Int, String)

  public var description: String {
    switch self {
    case .failure(let cause): "RPC failed: \(cause.serialized().prefix(300))"
    case .closed(let reason): "Connection closed: \(reason)"
    case .http(let status, let body): "HTTP \(status): \(body.prefix(300))"
    }
  }
}

/// Effect RPC over one WebSocket with JSON serialization
/// (.repos/effect-smol/packages/effect/src/rpc/RpcMessage.ts).
///
/// The server waits for an Ack after every Chunk, so a stream only advances
/// after its consumer acknowledged the previous chunk.
public final class RpcConnection: @unchecked Sendable {
  private enum Route {
    case stream(AsyncThrowingStream<[JSON], Error>.Continuation)
    case call(CheckedContinuation<JSON, Error>)
  }

  private let task: URLSessionWebSocketTask
  private let lock = NSLock()
  private var routes: [String: Route] = [:]
  private var nextId = 1
  private var lastFrame = ContinuousClock.now
  private var closedReason: String?
  private var pinger: Task<Void, Never>?

  public let server: ServerAddress
  private var currentBearer: String
  private var bearer: String { lock.withLock { currentBearer } }
  private let dpop: DPoPKey?

  /// `bearer` is a bearer token, or `"DPoP <token>"` from a proof-bound
  /// exchange (`Auth.exchange(dpop:)`), which signs every request with `dpop`.
  public init(server: ServerAddress, bearer: String, session: URLSession = .shared, dpop: DPoPKey? = nil) {
    self.server = server
    self.currentBearer = bearer
    let dpop = bearer.hasPrefix("DPoP ") ? dpop ?? .stored : nil
    self.dpop = dpop
    var request = URLRequest(url: server.socketURL)
    RpcConnection.authorize(&request, bearer: bearer, dpop: dpop)
    task = session.webSocketTask(with: request)
    task.maximumMessageSize = 256 * 1024 * 1024
  }

  /// A renewed token for HTTP calls; the open socket stays authorized by the
  /// server for as long as it is connected.
  public func updateCredential(_ bearer: String) { lock.withLock { currentBearer = bearer } }

  public func start() {
    task.resume()
    receive()
    // Pings every 5s; 15s without any frame means the host is gone
    // (packages/client-runtime/src/rpc/protocol.ts).
    pinger = Task { [weak self] in
      while !Task.isCancelled {
        try? await Task.sleep(for: .seconds(5))
        guard let self else { return }
        let silent = self.lock.withLock { ContinuousClock.now - self.lastFrame }
        if silent > .seconds(15) {
          self.close(reason: "stopped responding for 15s")
          return
        }
        self.send(["_tag": "Ping"])
      }
    }
  }

  public func close(reason: String = "closed by client") {
    pinger?.cancel()
    task.cancel(with: .normalClosure, reason: nil)
    fail(reason: reason)
  }

  /// A streaming RPC. Each element is one Chunk's values.
  public func stream(_ tag: String, payload: JSON) -> AsyncThrowingStream<[JSON], Error> {
    AsyncThrowingStream(bufferingPolicy: .unbounded) { continuation in
      let id = register(.stream(continuation))
      continuation.onTermination = { [weak self] reason in
        guard case .cancelled = reason, let self else { return }
        if self.lock.withLock({ self.routes.removeValue(forKey: id) }) != nil {
          self.send(["_tag": "Interrupt", "requestId": .string(id), "interruptors": []])
        }
      }
      send(request(id: id, tag: tag, payload: payload))
    }
  }

  /// Authenticated GET against the environment's HTTP API (same credential).
  public func get(_ path: String, query: [String: String] = [:]) async throws -> JSON {
    var components = URLComponents(url: server.httpBase, resolvingAgainstBaseURL: false)!
    components.path = path
    components.queryItems = query.isEmpty ? nil : query.map { URLQueryItem(name: $0.key, value: $0.value) }
    var request = URLRequest(url: components.url!)
    RpcConnection.authorize(&request, bearer: bearer, dpop: dpop)
    request.setValue("2", forHTTPHeaderField: "x-t3-orchestration-protocol")
    let (data, response) = try await URLSession.shared.data(for: request)
    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
    guard status == 200 else { throw RpcError.http(status, String(decoding: data, as: UTF8.self)) }
    return try JSON.parse(data)
  }

  /// Authenticated JSON POST against the environment's HTTP API.
  public func post(_ path: String, body: JSON) async throws -> JSON {
    var components = URLComponents(url: server.httpBase, resolvingAgainstBaseURL: false)!
    components.path = path
    var request = URLRequest(url: components.url!)
    request.httpMethod = "POST"
    RpcConnection.authorize(&request, bearer: bearer, dpop: dpop)
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.httpBody = body.data()
    let (data, response) = try await URLSession.shared.data(for: request)
    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
    guard (200..<300).contains(status) else { throw RpcError.http(status, String(decoding: data, as: UTF8.self)) }
    return data.isEmpty ? .null : try JSON.parse(data)
  }

  /// A server-relative URL (signed asset and upload URLs) on this environment.
  public func resolve(_ relativeUrl: String) -> URL? {
    URL(string: relativeUrl, relativeTo: server.httpBase)?.absoluteURL
  }

  /// POSTs bytes to a signed upload URL (attachmentUploadQueue.ts `uploadBytes`).
  public func upload(_ data: Data, to url: URL, contentType: String) async throws {
    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.setValue(contentType, forHTTPHeaderField: "Content-Type")
    RpcConnection.authorize(&request, bearer: bearer, dpop: dpop)
    let (body, response) = try await URLSession.shared.upload(for: request, from: data)
    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
    guard (200..<300).contains(status) else { throw RpcError.http(status, String(decoding: body, as: UTF8.self)) }
  }

  /// DPoP proofs are single-use and bound to method and URL, so each request gets its own.
  private static func authorize(_ request: inout URLRequest, bearer: String, dpop: DPoPKey?) {
    guard let dpop else {
      request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
      return
    }
    let token = String(bearer.dropFirst("DPoP ".count))
    request.setValue("DPoP \(token)", forHTTPHeaderField: "Authorization")
    let proof = dpop.proof(method: request.httpMethod ?? "GET", url: request.url!, accessToken: token)
    request.setValue(proof, forHTTPHeaderField: "DPoP")
  }

  public func call(_ tag: String, payload: JSON) async throws -> JSON {
    try await withCheckedThrowingContinuation { continuation in
      let id = register(.call(continuation))
      send(request(id: id, tag: tag, payload: payload))
    }
  }

  private func request(id: String, tag: String, payload: JSON) -> JSON {
    ["_tag": "Request", "id": .string(id), "tag": .string(tag), "payload": payload, "headers": []]
  }

  private func register(_ route: Route) -> String {
    lock.withLock {
      let id = String(nextId)
      nextId += 1
      if let reason = closedReason {
        DispatchQueue.global().async { Self.finish(route, error: RpcError.closed(reason)) }
      } else {
        routes[id] = route
      }
      return id
    }
  }

  private func send(_ message: JSON) {
    task.send(.string(message.serialized())) { [weak self] error in
      if let error { self?.fail(reason: error.localizedDescription) }
    }
  }

  private func receive() {
    task.receive { [weak self] result in
      guard let self else { return }
      switch result {
      case .failure(let error):
        self.fail(reason: error.localizedDescription)
      case .success(let message):
        self.lock.withLock { self.lastFrame = .now }
        let data: Data
        switch message {
        case .string(let text): data = Data(text.utf8)
        case .data(let bytes): data = bytes
        @unknown default: data = Data()
        }
        if let frame = try? JSON.parse(data) {
          for item in frame.array ?? [frame] { self.handle(item) }
        }
        self.receive()
      }
    }
  }

  private func handle(_ frame: JSON) {
    guard let tag = frame["_tag"]?.string else { return }
    let requestId: String? =
      frame["requestId"]?.string ?? frame["requestId"]?.number.map { JSON.format($0) }
    switch tag {
    case "Chunk":
      guard let requestId else { return }
      let route = lock.withLock { routes[requestId] }
      if case .stream(let continuation) = route {
        continuation.yield(frame["values"]?.array ?? [])
      }
      send(["_tag": "Ack", "requestId": .string(requestId)])
    case "Exit":
      guard let requestId, let route = lock.withLock({ routes.removeValue(forKey: requestId) })
      else { return }
      let exit = frame["exit"] ?? .null
      if exit["_tag"]?.string == "Success" {
        Self.finish(route, value: exit["value"] ?? .null)
      } else {
        Self.finish(route, error: RpcError.failure(exit["cause"] ?? exit))
      }
    case "Defect":
      fail(reason: "server defect: \(frame["defect"]?.serialized().prefix(200) ?? "")")
    default:
      break  // Pong
    }
  }

  private func fail(reason: String) {
    let pending = lock.withLock { () -> [Route] in
      if closedReason == nil { closedReason = reason }
      defer { routes.removeAll() }
      return Array(routes.values)
    }
    for route in pending { Self.finish(route, error: RpcError.closed(reason)) }
  }

  private static func finish(_ route: Route, value: JSON = .null, error: Error? = nil) {
    switch route {
    case .stream(let continuation):
      continuation.finish(throwing: error)
    case .call(let continuation):
      if let error { continuation.resume(throwing: error) } else { continuation.resume(returning: value) }
    }
  }
}
