import Foundation

/// packages/shared/src/assistantCitations.ts: a span of an assistant message
/// the user quotes, sent inside the prompt as `[Assistant quote](t3-citation://v1/…)`.
/// Offsets count UTF-16 units of the rendered text, not of the Markdown.
struct AssistantCitation: Equatable, Identifiable, Sendable {
  var environmentId: String
  var threadId: String
  var messageId: String
  var text: String
  var start: Int
  var end: Int
  var prefix: String
  var suffix: String

  static let maxText = 8_000
  static let context = 32
  private static let hrefPrefix = "t3-citation://v1/"

  var id: String { "\(messageId):\(start):\(end)" }

  /// `assistantCitationLabel`: the quote on one line, at most 64 characters.
  var label: String {
    let flat = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    return flat.count > 64 ? String(flat.prefix(64)) + "…" : flat
  }

  /// `serializeAssistantCitation`.
  var serialized: String {
    let path = [environmentId, threadId, messageId].map { Self.encode($0, allowed: Self.pathAllowed) }.joined(separator: "/")
    let query = [("text", text), ("start", String(start)), ("end", String(end)), ("prefix", prefix), ("suffix", suffix)]
      .map { "\($0)=\(Self.formEncode($1))" }.joined(separator: "&")
    return "[Assistant quote](\(Self.hrefPrefix)\(path)?\(query))"
  }

  /// `parseAssistantCitationHref`, leniently: a malformed link stays plain text.
  static func parse(_ href: String) -> AssistantCitation? {
    guard href.hasPrefix(hrefPrefix) else { return nil }
    let rest = href.dropFirst(hrefPrefix.count)
    let pieces = rest.split(separator: "?", maxSplits: 1)
    guard pieces.count == 2 else { return nil }
    let path = pieces[0].split(separator: "/", omittingEmptySubsequences: false).compactMap { $0.removingPercentEncoding }
    guard path.count == 3 else { return nil }
    var query: [String: String] = [:]
    for pair in pieces[1].split(separator: "&") {
      let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
      guard parts.count == 2 else { continue }
      query[String(parts[0])] = parts[1].replacingOccurrences(of: "+", with: " ").removingPercentEncoding
    }
    guard let text = query["text"], !text.isEmpty, let start = query["start"].flatMap(Int.init),
      let end = query["end"].flatMap(Int.init), end > start
    else { return nil }
    return AssistantCitation(
      environmentId: path[0], threadId: path[1], messageId: path[2], text: text, start: start, end: end,
      prefix: query["prefix"] ?? "", suffix: query["suffix"] ?? "")
  }

  enum Part: Equatable {
    case text(String)
    case citation(AssistantCitation)
  }

  /// A prompt split around its quotes, in order.
  static func parts(of prompt: String) -> [Part] {
    guard prompt.contains("[Assistant quote](") else { return [.text(prompt)] }
    var parts: [Part] = []
    var rest = Substring(prompt)
    while let open = rest.range(of: "[Assistant quote](\(hrefPrefix)") {
      guard let close = rest[open.upperBound...].firstIndex(of: ")") else { break }
      let href = String(rest[rest.index(open.lowerBound, offsetBy: "[Assistant quote](".count)..<close])
      guard let citation = parse(href) else {
        parts.append(.text(String(rest[..<rest.index(after: close)])))
        rest = rest[rest.index(after: close)...]
        continue
      }
      if open.lowerBound > rest.startIndex { parts.append(.text(String(rest[..<open.lowerBound]))) }
      parts.append(.citation(citation))
      rest = rest[rest.index(after: close)...]
    }
    if !rest.isEmpty { parts.append(.text(String(rest))) }
    return parts
  }

  /// The prompt with each quote as its label, for previews.
  static func plain(_ prompt: String) -> String {
    parts(of: prompt).map {
      switch $0 {
      case .text(let text): text
      case .citation(let citation): "“\(citation.label)”"
      }
    }.joined()
  }

  // encodeURIComponent, plus !'()* as the web escapes them.
  private static let pathAllowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.~")
  // URLSearchParams: form encoding, with spaces as `+`.
  private static let formAllowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789*-._ ")

  private static func encode(_ value: String, allowed: CharacterSet) -> String {
    value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
  }

  private static func formEncode(_ value: String) -> String {
    encode(value, allowed: formAllowed).replacingOccurrences(of: " ", with: "+")
  }
}

extension Notification.Name {
  /// Carries an `AssistantCitation` from the transcript's Cite button to the composer.
  static let composerCite = Notification.Name("T3ComposerCite")
}
