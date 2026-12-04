import AppKit
import CryptoKit
import Observation
import Synchronization
import T3Core
import T3Net

/// SSH environments (packages/ssh/src/tunnel.ts, apps/desktop/src/ssh): start
/// or reuse a T3 server on a host over `ssh`, forward it to a loopback port,
/// and pair through that port. The remote scripts are the desktop's own
/// (`SshScripts.swift`, generated). Tunnels live as long as the app.
struct SshTarget: Codable, Hashable {
  var alias: String
  var hostname: String
  var username: String?
  var port: Int?

  /// `targetConnectionKey` in packages/ssh/src/command.ts.
  var connectionKey: String {
    [alias, hostname, username ?? "", port.map(String.init) ?? ""].joined(separator: "\u{0}")
  }

  var stateKey: String {
    SHA256.hash(data: Data(connectionKey.utf8)).map { String(format: "%02x", $0) }.joined().prefix(16).description
  }

  var hostSpec: String {
    let destination = alias.isEmpty ? hostname : alias
    return username.map { "\($0)@\(destination)" } ?? destination
  }
}

struct SshError: Error, CustomStringConvertible {
  let description: String
}

@MainActor @Observable
final class SshEnvironments {
  static let shared = SshEnvironments()

  private struct Saved: Codable {
    var target: SshTarget
    var localPort: Int
    var version: String
  }

  @ObservationIgnored private var tunnels: [Int: Process] = [:]
  @ObservationIgnored private var secrets: [String: String] = [:]
  /// Reconnect loops by local port; forgetting or quitting cancels them.
  @ObservationIgnored private var reconnects: [Int: Task<Void, Never>] = [:]
  /// Status per saved environment, by local port, for the Servers list.
  private(set) var status: [Int: String] = [:]

  func status(for base: URL) -> String? {
    guard let port = base.port, let message = status[port], isTunnel(base) else { return nil }
    return message
  }

  private var saved: [Saved] {
    get {
      (UserDefaults.standard.data(forKey: "ssh.environments")).flatMap { try? JSONDecoder().decode([Saved].self, from: $0) } ?? []
    }
    set { UserDefaults.standard.set(try? JSONEncoder().encode(newValue), forKey: "ssh.environments") }
  }

  /// Tunnelled servers sit on loopback but are not this Mac.
  func isTunnel(_ base: URL) -> Bool {
    ["127.0.0.1", "localhost"].contains(base.host ?? "") && saved.contains { $0.localPort == base.port }
  }

  func target(for base: URL) -> SshTarget? { saved.first { $0.localPort == base.port }?.target }

