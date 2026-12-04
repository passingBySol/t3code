import Foundation

/// Inputs for provider sign-in, install and ACP Registry RPCs. `t3-parity
/// provider-payloads` prints `catalog` so `harness/check-commands.ts` decodes
/// each against its contract schema.
public enum ProviderSetupPayload {
  public static func authStart(instanceId: String, methodId: String? = nil, callbackMode: String? = nil) -> JSON {
    var input: [String: JSON] = ["instanceId": .string(instanceId)]
    if let methodId { input["methodId"] = .string(methodId) }
    if let callbackMode { input["callbackMode"] = .string(callbackMode) }
    return .object(input)
  }

  public static func authRespond(instanceId: String, flowId: String, interactionId: String, response: JSON) -> JSON {
    [
      "instanceId": .string(instanceId), "flowId": .string(flowId), "interactionId": .string(interactionId),
      "response": response,
    ]
  }

  public static func authComplete(instanceId: String, flowId: String, callbackUrl: String) -> JSON {
    ["instanceId": .string(instanceId), "flowId": .string(flowId), "callbackUrl": .string(callbackUrl)]
  }

  public static func authCancel(instanceId: String, flowId: String) -> JSON {
    ["instanceId": .string(instanceId), "flowId": .string(flowId)]
  }

  public static func instance(_ instanceId: String) -> JSON { ["instanceId": .string(instanceId)] }

  public static func installCancel(instanceId: String, operationId: String) -> JSON {
    ["instanceId": .string(instanceId), "operationId": .string(operationId)]
  }

  /// An empty query lists the whole registry, as AcpRegistrySearchStep.tsx does.
  public static func searchAcpRegistry(_ query: String, maxAgents: Int) -> JSON {
    query.isEmpty
      ? ["query": "", "limit": .number(Double(maxAgents))] : ["query": .string(String(query.prefix(120)))]
  }

  public static func prepareAcpRegistryAgent(_ agentId: String) -> JSON { ["agentId": .string(agentId)] }

  public static var catalog: [(method: String, payload: JSON)] {
    [
      ("provider.auth.subscribe", instance("codex")),
      ("provider.auth.start", authStart(instanceId: "claudeAgent")),
      ("provider.auth.start", authStart(instanceId: "codex", methodId: "chatgpt", callbackMode: "server")),
      ("provider.auth.start", authStart(instanceId: "codex", methodId: "chatgpt", callbackMode: "client")),
      (
        "provider.auth.respond",
        authRespond(instanceId: "acp", flowId: "flow-1", interactionId: "i-1", response: ["type": "terminal", "data": "y\n"])
      ),
      (
        "provider.auth.complete",
        authComplete(instanceId: "codex", flowId: "flow-1", callbackUrl: "http://localhost:1455/auth/callback?code=x")
      ),
      ("provider.auth.cancel", authCancel(instanceId: "codex", flowId: "flow-1")),
      ("provider.auth.logout", instance("codex")),
      ("provider.install.subscribe", instance("codex")),
      ("provider.install.start", instance("codex")),
      ("provider.install.cancel", installCancel(instanceId: "codex", operationId: "op-1")),
      ("server.searchAcpRegistry", searchAcpRegistry("", maxAgents: 512)),
      ("server.searchAcpRegistry", searchAcpRegistry("gemini", maxAgents: 512)),
      ("server.prepareAcpRegistryAgent", prepareAcpRegistryAgent("gemini")),
    ]
  }
}
