import AppKit
import SwiftUI

/// Settings → Server: the server this app starts, as the desktop app's
/// Connections → local environment controls.
struct LocalServerSettingsView: View {
  let backend: LocalBackend
  @AppStorage(LocalBackend.Key.enabled) private var enabled = true
  @AppStorage(LocalBackend.Key.home) private var home = ""
  @AppStorage(LocalBackend.Key.node) private var node = ""
  @AppStorage(LocalBackend.Key.entry) private var entry = ""

  var body: some View {
    SettingsSection("Local server") {
      Button("Restart") { backend.restart() }.controlSize(.small).disabled(!enabled)
    } content: {
      SettingsRow("Status") { LocalBackendStatus(backend: backend).font(Theme.Text.sm) }
      SettingsToggleRow(
        "Run a server on this Mac", description: "Started with the app and stopped when it quits.",
        isOn: Binding(
          get: { enabled },
          set: {
            enabled = $0
            if $0 { backend.start() } else { backend.stop() }
          }))
      SettingsRow(
        "T3 home",
        description: "Where the server keeps its data. T3CODE_HOME overrides it. Applies on restart."
      ) {
        SettingsTextField(value: home, placeholder: "~/.t3", mono: true) { home = $0 }
      }
      SettingsRow("Node.js", description: "Applies on restart.") {
        SettingsTextField(value: node, placeholder: "Bundled", mono: true) { node = $0 }
      }
      SettingsRow("Server entry", description: "A server's dist/bin.mjs. Applies on restart.") {
        SettingsTextField(value: entry, placeholder: "Bundled", mono: true) { entry = $0 }
      }
      SettingsRow("Log", description: backend.logPath) {
        Button("Show in Finder") {
          NSWorkspace.shared.selectFile(backend.logPath, inFileViewerRootedAtPath: "")
        }
        .controlSize(.small)
      }
    }
  }
}

struct LocalBackendStatus: View {
  let backend: LocalBackend

  var body: some View {
    switch backend.phase {
    case .off: Text("Off").foregroundStyle(Theme.mutedForeground)
    case .starting: Text("Starting the local server…").foregroundStyle(Theme.mutedForeground)
    case .ready:
      Text("Running on port \(String(backend.port))\(backend.pid.map { ", pid \($0)" } ?? "") · \(backend.home)")
        .foregroundStyle(Theme.success).textSelection(.enabled)
    case .failed(let message): Text(message).foregroundStyle(Theme.error).textSelection(.enabled)
    }
  }
}
