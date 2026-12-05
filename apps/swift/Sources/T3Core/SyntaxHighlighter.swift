import Foundation

/// A single-pass tokenizer for fenced code in chat. The web highlights with
/// Shiki's TextMate grammars; a native app re-rendering streamed rows can't
/// afford a grammar engine per block, so this keeps to what a reader notices:
/// keywords, strings, comments, numbers, types, calls, and a few
/// language-shaped extras (diff lines, JSON keys, markup tags, CSS properties).
public enum SyntaxHighlighter {
  public enum Kind: Sendable {
    case plain, keyword, string, comment, number, type, function, property, tag, variable, added, removed, meta
  }

  /// Consecutive spans covering the whole code, by UTF-8 end offset.
  public struct Span: Equatable, Sendable {
    public let kind: Kind
    public let end: Int
  }

  /// Nil for a language with no grammar here; the block renders plain.
  public static func highlight(_ code: String, language: String) -> [Span]? {
    guard let grammar = Grammar.named(language) else { return nil }
    var scanner = Scanner(bytes: Array(code.utf8), grammar: grammar)
    switch grammar.mode {
    case .diff: scanner.diff()
    case .markup: scanner.markup()
    case .css: scanner.css()
    case .code: scanner.code()
    }
    return scanner.spans
  }

  struct Grammar {
    enum Mode { case code, diff, markup, css }
    var mode = Mode.code
    var keywords: Set<String> = []
    var constants: Set<String> = ["true", "false", "null"]
    var lineComments: [String] = ["//"]
    var blockComment: (open: String, close: String)? = ("/*", "*/")
    var quotes: Set<UInt8> = [UInt8(ascii: "\""), UInt8(ascii: "'")]
    /// Quotes whose strings may span lines (template literals, raw strings).
    var multilineQuotes: Set<UInt8> = []
    var tripleQuotes = false
    var caseInsensitive = false
    /// `$name` and `${name}` (shell).
    var dollarVariables = false
    /// `@name` attributes and decorators.
    var attributes = false
    /// Rust's `'a` lifetimes are not character literals.
    var lifetimes = false
    /// A string followed by `:` is a key (JSON).
    var stringKeys = false
    /// `key:` at the start of a line is a key (YAML).
    var lineKeys = false

    static func named(_ language: String) -> Grammar? {
      switch language {
      case "swift":
        return Grammar(
          keywords: words(
            "associatedtype actor any async await break case catch class continue default defer deinit do else enum extension fallthrough fileprivate final for func guard if import in indirect init inout internal is let lazy mutating nonisolated nonmutating open operator override private protocol public repeat rethrows return self Self some static struct subscript super switch throw throws try typealias var weak where while consuming borrowing sending"
          ),
          constants: ["true", "false", "nil"], tripleQuotes: true, attributes: true)
      case "ts", "typescript", "tsx", "js", "javascript", "jsx", "mjs", "cjs", "mts", "cts":
        return Grammar(
          keywords: words(
            "abstract as async await break case catch class const continue debugger declare default delete do else enum export extends finally for from function get if implements import in infer instanceof interface keyof let namespace new of private protected public readonly return satisfies set static super switch this throw try type typeof var void while with yield"
          ),
          constants: ["true", "false", "null", "undefined", "NaN", "Infinity"],
          quotes: [UInt8(ascii: "\""), UInt8(ascii: "'"), UInt8(ascii: "`")], multilineQuotes: [UInt8(ascii: "`")],
          attributes: true)
      case "py", "python", "python3":
        return Grammar(
          keywords: words(
            "and as assert async await break class continue def del elif else except finally for from global if import in is lambda match case nonlocal not or pass raise return try while with yield self"
          ),
          constants: ["True", "False", "None"], lineComments: ["#"], blockComment: nil, tripleQuotes: true,
          attributes: true)
      case "sh", "bash", "zsh", "shell", "console", "shellscript", "fish":
        return Grammar(
          keywords: words(
            "if then else elif fi for while until do done case esac in function return local export readonly declare unset source exit break continue select time"
          ),
          constants: [], lineComments: ["#"], blockComment: nil, dollarVariables: true)
      case "json", "jsonc", "json5":
        return Grammar(quotes: [UInt8(ascii: "\"")], stringKeys: true)
      case "go", "golang":
        return Grammar(
          keywords: words(
            "break case chan const continue default defer else fallthrough for func go goto if import interface map package range return select struct switch type var"
          ),
          constants: ["true", "false", "nil", "iota"],
          quotes: [UInt8(ascii: "\""), UInt8(ascii: "'"), UInt8(ascii: "`")], multilineQuotes: [UInt8(ascii: "`")])
      case "rs", "rust":
        return Grammar(
          keywords: words(
            "as async await break const continue crate dyn else enum extern fn for if impl in let loop match mod move mut pub ref return self Self static struct super trait type unsafe use where while"
          ),
          constants: ["true", "false", "None", "Some", "Ok", "Err"], lifetimes: true)
      case "c", "h", "cpp", "c++", "cc", "hpp", "cxx", "objc", "objective-c":
        return Grammar(
          keywords: words(
            "auto break case catch class const constexpr continue default delete do else enum explicit extern for friend goto if inline namespace new noexcept operator private protected public register return sizeof static struct switch template this throw try typedef typename union using virtual volatile while #include #define #ifdef #ifndef #endif #if #else #pragma"
          ),
          constants: ["true", "false", "NULL", "nullptr"])
      case "java", "kotlin", "kt", "kts", "cs", "csharp", "c#":
        return Grammar(
          keywords: words(
            "abstract as break case catch class const continue default do else enum extends final finally for fun if implements import in interface is internal namespace new object open override package private protected public return sealed static super switch this throw throws try typealias using val var void when while"
          ),
          constants: ["true", "false", "null"], attributes: true)
      case "sql", "postgres", "postgresql", "mysql", "sqlite":
        return Grammar(
          keywords: words(
            "select from where and or not insert into values update set delete create table index view drop alter add column primary key foreign references join left right inner outer full cross on as group by order having limit offset union all distinct case when then else end begin commit rollback transaction if exists in is like between returning with default constraint unique check asc desc"
          ),
          constants: ["true", "false", "null"], lineComments: ["--"], caseInsensitive: true)
      case "yaml", "yml":
        return Grammar(
          constants: ["true", "false", "null", "yes", "no", "on", "off", "~"], lineComments: ["#"],
          blockComment: nil, lineKeys: true)
      case "toml", "ini":
        return Grammar(lineComments: ["#", ";"], blockComment: nil, lineKeys: true)
      case "diff", "patch":
        return Grammar(mode: .diff)
      case "html", "xml", "svg", "vue", "svelte", "xhtml", "plist":
        return Grammar(mode: .markup)
      case "css", "scss", "less":
        return Grammar(mode: .css)
      default:
        return nil
      }
    }

