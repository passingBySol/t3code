import Foundation
import Network

/// Makes a remote environment's `localhost:<port>` reachable on this Mac, like
/// the desktop's PortForwarder.ts: a listener on `127.0.0.1:<remotePort>` (any
/// free port if taken), and per accepted connection one WebSocket to the
/// environment's `/api/preview-tunnel?port=N` carrying the raw bytes both ways.
public final class PortForwarder: @unchecked Sendable {
  public let remotePort: Int
  public private(set) var localPort = 0
  private let listener: NWListener
  private let tunnelURL: @Sendable () async throws -> URL
  private let queue = DispatchQueue(label: "t3.port-forward")

  /// `tunnelURL` returns a fresh `ws(s)://…/api/preview-tunnel?port=N&wsTicket=…`.
  public static func start(remotePort: Int, tunnelURL: @escaping @Sendable () async throws -> URL) async throws -> PortForwarder {
    do {
      return try await PortForwarder(remotePort: remotePort, localPort: remotePort, tunnelURL: tunnelURL).ready()
    } catch {
      return try await PortForwarder(remotePort: remotePort, localPort: 0, tunnelURL: tunnelURL).ready()
    }
  }

  private init(remotePort: Int, localPort: Int, tunnelURL: @escaping @Sendable () async throws -> URL) throws {
    self.remotePort = remotePort
    self.tunnelURL = tunnelURL
    let parameters = NWParameters.tcp
    parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: UInt16(localPort)) ?? .any)
    parameters.allowLocalEndpointReuse = false
    listener = try NWListener(using: parameters)
  }

  private func ready() async throws -> PortForwarder {
    listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
      let resumed = Resumed()
      listener.stateUpdateHandler = { [weak self] state in
        switch state {
        case .ready:
          self?.localPort = Int(self?.listener.port?.rawValue ?? 0)
          if resumed.claim() { continuation.resume() }
        case .failed(let error), .waiting(let error):
          self?.listener.cancel()
          if resumed.claim() { continuation.resume(throwing: error) }
        default: break
        }
      }
      listener.start(queue: queue)
    }
    return self
  }

  public func stop() { listener.cancel() }

  private func accept(_ local: NWConnection) {
    local.start(queue: queue)
    Task {
      guard let url = try? await tunnelURL() else { return local.cancel() }
      let remote = URLSession.shared.webSocketTask(with: url)
      remote.maximumMessageSize = 16 * 1024 * 1024
      remote.resume()
      pumpLocal(local, remote)
      pumpRemote(remote, local)
    }
  }

  private func pumpLocal(_ local: NWConnection, _ remote: URLSessionWebSocketTask) {
    local.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { data, _, complete, error in
      let finished = complete || error != nil
      guard let data, !data.isEmpty else {
        if finished {
          remote.cancel(with: .normalClosure, reason: nil)
          local.cancel()
        } else {
          self.pumpLocal(local, remote)
        }
        return
      }
      remote.send(.data(data)) { sendError in
        if sendError != nil { local.cancel() }
        if sendError != nil || finished {
          remote.cancel(with: .normalClosure, reason: nil)
        } else {
          self.pumpLocal(local, remote)
        }
      }
    }
  }

  private func pumpRemote(_ remote: URLSessionWebSocketTask, _ local: NWConnection) {
    remote.receive { result in
      switch result {
      case .success(let message):
        let data: Data
        switch message {
        case .data(let bytes): data = bytes
        case .string(let text): data = Data(text.utf8)
        @unknown default: data = Data()
        }
        local.send(content: data, completion: .contentProcessed { error in
          if error != nil { remote.cancel(with: .goingAway, reason: nil) } else { self.pumpRemote(remote, local) }
        })
      case .failure:
        // The tunnel closed: finish the local side once queued bytes are out.
        local.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in local.cancel() })
      }
    }
  }
}

private final class Resumed: @unchecked Sendable {
  private let lock = NSLock()
  private var done = false
  func claim() -> Bool { lock.withLock { defer { done = true }; return !done } }
}

/// Loopback URLs a remote environment's tab must reach through a forward
/// (`loopbackUrlPort` in apps/web/src/browser/portForwards.ts).
public enum Loopback {
  public static func port(of text: String) -> Int? {
    guard let url = URL(string: text), let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
      let host = url.host()?.lowercased(), isLoopback(host)
    else { return nil }
    return url.port ?? (scheme == "https" ? 443 : 80)
  }

  public static func isLoopback(_ host: String) -> Bool {
    ["localhost", "127.0.0.1", "0.0.0.0", "::1", "[::1]"].contains(host)
  }

  /// The same URL on this Mac's forwarded port.
  public static func rewrite(_ text: String, localPort: Int) -> String {
    guard var components = URLComponents(string: text) else { return text }
    if components.host != "127.0.0.1" { components.host = "localhost" }
    components.port = localPort
    return components.string ?? text
  }
}
