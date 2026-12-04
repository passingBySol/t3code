import AppKit
import CoreImage.CIFilterBuiltins
import SwiftUI
import T3Core
import T3Net

/// Settings → Connections: devices with access and open pairing links
/// (`subscribeAuthAccess`), revoking either, and minting a new pairing link.
struct ConnectionsSettingsView: View {
  let model: AppModel
  @State private var links: [JSON] = []
  @State private var clients: [JSON] = []
  @State private var newLink: (url: String, expires: String)?
  @State private var label = ""
  @State private var error: String?

  var body: some View {
    SettingsSection("Pair a device") {
      SettingsRow("Pairing link", description: "One use. Open it on the device, or scan the QR code.") {
        TextField("", text: $label, prompt: Text("Label (optional)")).textFieldStyle(.roundedBorder).frame(width: 160)
        Button("Create pairing link") { Task { await create() } }.controlSize(.small)
      }
      if let newLink {
        HStack(alignment: .top, spacing: 12) {
          if let qr = Self.qr(newLink.url) {
            Image(nsImage: qr).interpolation(.none).resizable().frame(width: 128, height: 128)
          }
          VStack(alignment: .leading, spacing: 6) {
            Text(newLink.url).font(Theme.Text.mono).textSelection(.enabled)
            Text("One use, expires \(newLink.expires.prefix(16))").font(Theme.Text.xs).foregroundStyle(Theme.mutedForeground)
            Button("Copy link") {
              NSPasteboard.general.clearContents()
              NSPasteboard.general.setString(newLink.url, forType: .string)
            }
            .controlSize(.small)
          }
        }
        .padding(16)
      }
    }
    .task { await watch() }
    SettingsSection("Devices with access") {
      if clients.isEmpty { SettingsRow("None") }
      ForEach(clients, id: \.self) { client in
        HStack(spacing: 10) {
          Circle().fill(client["connected"]?.bool == true ? Theme.success : Theme.mutedForeground.opacity(0.5)).frame(width: 7, height: 7)
          VStack(alignment: .leading, spacing: 2) {
            (Text(client["client"]?["label"]?.string ?? client["client"]?["deviceType"]?.string ?? "Device")
              + Text(client["current"]?.bool == true ? " (this app)" : "").foregroundStyle(Theme.mutedForeground))
              .font(Theme.Text.sm.weight(.medium))
            Text([client["client"]?["os"]?.string, client["client"]?["browser"]?.string, client["method"]?.string]
              .compactMap { $0 }.joined(separator: " · ")).font(Theme.Text.xs).foregroundStyle(Theme.mutedForeground)
          }
          Spacer()
          if client["current"]?.bool != true {
            Button("Revoke", role: .destructive) {
              Task { await post("/api/auth/clients/revoke", ["sessionId": client["sessionId"] ?? .null]) }
            }
            .controlSize(.small)
          }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
      }
    }
    SettingsSection("Open pairing links") {
      if links.isEmpty { SettingsRow("None") }
      ForEach(links, id: \.self) { link in
        SettingsRow(link["label"]?.string ?? "Pairing link", description: "Expires \(link["expiresAt"]?.string?.prefix(16) ?? "")") {
          Button("Revoke", role: .destructive) { Task { await post("/api/auth/pairing-links/revoke", ["id": link["id"] ?? .null]) } }
            .controlSize(.small)
        }
      }
    }
    if let error { Text(error).foregroundStyle(Theme.error).font(Theme.Text.xs).padding(.horizontal, 16) }
  }

  /// state/auth.ts `applyAuthAccessStreamEvent`.
  private func watch() async {
    guard let connection = model.viewConnection else { return }
    do {
      for try await events in connection.stream("subscribeAuthAccess", payload: [:]) {
        for event in events {
          let payload = event["payload"] ?? .null
          switch event["type"]?.string {
          case "snapshot":
            links = payload["pairingLinks"]?.array ?? []
            clients = payload["clientSessions"]?.array ?? []
          case "pairingLinkUpserted": links = links.filter { $0.id != payload.id } + [payload]
          case "pairingLinkRemoved": links.removeAll { $0.id == payload.id }
          case "clientUpserted": clients = clients.filter { $0["sessionId"] != payload["sessionId"] } + [payload]
          case "clientRemoved": clients.removeAll { $0["sessionId"] == payload["sessionId"] }
          default: break
          }
        }
      }
    } catch {
      self.error = "\(error)"
    }
  }

  private func create() async {
    guard let connection = model.viewConnection else { return }
    let trimmed = label.trimmingCharacters(in: .whitespaces)
    do {
      let result = try await connection.post("/api/auth/pairing-token", body: trimmed.isEmpty ? [:] : ["label": .string(trimmed)])
      guard let credential = result["credential"]?.string else { return }
      var base = connection.server.httpBase.absoluteString
      if base.hasSuffix("/") { base.removeLast() }
      newLink = ("\(base)/pair#token=\(credential)", result["expiresAt"]?.string ?? "")
      error = nil
    } catch {
      self.error = "\(error)"
    }
  }

  private func post(_ path: String, _ body: [String: JSON]) async {
    guard let connection = model.viewConnection else { return }
    do {
      _ = try await connection.post(path, body: .object(body))
      error = nil
    } catch {
      self.error = "\(error)"
    }
  }

  static func qr(_ text: String) -> NSImage? {
    let filter = CIFilter.qrCodeGenerator()
    filter.message = Data(text.utf8)
    guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 6, y: 6)) else { return nil }
    let rep = NSCIImageRep(ciImage: output)
    let image = NSImage(size: rep.size)
    image.addRepresentation(rep)
    return image
  }
}

