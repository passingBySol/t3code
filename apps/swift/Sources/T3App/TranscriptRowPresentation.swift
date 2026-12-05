import Foundation
import T3Core

/// How the web labels turn items that are not plain messages or tools.
extension TranscriptRow {
  var isInterruption: Bool { kind == .divider && title == Self.interruptedLabel }
  static let interruptedLabel = "Run interrupted"

  struct Lifecycle {
    let label: String
    let detail: String
    var danger = false
    /// The thread its action opens (a fork's source or target).
    var threadId: String?
  }

  /// V2LifecycleRow.tsx: interrupts, forks, handoffs and compactions render as
  /// centered dividers. `run_interrupt_request` rows are dropped before this.
  static func lifecycle(_ item: JSON) -> Lifecycle? {
    let message = item["message"]?.string ?? ""
    switch item["type"]?.string {
    case "run_interrupt_result":
      return Lifecycle(label: interruptedLabel, detail: message, danger: true)
    case "fork":
      let source = item["source"] ?? .null
      if source["type"]?.string == "run" {
        return Lifecycle(label: "Forked from conversation", detail: "", threadId: source["threadId"]?.string)
      }
      return Lifecycle(label: "Conversation fork", detail: "", threadId: item["targetThreadId"]?.string)
    case "handoff":
      let from = (item["fromProviderInstanceIds"]?.array ?? []).compactMap(\.string).joined(separator: ", ")
      let to = item["toModel"]?.string ?? item["toProviderInstanceId"]?.string ?? ""
      return Lifecycle(
        label: "Context handoff", detail: item["summary"]?.string ?? "\(from) → \(to)",
        danger: item["status"]?.string == "failed")
    case "compaction":
      let label =
        switch item["status"]?.string {
        case "failed": "Context compaction failed"
        case "cancelled", "interrupted": "Context compaction stopped"
        case "pending", "running", "waiting": "Compacting context"
        default: "Context compacted"
        }
      return Lifecycle(label: label, detail: item["summary"]?.string ?? "")
    default:
      return nil
    }
  }

  /// handoff.ts `resolveHandoffEndpoints`, without the runs lookup: a source
  /// named only by instance shows its provider's name.
  static func handoffEndpoints(_ item: JSON) -> (from: [JSON], to: JSON) {
    let selections = item["fromModelSelections"]?.array ?? []
    let from =
      selections.isEmpty
      ? (item["fromProviderInstanceIds"]?.array ?? []).compactMap(\.string).map { JSON.object(["instanceId": .string($0)]) }
      : selections
    var to: [String: JSON] = ["instanceId": item["toProviderInstanceId"] ?? .null]
    if let model = item["toModel"], !model.isNull { to["model"] = model }
    return (from, .object(to))
  }

  /// A file edit's verb follows its status, so a change waiting for approval
  /// or declined never reads as done (work-log/presentation.ts verbs).
  static func fileChangeTitle(_ item: JSON) -> String {
    let changes = item["changes"]?.array ?? []
    let target = changes.count > 1 ? "\(changes.count) files" : item["fileName"]?.string ?? "file"
    switch item["status"]?.string {
    case "pending", "running", "waiting": return "Editing \(target)"
    case "failed": return "Failed to edit \(target)"
    case "cancelled", "interrupted": return "Declined to edit \(target)"
    default: return item["title"]?.string ?? "Edited \(target)"
    }
  }

  /// Claude subagents open their final message with a
  /// `<tools-used-before-summary>` block meant for the parent, not the reader.
  /// A prefix check keeps this O(1) for every other message on each publish.
  static func withoutToolsPreamble(_ text: String) -> String {
    let close = "</tools-used-before-summary>"
    guard text.hasPrefix("<tools-used-before-summary>"), let end = text.range(of: close) else { return text }
    return String(text[end.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
  }

  /// An approval request settles as approved (completed) or declined (cancelled).
  static func approvalTitle(_ item: JSON) -> String {
    switch item["status"]?.string {
    case "completed": "Approved"
    case "cancelled", "failed", "interrupted": "Declined"
    default: item["title"]?.string ?? "Approval requested"
    }
  }

  /// A subagent's result as one line of plain text: the provider's
  /// `<tools-used-before-summary>` block and Markdown markup removed.
  static func previewText(_ text: String) -> String {
    var plain = text.replacing(/<tools-used-before-summary>[\s\S]*?<\/tools-used-before-summary>/, with: "")
    plain = plain.replacing(/<\/?[a-z][a-z0-9-]*>/, with: "")
    plain = plain.replacing(/!?\[([^\]]*)\]\([^)]*\)/) { String($0.output.1) }
    plain = plain.replacing(/(?m)^\s{0,3}(#{1,6}\s+|>\s?|[-*+]\s+|\d+[.)]\s+)/, with: "")
    plain = plain.replacing(/(\*\*|__|`+|~~)/, with: "")
    return plain.split(whereSeparator: \.isWhitespace).joined(separator: " ")
  }
}
