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
      ForEach(clients, id: \.["sessionId"]?.string) { client in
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
      ForEach(links, id: \.id) { link in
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

/// Settings → Appearance (ThemeSettings.tsx): appearance mode, the theme
/// library (stock, built-ins, imported theme files), then interface options.
struct AppearanceSettingsView: View {
  @AppStorage("appearance") private var appearance = "system"
  @State private var importFailed = false
  private let themes = ThemeStore.shared

  var body: some View {
    SettingsSection("Appearance") {
      HStack(spacing: 12) {
        ForEach(["system", "light", "dark"], id: \.self) { mode in
          AppearanceModeTile(mode: mode, selected: appearance == mode) {
            appearance = mode
            Self.apply(mode)
          }
        }
      }
      .padding(16)
    }
    SettingsSection("Themes", header: {
      Button("Import theme") { importTheme() }.controlSize(.small)
        .help("Import a theme file exported from the web or desktop app")
    }) {
      LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 12)], spacing: 12) {
        ForEach(themes.all) { palette in
          ThemeCard(
            palette: palette, selected: themes.selectedId == palette.id,
            removable: themes.custom.contains { $0.id == palette.id }, select: { themes.select(palette.id) },
            remove: { themes.remove(palette.id) })
        }
      }
      .padding(16)
      if importFailed {
        Text("That file is not a T3 Code theme file.").font(Theme.Text.xs).foregroundStyle(Theme.error)
          .padding(.horizontal, 16).padding(.bottom, 12)
      }
    }
    ClientInterfaceSettingsSection()
  }

  private func importTheme() {
    let panel = NSOpenPanel()
    panel.allowedContentTypes = [.json]
    panel.message = "Choose a theme file (Settings → Appearance → Export theme file in the web or desktop app)."
    guard panel.runModal() == .OK, let url = panel.url else { return }
    importFailed = !themes.importFile(url)
  }

  static func apply(_ value: String) {
    NSApplication.shared.appearance =
      value == "light" ? NSAppearance(named: .aqua) : value == "dark" ? NSAppearance(named: .darkAqua) : nil
  }
}

private struct AppearanceModeTile: View {
  let mode: String
  let selected: Bool
  let action: () -> Void

  var body: some View {
    Button(action: action) {
      VStack(spacing: 6) {
        HStack(spacing: 0) {
          if mode != "dark" { swatch(ThemeStore.shared.palette(ThemeStore.shared.selectedId)?.light ?? []) }
          if mode != "light" { swatch(ThemeStore.shared.palette(ThemeStore.shared.selectedId)?.dark ?? []) }
        }
        .frame(height: 56)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        Text(mode == "system" ? "System" : mode == "light" ? "Light" : "Dark")
          .font(Theme.Text.xs.weight(.medium))
          .foregroundStyle(selected ? Theme.foreground : Theme.mutedForeground)
      }
      .padding(8)
      .frame(maxWidth: .infinity)
      .background(selected ? Theme.accent.opacity(0.3) : Theme.card.opacity(0.6), in: RoundedRectangle(cornerRadius: 12))
      .overlay {
        RoundedRectangle(cornerRadius: 12)
          .strokeBorder(selected ? Theme.primary : Theme.border.opacity(0.7), lineWidth: 1)
      }
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .help(mode == "system" ? "Follow the system appearance" : "Use \(mode) mode")
  }

  /// Canvas with a sidebar strip and an accent bar, like ThemeWireframe.tsx.
  private func swatch(_ colors: [UInt32]) -> some View {
    HStack(spacing: 0) {
      Color(hex: colors.count > 3 ? colors[3] : 0).frame(width: 18)
      ZStack(alignment: .bottomLeading) {
        Color(hex: colors.first ?? 0)
        Capsule().fill(Color(hex: colors.count > 9 ? colors[9] : 0)).frame(width: 24, height: 6).padding(8)
      }
    }
  }
}

private struct ThemeCard: View {
  let palette: ThemePalette
  let selected: Bool
  let removable: Bool
  let select: () -> Void
  let remove: () -> Void
  @State private var hovered = false

  var body: some View {
    Button(action: select) {
      VStack(alignment: .leading, spacing: 8) {
        HStack(spacing: 4) {
          ForEach([palette.light, palette.dark].indices, id: \.self) { index in
            let colors = index == 0 ? palette.light : palette.dark
            HStack(spacing: -4) {
              ForEach([0, 6, 9], id: \.self) { role in
                Circle().fill(Color(hex: colors[role])).frame(width: 14, height: 14)
                  .overlay { Circle().strokeBorder(Theme.border.opacity(0.6)) }
              }
            }
          }
          Spacer(minLength: 0)
          if removable && hovered {
            Button(action: remove) { Image(systemName: "trash").font(.system(size: 11)) }
              .buttonStyle(.plain).foregroundStyle(Theme.mutedForeground).help("Remove \(palette.label)")
          }
        }
        Text(palette.label).font(Theme.Text.sm.weight(.medium)).foregroundStyle(Theme.foreground).lineLimit(1)
      }
      .padding(10)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(selected ? Theme.accent.opacity(0.3) : Theme.card.opacity(0.6), in: RoundedRectangle(cornerRadius: 12))
      .overlay {
        RoundedRectangle(cornerRadius: 12)
          .strokeBorder(selected ? Theme.primary : Theme.border.opacity(0.7), lineWidth: 1)
      }
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .onHover { hovered = $0 }
  }
}
