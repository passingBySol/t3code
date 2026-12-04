import SwiftUI
import T3Core

/// "Usage providers" on the Providers page (UsageProviderSettings.tsx): Cursor's
/// keychain usage on macOS hosts, and CLIProxyAPI hubs.
struct UsageProvidersSection: View {
  let model: AppModel
  @State private var adding = false
  @State private var updatingCursor = false
  @State private var removing: (id: String, label: String)?
  @State private var confirmingRemoval = false

  var body: some View {
    let sources = (model.serverSettings["usageLimitSources"]?.object ?? [:]).sorted { $0.key < $1.key }
    SettingsSection("Usage providers") {
      Button {
        adding = true
      } label: {
        Label("Add hub", systemImage: "plus").font(Theme.Text.xs)
      }
      .controlSize(.small)
    } content: {
      if model.config["environment"]?["platform"]?["os"]?.string == "darwin" {
        SettingsRow(
          "Cursor account usage",
          description: "Read your existing Cursor CLI login from macOS Keychain to show account history and monthly limits. macOS may ask you to allow access."
        ) {
          SettingsSwitch(isOn: Binding(
            get: { model.serverSettings["cursorKeychainUsageEnabled"]?.bool ?? false },
            set: { enabled in Task { await setCursorUsage(enabled) } }))
          .disabled(updatingCursor)
        }
      }
      if sources.isEmpty {
        SettingsRow("No hubs configured.")
      } else {
        ForEach(sources, id: \.key) { id, source in
          let url = source["url"]?.string ?? ""
          let label = source["label"]?.string?.trimmingCharacters(in: .whitespaces).nilIfEmpty ?? url
          SettingsRow(
            label,
            description: "CLI Proxy\(source["enabled"]?.bool == false ? " · Disabled" : "")\(label != url ? " · \(url)" : "")"
          ) {
            Button("Remove") {
              removing = (id, label)
              confirmingRemoval = true
            }.buttonStyle(.borderless).controlSize(.small)
          }
        }
      }
    }
    .sheet(isPresented: $adding) { AddUsageHubSheet(model: model) { adding = false } }
    .alert(
      "Remove \(removing?.label ?? "")?",
      isPresented: $confirmingRemoval, presenting: removing
    ) { removing in
      Button("Cancel", role: .cancel) {}
      Button("Remove hub", role: .destructive) {
        Task { await model.updateSettings(SettingsPatch.removeUsageLimitSource(removing.id)) }
      }
    } message: { _ in
      Text(
        "The hub's management key is deleted from this server. Its accounts leave the Limits view; the hub itself is untouched. Add it again with the URL and key to bring them back."
      )
    }
  }

  private func setCursorUsage(_ enabled: Bool) async {
    updatingCursor = true
    await model.updateSettings(SettingsPatch.set("cursorKeychainUsageEnabled", .bool(enabled)))
    if model.actionError == nil { await model.providerCall("server.refreshProviders", [:]) }
    updatingCursor = false
  }
}

/// AddUsageLimitSourceDialog.tsx. The key is sent once and kept in the server's
/// secret store; settings only carry a redaction marker for it afterwards.
private struct AddUsageHubSheet: View {
  let model: AppModel
  let done: () -> Void
  @State private var url = ""
  @State private var managementKey = ""
  @State private var label = ""

  private var canSave: Bool {
    !url.trimmingCharacters(in: .whitespaces).isEmpty && !managementKey.trimmingCharacters(in: .whitespaces).isEmpty
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      VStack(alignment: .leading, spacing: 4) {
        Text("Add a CLIProxyAPI hub").font(.headline)
        Text("Show the quota of every account the hub pools, next to the providers on \(model.label). The key stays on that server.")
          .font(Theme.Text.sm).foregroundStyle(Theme.mutedForeground).fixedSize(horizontal: false, vertical: true)
      }
      field("Hub URL") { TextField("", text: $url, prompt: Text("https://hub.example.ts.net:8318")) }
      field("Management key") { SecureField("", text: $managementKey) }
      field("Label (optional)") { TextField("", text: $label, prompt: Text("Defaults to the hub's host name")) }
      HStack {
        Spacer()
        Button("Cancel", action: done).keyboardShortcut(.cancelAction)
        Button("Add hub") {
          let payload = SettingsPatch.usageLimitSource(url: url, managementKey: managementKey, label: label)
          done()
          Task { await model.updateSettings(payload) }
        }
        .keyboardShortcut(.defaultAction)
        .disabled(!canSave)
      }
    }
    .padding(20)
    .frame(width: 420)
  }

  private func field(_ title: String, @ViewBuilder input: () -> some View) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      Text(title).font(Theme.Text.sm.weight(.medium))
      input().textFieldStyle(.roundedBorder)
    }
  }
}

extension String {
  fileprivate var nilIfEmpty: String? { isEmpty ? nil : self }
}