    private static func words(_ list: String) -> Set<String> { Set(list.split(separator: " ").map(String.init)) }
  }

  struct Scanner {
    let bytes: [UInt8]
    let grammar: Grammar
    var spans: [Span] = []
    var index = 0

    init(bytes: [UInt8], grammar: Grammar) {
      self.bytes = bytes
      self.grammar = grammar
    }

    mutating func emit(_ kind: Kind, to end: Int) {
      guard end > (spans.last?.end ?? 0) else { return }
      if let last = spans.last, last.kind == kind {
        spans[spans.count - 1] = Span(kind: kind, end: end)
      } else {
        spans.append(Span(kind: kind, end: end))
      }
    }

    func at(_ offset: Int) -> UInt8 { offset < bytes.count ? bytes[offset] : 0 }

    func starts(_ token: String, at offset: Int) -> Bool {
      let utf8 = token.utf8
      guard offset + utf8.count <= bytes.count else { return false }
      return zip(bytes[offset...], utf8).allSatisfy { $0 == $1 }
    }

    func lineEnd(from offset: Int) -> Int { bytes[offset...].firstIndex(of: newline) ?? bytes.count }

    // MARK: Code

    mutating func code() {
      var lineStart = true
      while index < bytes.count {
        let byte = bytes[index]
        if lineStart, grammar.lineKeys, lineKey() { lineStart = false; continue }
        lineStart = byte == newline
        if byte == newline || byte == space || byte == tab {
          index += 1
          emit(.plain, to: index)
        } else if let comment = grammar.lineComments.first(where: { starts($0, at: index) }),
          comment != "#" || index == 0 || isSpace(at(index - 1)) || at(index - 1) == newline
        {
          index = lineEnd(from: index)
          emit(.comment, to: index)
        } else if let block = grammar.blockComment, starts(block.open, at: index) {
          index = find(block.close, from: index + block.open.utf8.count).map { $0 + block.close.utf8.count } ?? bytes.count
          emit(.comment, to: index)
        } else if grammar.lifetimes, byte == quote1, isIdentifierStart(at(index + 1)), at(index + 2) != quote1 {
          index += 1
          while isIdentifier(at(index)) { index += 1 }
          emit(.type, to: index)
        } else if grammar.quotes.contains(byte) {
          string(byte)
        } else if isDigit(byte) {
          while isIdentifier(at(index)) || (at(index) == dot && isDigit(at(index + 1))) { index += 1 }
          emit(.number, to: index)
        } else if grammar.dollarVariables, byte == dollar {
          variable()
        } else if grammar.attributes, byte == atSign, isIdentifierStart(at(index + 1)) {
          index += 1
          while isIdentifier(at(index)) || at(index) == dot { index += 1 }
          emit(.function, to: index)
        } else if isIdentifierStart(byte) || (byte == hash && isIdentifierStart(at(index + 1))) {
          identifier()
        } else {
          index += 1
          emit(.plain, to: index)
        }
      }
    }

