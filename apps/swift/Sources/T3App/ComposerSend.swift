import SwiftUI
import T3Core
import T3Net

/// Readable text for a failed send. A raw `RpcError` dumps the server's cause JSON.
enum SendFailure {
  static func describe(_ error: Error) -> String {
    switch error {
    case RpcError.closed:
      return "Not connected to the server. Your message was not sent."
    case RpcError.failure(let cause):
      return message(in: cause) ?? "The server rejected the message."
    default:
      return "\(error)"
    }
  }

  /// The first `message` in an Effect cause (`[{_tag: "Fail", error: {message}}]`).
  private static func message(in json: JSON) -> String? {
    if let text = json["message"]?.string, !text.isEmpty { return text }
    for child in json.array ?? json.object.map { Array($0.values) } ?? [] {
      if let text = message(in: child) { return text }
    }
    return nil
  }
}

/// `@t3tools/client-runtime/handoff` `resolvePendingHandoff`: the next turn
/// moves the conversation to a provider that cannot continue the last run's
/// provider thread, so the server hands the context over.
struct PendingHandoff: Equatable {
  let from: JSON
  let to: JSON

  init?(from: JSON?, to selection: JSON, providers: [ProviderOption]) {
    guard let from, let fromInstance = from["instanceId"]?.string,
      let toInstance = selection["instanceId"]?.string,
      let target = providers.first(where: { $0.id == toInstance }), target.available
    else { return nil }
    let source = providers.first { $0.id == fromInstance }
    let needed =
      if fromInstance == toInstance {
        from["model"]?.string != selection["model"]?.string && target.requiresNewThreadForModelChange
      } else {
        source?.continuationGroup == nil || source?.driver != target.driver
          || source?.continuationGroup != target.continuationGroup
      }
    guard needed else { return nil }
    self.from = from
    self.to = selection
  }
}

/// V2LifecycleRow.tsx `HandoffRow` with `pending`: a divider above the
/// composer naming the provider and model on each side.
struct HandoffDivider: View {
  let handoff: PendingHandoff
  let providers: [ProviderOption]

  var body: some View {
    HStack(spacing: Zoom.px(8)) {
      line
      Image(systemName: "arrow.left.arrow.right")
      Text("Context handoff pending").fontWeight(.medium)
      HandoffEndpoint(selection: handoff.from, providers: providers)
      Image(systemName: "arrow.right").font(.scaled(10))
      HandoffEndpoint(selection: handoff.to, providers: providers)
      line
    }
    .font(Theme.Text.xs)
    .foregroundStyle(Theme.mutedForeground)
    .lineLimit(1)
    .accessibilityElement(children: .combine)
  }

  private var line: some View {
    Rectangle().fill(Theme.border).frame(height: 1).frame(minWidth: Zoom.px(12))
  }

}

/// V2LifecycleRow.tsx `HandoffEndpoint`: the provider's mark and the model's
/// display name, else the slug, else the provider's name.
struct HandoffEndpoint: View {
  let selection: JSON
  let providers: [ProviderOption]

  var body: some View {
    let instance = selection["instanceId"]?.string ?? ""
    let provider = providers.first { $0.id == instance }
    let slug = selection["model"]?.string ?? ""
    let name = provider?.models.first { $0.id == slug }?.name ?? slug
    HStack(spacing: Zoom.px(4)) {
      ProviderMarkView(driver: provider?.driver ?? "").frame(width: Zoom.px(12), height: Zoom.px(12))
      Text(name.isEmpty ? provider?.name ?? instance : name)
    }
    .fixedSize()
  }
}

extension EnvironmentValues {
  /// False while the environment the view belongs to is not live, so the
  /// composer keeps its prompt instead of sending into a dead socket.
  @Entry var environmentConnected = true
}