  /// Host aliases from ~/.ssh/config, without wildcard patterns.
  static func discoverHosts() -> [String] {
    let path = NSHomeDirectory() + "/.ssh/config"
    guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return [] }
    var hosts: [String] = []
    for line in text.split(whereSeparator: \.isNewline) {
      let words = line.trimmingCharacters(in: .whitespaces).split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "=" })
      guard words.first?.lowercased() == "host" else { continue }
      for word in words.dropFirst() where !word.contains("*") && !word.contains("?") && !word.hasPrefix("!") {
        if !hosts.contains(String(word)) { hosts.append(String(word)) }
      }
    }
    return hosts
  }

  // MARK: Connect

  /// Starts or reuses the remote server, forwards it, and returns a pairing link for it.
  func connect(alias: String, username: String?, port: Int?, version: String) async throws -> String {
    var target = try await resolve(alias)
    if let username, !username.isEmpty { target.username = username }
    if let port { target.port = port }
    let remotePort = try await launchRemote(target, version: version)
    let localPort = saved.first { $0.target == target }?.localPort ?? Self.freePort()
    reconnects.removeValue(forKey: localPort)?.cancel()
    try await startTunnel(target, localPort: localPort, remotePort: remotePort)
    let output = try await withAuth(target) { auth in
      try await self.ssh(target, remote: ["sh", "-s"], stdin: Self.pairingScript(target, version: version), timeout: 900, auth: auth)
    }
    guard let credential = Self.lastJSON(output)?["credential"]?.string, !credential.isEmpty else {
      throw SshError(description: "SSH pairing did not return a credential.")
    }
    var list = saved.filter { $0.target != target && $0.localPort != localPort }
    list.append(Saved(target: target, localPort: localPort, version: version))
    saved = list
    status[localPort] = nil
    return "http://127.0.0.1:\(localPort)/pair#token=\(credential)"
  }

  /// Brings saved tunnels back at launch; their servers reconnect on their own.
  func restoreAll() {
    for entry in saved where tunnels[entry.localPort] == nil {
      reconnect(entry.localPort, after: .zero)
    }
  }

  /// Retries the tunnel with backoff (up to 5 minutes apart) until it is up,
  /// the environment is forgotten, or the user cancels a password prompt.
  private func reconnect(_ localPort: Int, after firstDelay: Duration) {
    guard reconnects[localPort] == nil else { return }
    reconnects[localPort] = Task {
      // Whoever cancels a loop also removes it, possibly for a newer one.
      defer { if !Task.isCancelled { reconnects[localPort] = nil } }
      var delay = firstDelay
      var attempt = 0
      while true {
        try? await Task.sleep(for: delay)
        guard !Task.isCancelled, let entry = saved.first(where: { $0.localPort == localPort }) else { return }
        attempt += 1
        status[localPort] = attempt == 1 ? "Connecting over SSH…" : "Reconnecting over SSH (attempt \(attempt))…"
        do {
          let remotePort = try await launchRemote(entry.target, version: entry.version)
          guard !Task.isCancelled else { return }
          try await startTunnel(entry.target, localPort: localPort, remotePort: remotePort)
          status[localPort] = nil
          return
        } catch let error as SshError where error.description.hasPrefix("SSH authentication cancelled") {
          status[localPort] = error.description
          return
        } catch {
          guard !Task.isCancelled else { return }
          status[localPort] = "\(error)"
        }
        delay = .seconds(min(1 << min(attempt, 9), 300))
      }
    }
  }

  /// Closes the tunnel and stops a server this app started on the host.
  func forget(_ base: URL) async {
    guard let port = base.port, let entry = saved.first(where: { $0.localPort == port }) else { return }
    reconnects.removeValue(forKey: port)?.cancel()
    tunnels.removeValue(forKey: port)?.terminate()
    status[port] = nil
    saved = saved.filter { $0.localPort != port }
    _ = try? await withAuth(entry.target) { auth in
      try await self.ssh(entry.target, remote: ["sh", "-s"], stdin: Self.stopScript(entry.target), timeout: 60, auth: auth)
    }
  }

  /// Leaves remote servers running, as the desktop app does on quit.
  func stopAll() {
    reconnects.values.forEach { $0.cancel() }
    reconnects = [:]
    let closing = tunnels.values
    tunnels = [:]
    closing.forEach { $0.terminate() }
  }

  private func resolve(_ alias: String) async throws -> SshTarget {
    let trimmed = alias.trimmingCharacters(in: .whitespaces)
    guard !trimmed.isEmpty else { throw SshError(description: "SSH host alias is required.") }
    var target = SshTarget(alias: trimmed, hostname: trimmed)
    guard let result = try? await Self.run(["-G", "--", trimmed], environment: [:], stdin: nil, timeout: 10),
      result.status == 0
    else { return target }
    var values: [String: String] = [:]
    for line in result.stdout.split(whereSeparator: \.isNewline) {
      let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
      if parts.count == 2, values[parts[0]] == nil { values[parts[0]] = parts[1].trimmingCharacters(in: .whitespaces) }
    }
    target.hostname = values["hostname"] ?? trimmed
    target.username = values["user"]
    target.port = values["port"].flatMap(Int.init)
    return target
  }

  private func launchRemote(_ target: SshTarget, version: String) async throws -> Int {
    let output = try await withAuth(target) { auth in
      try await self.ssh(
        target, remote: ["sh", "-l", "-s", "--", target.stateKey], stdin: Self.launchScript(version: version), timeout: 900,
        auth: auth)
    }
    guard let port = Self.lastJSON(output)?["remotePort"]?.int else {
      throw SshError(description: "SSH launch did not return a remote port.")
    }
    return port
  }

  private func startTunnel(_ target: SshTarget, localPort: Int, remotePort: Int) async throws {
    tunnels.removeValue(forKey: localPort)?.terminate()
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
    process.arguments =
      Self.baseArgs(target, batchMode: secrets[target.connectionKey] == nil) + [
        "-o", "ExitOnForwardFailure=yes", "-o", "ControlMaster=no", "-o", "ControlPath=none", "-o", "ControlPersist=no",
        "-o", "ServerAliveInterval=15", "-o", "ServerAliveCountMax=3", "-n", "-N",
        "-L", "\(localPort):127.0.0.1:\(remotePort)", "--", target.hostSpec,
      ]
    process.environment = ProcessInfo.processInfo.environment.merging(
      try Self.authEnvironment(secrets[target.connectionKey])) { $1 }
    // ssh writes to stderr for the tunnel's whole life; an undrained pipe fills and stalls it.
    let stderr = Pipe()
    let tail = OutputTail()
    stderr.fileHandleForReading.readabilityHandler = { handle in
      let chunk = handle.availableData
      if chunk.isEmpty { handle.readabilityHandler = nil } else { tail.append(chunk) }
    }
    process.standardError = stderr
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = FileHandle.nullDevice
    try process.run()
    tunnels[localPort] = process
    // Readiness: any HTTP answer through the tunnel, for up to 20 s.
    let url = URL(string: "http://127.0.0.1:\(localPort)/")!
    for _ in 0..<40 {
      if !process.isRunning {
        if tunnels[localPort] === process { tunnels[localPort] = nil }
        let message = tail.text
        throw SshError(description: message.isEmpty ? "SSH tunnel exited unexpectedly." : message)
      }
      var request = URLRequest(url: url)
      request.timeoutInterval = 1
      if let (_, response) = try? await URLSession.shared.data(for: request), response is HTTPURLResponse {
        // Only a tunnel that came up reconnects; a failed start is reported by the throw above.
        process.terminationHandler = { [weak self] _ in
          Task { @MainActor in self?.tunnelExited(process, localPort: localPort, tail: tail) }
        }
        if !process.isRunning { tunnelExited(process, localPort: localPort, tail: tail) }
        return
      }
      try await Task.sleep(for: .milliseconds(500))
    }
    if tunnels[localPort] === process { tunnels[localPort] = nil }
    process.terminate()
    throw SshError(description: "Timed out waiting for the server through the SSH tunnel.")
  }

  /// A tunnel this app did not close (forget and quit drop it from `tunnels` first).
  private func tunnelExited(_ process: Process, localPort: Int, tail: OutputTail) {
    guard tunnels[localPort] === process else { return }
    tunnels[localPort] = nil
    let reason = tail.text.split(whereSeparator: \.isNewline).last.map(String.init) ?? "SSH tunnel closed."
    status[localPort] = "\(reason) Reconnecting…"
    reconnect(localPort, after: .seconds(1))
  }

  // MARK: Auth (runWithSshAuth in tunnel.ts)

  private struct SshAuth {
    let secret: String?
  }

  /// Keys and the agent first; on an authentication failure, ask for a
  /// password (twice at most) and hand it to ssh through SSH_ASKPASS.
  private func withAuth(_ target: SshTarget, _ operation: (SshAuth) async throws -> String) async throws -> String {
    var prompts = 0
    while true {
      do {
        return try await operation(SshAuth(secret: secrets[target.connectionKey]))
      } catch let error as SshError where Self.isAuthFailure(error.description) && prompts < 2 {
        secrets[target.connectionKey] = nil
        prompts += 1
        guard let password = Self.askPassword(target, attempt: prompts) else {
          throw SshError(description: "SSH authentication cancelled for \(target.hostSpec).")
        }
        secrets[target.connectionKey] = password
      }
    }
  }

  private func ssh(_ target: SshTarget, remote: [String], stdin: String, timeout: TimeInterval, auth: SshAuth) async throws -> String {
    let args = Self.baseArgs(target, batchMode: auth.secret == nil) + ["--", target.hostSpec] + remote
    let result = try await Self.run(args, environment: try Self.authEnvironment(auth.secret), stdin: stdin, timeout: timeout)
    guard result.status == 0 else {
      let message = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
      throw SshError(description: message.isEmpty ? "SSH command failed for \(target.hostSpec) (exit \(result.status))." : message)
    }
    return result.stdout
  }

  static func isAuthFailure(_ message: String) -> Bool {
    let text = message.lowercased()
    return text.range(of: #"permission denied \((publickey|password|keyboard-interactive|hostbased|gssapi-with-mic)"#, options: .regularExpression) != nil
      || text.contains("authentication failed") || text.contains("too many authentication failures")
  }

  private static func askPassword(_ target: SshTarget, attempt: Int) -> String? {
    let alert = NSAlert()
    alert.messageText = "SSH password for \(target.hostSpec)"
    alert.informativeText = attempt > 1 ? "That password did not work. Try again." : "T3 Code is connecting to \(target.hostname)."
    alert.addButton(withTitle: "Connect")
    alert.addButton(withTitle: "Cancel")
    let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
    alert.accessoryView = field
    alert.window.initialFirstResponder = field
    NSApplication.shared.activate()
    return alert.runModal() == .alertFirstButtonReturn ? field.stringValue : nil
  }

  private static func baseArgs(_ target: SshTarget, batchMode: Bool) -> [String] {
    ["-o", "BatchMode=\(batchMode ? "yes" : "no")", "-o", "ConnectTimeout=10"] + (target.port.map { ["-p", String($0)] } ?? [])
  }

  /// The ASKPASS helper only echoes the secret the app passes in its environment.
  private static func authEnvironment(_ secret: String?) throws -> [String: String] {
    guard let secret else { return [:] }
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("t3code-ssh-askpass")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let helper = directory.appendingPathComponent("ssh-askpass.sh")
    let script = "#!/bin/sh\nprintf '%s\\n' \"$T3_SSH_AUTH_SECRET\"\n"
    if (try? String(contentsOf: helper, encoding: .utf8)) != script {
      try script.write(to: helper, atomically: true, encoding: .utf8)
    }
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
    var environment = ["SSH_ASKPASS": helper.path, "SSH_ASKPASS_REQUIRE": "force", "T3_SSH_AUTH_SECRET": secret]
    if ProcessInfo.processInfo.environment["DISPLAY"] == nil { environment["DISPLAY"] = "t3code" }
    return environment
  }

  // MARK: Scripts (buildRemote*Script in tunnel.ts)

  private static func fill(_ template: String, _ values: [String: String]) -> String {
    values.reduce(template) { $0.replacingOccurrences(of: "@@\($1.key)@@", with: $1.value) }
  }

  private static func quote(_ value: String) -> String { "'\(value.replacingOccurrences(of: "'", with: "'\\''"))'" }

  /// Only the release archive runner: a Mac app has no source checkout to run on the host.
  private static func nodeEnvScript() -> String {
    fill(SshScripts.remoteNodeEnvScript, ["T3_NODE_ENGINE_RANGE": "''", "T3_NODE_ENGINE_CHECK_SCRIPT": ""])
  }

  private static func runnerScript(version: String) -> String {
    fill(
      SshScripts.remoteRunnerScript,
      [
        "T3_NODE_SCRIPT_PATH": "''", "T3_ARCHIVE_VERSION": quote(version),
        "T3_RELEASE_BASE_URL": quote("https://github.com/pingdotgg/t3code/releases/download"),
        "T3_ARCHIVE_LOCK_WAIT_SECONDS": SshScripts.remoteArchiveLockWaitSeconds,
        "T3_ARCHIVE_DOWNLOAD_SECONDS": SshScripts.remoteArchiveDownloadSeconds,
        "T3_ARCHIVE_CHECKSUMS_SECONDS": SshScripts.remoteArchiveChecksumsSeconds,
        "T3_NODE_ENV_SCRIPT": nodeEnvScript(),
      ])
  }

  private static func launchScript(version: String) -> String {
    fill(
      SshScripts.remoteLaunchScript,
      [
        "T3_ARCHIVE_MODE": "1", "T3_NODE_ENV_SCRIPT": nodeEnvScript(), "T3_RUNNER_SCRIPT": runnerScript(version: version),
        "T3_PICK_PORT_SCRIPT": "", "T3_WAIT_READY_SCRIPT": "",
        "T3_DEFAULT_REMOTE_PORT": SshScripts.defaultRemotePort,
        "T3_REMOTE_PORT_SCAN_WINDOW": SshScripts.remotePortScanWindow,
        "T3_READY_TIMEOUT_MS": SshScripts.remoteReadyTimeoutMs,
        "T3_REUSE_READY_TIMEOUT_MS": SshScripts.remoteReuseReadyTimeoutMs,
        "T3_READY_PROBE_TIMEOUT_MS": SshScripts.sshReadyProbeTimeoutMs,
      ])
  }

  private static func pairingScript(_ target: SshTarget, version: String) -> String {
    fill(SshScripts.remotePairingScript, ["T3_STATE_KEY": target.stateKey, "T3_RUNNER_SCRIPT": runnerScript(version: version)])
  }

  private static func stopScript(_ target: SshTarget) -> String {
    fill(SshScripts.remoteStopScript, ["T3_STATE_KEY": target.stateKey])
  }

  // MARK: Processes

  private static func lastJSON(_ output: String) -> JSON? {
    output.split(whereSeparator: \.isNewline).reversed().lazy.compactMap { line -> JSON? in
      guard let start = line.firstIndex(of: "{") else { return nil }
      return try? JSON.parse(String(line[start...]))
    }.first
  }

  private static func freePort() -> Int {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    defer { close(fd) }
    var addr = sockaddr_in()
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_addr.s_addr = inet_addr("127.0.0.1")
    addr.sin_port = 0
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    _ = withUnsafeMutablePointer(to: &addr) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { pointer in
        bind(fd, pointer, length) == 0 ? getsockname(fd, pointer, &length) : -1
      }
    }
    return Int(UInt16(bigEndian: addr.sin_port))
  }

  private static func run(_ args: [String], environment: [String: String], stdin: String?, timeout: TimeInterval) async throws
    -> (status: Int32, stdout: String, stderr: String)
  {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
    process.arguments = args
    process.environment = ProcessInfo.processInfo.environment.merging(environment) { $1 }
    let (input, output, errors) = (Pipe(), Pipe(), Pipe())
    process.standardInput = input
    process.standardOutput = output
    process.standardError = errors
    try process.run()
    let deadline = DispatchWorkItem { process.terminate() }
    DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: deadline)
    defer { deadline.cancel() }
    return await withTaskCancellationHandler {
      await withCheckedContinuation { done in
        DispatchQueue.global().async {
          // A host that closes stdin early must fail the write with EPIPE, not kill the app with SIGPIPE.
          let writer = input.fileHandleForWriting
          _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
          if let stdin { try? writer.write(contentsOf: Data(stdin.utf8)) }
          try? writer.close()
          // Both pipes drain at once, or a full stderr buffer would stall ssh.
          let errorData = OutputBox()
          let errorRead = DispatchGroup()
          DispatchQueue.global().async(group: errorRead) {
            errorData.data = errors.fileHandleForReading.readDataToEndOfFile()
          }
          let stdout = output.fileHandleForReading.readDataToEndOfFile()
          process.waitUntilExit()
          errorRead.wait()
          done.resume(
            returning: (process.terminationStatus, String(decoding: stdout, as: UTF8.self), String(decoding: errorData.data, as: UTF8.self)))
        }
      }
    } onCancel: {
      process.terminate()
    }
  }
}

/// Written by one reader thread, read after it signals completion.
private final class OutputBox: @unchecked Sendable {
  var data = Data()
}

/// The last few KB of a long-lived process's output.
private final class OutputTail: Sendable {
  private static let limit = 4096
  private let data = Mutex(Data())

  func append(_ chunk: Data) {
    data.withLock {
      $0.append(chunk)
      if $0.count > Self.limit { $0 = Data($0.suffix(Self.limit)) }
    }
  }

  var text: String {
    String(decoding: data.withLock { $0 }, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
  }
}