    mutating func identifier() {
      let start = index
      index += 1
      while isIdentifier(at(index)) { index += 1 }
      var word = String(decoding: bytes[start..<index], as: UTF8.self)
      if grammar.caseInsensitive { word = word.lowercased() }
      let kind: Kind
      if grammar.keywords.contains(word) {
        kind = .keyword
      } else if grammar.constants.contains(word) {
        kind = .number
      } else if bytes[start] == hash {
        index = start + 1
        kind = .plain
      } else if at(index) == openParen {
        kind = .function
      } else if isUpper(bytes[start]) {
        kind = .type
      } else {
        kind = .plain
      }
      emit(kind, to: index)
    }

    mutating func string(_ quote: UInt8) {
      let triple = grammar.tripleQuotes && at(index + 1) == quote && at(index + 2) == quote
      let multiline = triple || grammar.multilineQuotes.contains(quote)
      index += triple ? 3 : 1
      while index < bytes.count {
        let byte = bytes[index]
        if byte == backslash {
          index += 2
          continue
        }
        if byte == newline && !multiline { break }
        index += 1
        if byte == quote, !triple || (at(index) == quote && at(index + 1) == quote) {
          if triple { index += 2 }
          break
        }
      }
      index = min(index, bytes.count)
      var kind = Kind.string
      if grammar.stringKeys {
        var next = index
        while next < bytes.count, isSpace(bytes[next]) { next += 1 }
        if at(next) == colon { kind = .property }
      }
      emit(kind, to: index)
    }

    mutating func variable() {
      index += 1
      if at(index) == openBrace {
        index = (bytes[index...].firstIndex(of: closeBrace) ?? bytes.count - 1) + 1
      } else if isIdentifierStart(at(index)) {
        while isIdentifier(at(index)) { index += 1 }
      } else if at(index) != 0, !isSpace(at(index)) {
        index += 1
      }
      emit(.variable, to: index)
    }

    /// YAML `key:` / `- key:` and TOML `key =` at a line start.
    mutating func lineKey() -> Bool {
      var cursor = index
      while isSpace(at(cursor)) || (at(cursor) == dash && at(cursor + 1) == space) { cursor += 1 }
      let keyStart = cursor
      while cursor < bytes.count, ![colon, equals, newline, hash].contains(bytes[cursor]) { cursor += 1 }
      guard cursor > keyStart, at(cursor) == colon || at(cursor) == equals,
        at(cursor) == equals || isSpace(at(cursor + 1)) || at(cursor + 1) == 0
      else { return false }
      emit(.plain, to: keyStart)
      var keyEnd = cursor
      while keyEnd > keyStart, isSpace(bytes[keyEnd - 1]) { keyEnd -= 1 }
      emit(.property, to: keyEnd)
      index = cursor
      return true
    }

    func find(_ token: String, from offset: Int) -> Int? {
      var cursor = offset
      while cursor < bytes.count {
        if starts(token, at: cursor) { return cursor }
        cursor += 1
      }
      return nil
    }

    // MARK: Diff

    mutating func diff() {
      while index < bytes.count {
        let end = min(lineEnd(from: index) + 1, bytes.count)
        let kind: Kind
        if starts("+++", at: index) || starts("---", at: index) || starts("diff ", at: index)
          || starts("index ", at: index)
        {
          kind = .meta
        } else if bytes[index] == plus {
          kind = .added
        } else if bytes[index] == dash {
          kind = .removed
        } else if starts("@@", at: index) {
          kind = .number
        } else {
          kind = .plain
        }
        index = end
        emit(kind, to: end)
      }
    }

    // MARK: Markup

    mutating func markup() {
      while index < bytes.count {
        if starts("<!--", at: index) {
          index = find("-->", from: index + 4).map { $0 + 3 } ?? bytes.count
          emit(.comment, to: index)
        } else if bytes[index] == lessThan, at(index + 1) == slash || at(index + 1) == bang
          || isIdentifierStart(at(index + 1))
        {
          tag()
        } else if bytes[index] == ampersand {
          let end = bytes[index...].prefix(12).firstIndex(of: semicolon)
          index = end.map { $0 + 1 } ?? index + 1
          emit(end == nil ? .plain : .number, to: index)
        } else {
          index += 1
          emit(.plain, to: index)
        }
      }
    }