/// Settings → Storage: database size and worktree / attachment cleanup.
struct StorageSettingsView: View {
  let model: AppModel
  @State private var database: JSON = .null
  @State private var report: JSON = .null
  @State private var running = false
  @State private var error: String?

  var body: some View {
    SettingsSection("Database") {
      SettingsRow("Size") { value(Self.bytes(database["databaseBytes"]?.number)) }
      SettingsRow("Reclaimable") { value(Self.bytes(database["reclaimableBytes"]?.number)) }
      if database["incrementalVacuumEnabled"]?.bool == false, let command = database["compactCommand"]?.string {
        SettingsRow("Reclaim space", description: "Run on the host: \(command)")
      }
    }
    .task { await follow("server.getDatabaseStorage") { database = $0 } }
    .task { await follow("server.getStorageCleanupReport") { report = $0 } }
    SettingsSection("Cleanup") {
      SettingsRow("Worktrees and attachments", description: lastCleanup) {
        Button(running ? "Cleaning up…" : "Clean up now") { Task { await run() } }.controlSize(.small).disabled(running)
      }
    }
    if let error { Text(error).foregroundStyle(Theme.error).font(Theme.Text.xs).padding(.horizontal, 16) }
  }

  private var lastCleanup: String? {
    guard !report.isNull else { return nil }
    let counts = report["counts"] ?? .null
    return "Last cleanup (\(report["trigger"]?.string ?? "")) \(report["finishedAt"]?.string?.prefix(16) ?? ""): removed \(Int(counts["removed"]?.number ?? 0)), kept \(Int(counts["kept"]?.number ?? 0)), failed \(Int(counts["failed"]?.number ?? 0)), freed \(Self.bytes(report["bytesFreed"]?.number))"
  }

  private func value(_ text: String) -> some View {
    Text(text).font(Theme.Text.sm).foregroundStyle(Theme.mutedForeground).monospacedDigit()
  }

  static func bytes(_ value: Double?) -> String {
    value.map { ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .file) } ?? "—"
  }

  /// Both are streams in the contract: the latest value, then updates.
  private func follow(_ method: String, into apply: @escaping (JSON) -> Void) async {
    guard let connection = model.viewConnection else { return }
    do {
      for try await values in connection.stream(method, payload: [:]) {
        if let last = values.last { apply(last) }
      }
    } catch {}
  }

  private func run() async {
    guard let connection = model.viewConnection else { return }
    running = true
    defer { running = false }
    do {
      report = try await connection.call("server.runStorageCleanup", payload: [:])
      error = nil
    } catch {
      self.error = "\(error)"
    }
  }
}

/// Settings → Appearance: follow the system or force light / dark.
struct AppearanceSettingsView: View {
  @AppStorage("appearance") private var appearance = "system"

  var body: some View {
    SettingsSection("Theme") {
      SettingsRow("Appearance", description: "System follows your macOS setting.") {
        Picker("Appearance", selection: $appearance) {
          Text("System").tag("system")
          Text("Light").tag("light")
          Text("Dark").tag("dark")
        }
        .labelsHidden()
        .pickerStyle(.segmented)
        .fixedSize()
        .onChange(of: appearance) { _, value in Self.apply(value) }
      }
    }
  }

  static func apply(_ value: String) {
    NSApplication.shared.appearance =
      value == "light" ? NSAppearance(named: .aqua) : value == "dark" ? NSAppearance(named: .darkAqua) : nil
  }
}