    mutating func tag() {
      index += 1
      emit(.plain, to: index)
      if at(index) == slash || at(index) == bang || at(index) == question {
        index += 1
        emit(.plain, to: index)
      }
      while isIdentifier(at(index)) || at(index) == dash || at(index) == colon || at(index) == dot { index += 1 }
      emit(.tag, to: index)
      while index < bytes.count, bytes[index] != greaterThan {
        let byte = bytes[index]
        if byte == quote1 || byte == quote2 {
          index = (bytes[(index + 1)...].firstIndex(of: byte) ?? bytes.count - 1) + 1
          emit(.string, to: index)
        } else if isIdentifierStart(byte) {
          while isIdentifier(at(index)) || at(index) == dash || at(index) == colon { index += 1 }
          emit(.property, to: index)
        } else {
          index += 1
          emit(.plain, to: index)
        }
      }
      index = min(index + 1, bytes.count)
      emit(.plain, to: index)
    }

    // MARK: CSS

    mutating func css() {
      var depth = 0
      while index < bytes.count {
        let byte = bytes[index]
        if starts("/*", at: index) {
          index = find("*/", from: index + 2).map { $0 + 2 } ?? bytes.count
          emit(.comment, to: index)
        } else if starts("//", at: index) {
          index = lineEnd(from: index)
          emit(.comment, to: index)
        } else if byte == quote1 || byte == quote2 {
          index = (bytes[(index + 1)...].firstIndex(of: byte) ?? bytes.count - 1) + 1
          emit(.string, to: index)
        } else if byte == atSign, isIdentifierStart(at(index + 1)) {
          index += 1
          while isIdentifier(at(index)) || at(index) == dash { index += 1 }
          emit(.keyword, to: index)
        } else if byte == openBrace || byte == closeBrace {
          depth = max(0, depth + (byte == openBrace ? 1 : -1))
          index += 1
          emit(.plain, to: index)
        } else if isDigit(byte) || (byte == hash && depth > 0) {
          index += 1
          while isIdentifier(at(index)) || at(index) == dot || at(index) == percent { index += 1 }
          emit(.number, to: index)
        } else if isIdentifierStart(byte) || byte == dash || ((byte == dot || byte == hash) && depth == 0) {
          let start = index
          index += 1
          while isIdentifier(at(index)) || at(index) == dash { index += 1 }
          var next = index
          while isSpace(at(next)) { next += 1 }
          let kind: Kind
          if depth > 0, at(next) == colon {
            kind = .property
          } else if depth > 0 {
            kind = at(index) == openParen ? .function : .plain
          } else {
            kind = bytes[start] == dot || bytes[start] == hash ? .type : .tag
          }
          emit(kind, to: index)
        } else {
          index += 1
          emit(.plain, to: index)
        }
      }
    }
  }
}

private let newline = UInt8(ascii: "\n"), space = UInt8(ascii: " "), tab = UInt8(ascii: "\t")
private let quote1 = UInt8(ascii: "'"), quote2 = UInt8(ascii: "\""), backslash = UInt8(ascii: "\\")
private let dot = UInt8(ascii: "."), dollar = UInt8(ascii: "$"), atSign = UInt8(ascii: "@"), hash = UInt8(ascii: "#")
private let colon = UInt8(ascii: ":"), equals = UInt8(ascii: "="), dash = UInt8(ascii: "-"), plus = UInt8(ascii: "+")
private let openParen = UInt8(ascii: "("), openBrace = UInt8(ascii: "{"), closeBrace = UInt8(ascii: "}")
private let lessThan = UInt8(ascii: "<"), greaterThan = UInt8(ascii: ">")
private let slash = UInt8(ascii: "/"), bang = UInt8(ascii: "!"), question = UInt8(ascii: "?")
private let ampersand = UInt8(ascii: "&"), semicolon = UInt8(ascii: ";"), percent = UInt8(ascii: "%")

private func isSpace(_ byte: UInt8) -> Bool { byte == space || byte == tab }
private func isDigit(_ byte: UInt8) -> Bool { byte >= 48 && byte <= 57 }
private func isUpper(_ byte: UInt8) -> Bool { byte >= 65 && byte <= 90 }
private func isIdentifierStart(_ byte: UInt8) -> Bool {
  isUpper(byte) || (byte >= 97 && byte <= 122) || byte == UInt8(ascii: "_") || byte >= 0x80
}
private func isIdentifier(_ byte: UInt8) -> Bool { isIdentifierStart(byte) || isDigit(byte) }
