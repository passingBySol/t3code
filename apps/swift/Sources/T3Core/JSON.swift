import Foundation

/// Wire values stay untyped so every field round-trips, including ones this
/// client does not know yet. Reducers read the few fields they need.
public enum JSON: Equatable, Sendable {
  case null
  case bool(Bool)
  case number(Double)
  case string(String)
  case array([JSON])
  case object([String: JSON])

  public subscript(key: String) -> JSON? {
    if case .object(let fields) = self { return fields[key] }
    return nil
  }

  public var string: String? {
    if case .string(let value) = self { return value }
    return nil
  }

  public var number: Double? {
    if case .number(let value) = self { return value }
    return nil
  }

  public var int: Int? { number.map { Int($0) } }

  public var bool: Bool? {
    if case .bool(let value) = self { return value }
    return nil
  }

  public var array: [JSON]? {
    if case .array(let value) = self { return value }
    return nil
  }

  public var object: [String: JSON]? {
    if case .object(let value) = self { return value }
    return nil
  }

  public var isNull: Bool { self == .null }

  /// The entity id that the TS reducers compare with `===`.
  public var id: String? { self["id"]?.string }

  public func setting(_ key: String, _ value: JSON?) -> JSON {
    guard case .object(var fields) = self else { return self }
    fields[key] = value
    return .object(fields)
  }
}

// MARK: - Parsing

public enum JSONError: Error {
  case invalid
}

extension JSON {
  public static func parse(_ data: Data) throws -> JSON {
    do {
      return JSON(foundation: try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]))
    } catch {
      // JSON.stringify writes lone surrogates (binary command output) as `\udXXX`
      // escapes, which Foundation rejects. Swift strings cannot hold them anyway.
      guard let repaired = replacingLoneSurrogateEscapes(data) else { throw error }
      return JSON(foundation: try JSONSerialization.jsonObject(with: repaired, options: [.fragmentsAllowed]))
    }
  }

  /// Rewrites unpaired `\uD800`–`\uDFFF` escapes to `\uFFFD`; nil when there are none.
  static func replacingLoneSurrogateEscapes(_ data: Data) -> Data? {
    let bytes = [UInt8](data)
    func surrogate(at index: Int) -> UInt16? {
      guard index + 5 < bytes.count, bytes[index] == 0x5c, bytes[index + 1] == 0x75,
        let value = UInt16(String(decoding: bytes[(index + 2)...(index + 5)], as: UTF8.self), radix: 16),
        value >= 0xd800, value <= 0xdfff
      else { return nil }
      return value
    }
    var output: [UInt8] = []
    output.reserveCapacity(bytes.count)
    var changed = false
    var index = 0
    while index < bytes.count {
      if bytes[index] == 0x5c, index + 1 < bytes.count {
        // An escaped backslash is never the start of a \u escape.
        if bytes[index + 1] == 0x5c {
          output += [0x5c, 0x5c]
          index += 2
          continue
        }
        if let value = surrogate(at: index) {
          if value < 0xdc00, let low = surrogate(at: index + 6), low >= 0xdc00 {
            output += bytes[index..<(index + 12)]
            index += 12
          } else {
            output += Array("\\ufffd".utf8)
            changed = true
            index += 6
          }
          continue
        }
      }
      output.append(bytes[index])
      index += 1
    }
    return changed ? Data(output) : nil
  }

  public static func parse(_ text: String) throws -> JSON {
    try parse(Data(text.utf8))
  }

  /// JSONSerialization's strings are bridged NSStrings, which Swift hashes
  /// and compares a character at a time through CoreFoundation; a streaming
  /// reply's text is hashed and compared on every update. Copy them native once.
  private static func native(_ string: String) -> String {
    var copy = string
    copy.makeContiguousUTF8()
    return copy
  }

  init(foundation value: Any) {
    switch value {
    case let dictionary as [String: Any]:
      var fields: [String: JSON] = [:]
      fields.reserveCapacity(dictionary.count)
      for (key, child) in dictionary { fields[Self.native(key)] = JSON(foundation: child) }
      self = .object(fields)
    case let array as [Any]:
      self = .array(array.map(JSON.init(foundation:)))
    case let string as String:
      self = .string(Self.native(string))
    case let number as NSNumber:
      // JSONSerialization boxes booleans as NSNumber too.
      if CFGetTypeID(number) == CFBooleanGetTypeID() {
        self = .bool(number.boolValue)
      } else {
        self = .number(number.doubleValue)
      }
    default:
      self = .null
    }
  }
}

// MARK: - Serialization

extension JSON {
  /// Sorted keys so TS and Swift outputs compare byte for byte.
  public func serialized(sortedKeys: Bool = false) -> String {
    var output = ""
    write(into: &output, sortedKeys: sortedKeys)
    return output
  }

  public func data() -> Data { Data(serialized().utf8) }

  private func write(into output: inout String, sortedKeys: Bool) {
    switch self {
    case .null: output += "null"
    case .bool(let value): output += value ? "true" : "false"
    case .number(let value): output += JSON.format(value)
    case .string(let value): JSON.writeString(value, into: &output)
    case .array(let values):
      output += "["
      for (index, value) in values.enumerated() {
        if index > 0 { output += "," }
        value.write(into: &output, sortedKeys: sortedKeys)
      }
      output += "]"
    case .object(let fields):
      output += "{"
      let keys = sortedKeys ? fields.keys.sorted() : Array(fields.keys)
      for (index, key) in keys.enumerated() {
        if index > 0 { output += "," }
        JSON.writeString(key, into: &output)
        output += ":"
        fields[key]!.write(into: &output, sortedKeys: sortedKeys)
      }
      output += "}"
    }
  }

  public static func format(_ value: Double) -> String {
    if value.rounded() == value, abs(value) < 1e15 { return String(Int64(value)) }
    return String(value)
  }

  static func writeString(_ value: String, into output: inout String) {
    output += "\""
    for scalar in value.unicodeScalars {
      switch scalar {
      case "\"": output += "\\\""
      case "\\": output += "\\\\"
      case "\n": output += "\\n"
      case "\r": output += "\\r"
      case "\t": output += "\\t"
      case "\u{08}": output += "\\b"
      case "\u{0C}": output += "\\f"
      default:
        if scalar.value < 0x20 {
          output += String(format: "\\u%04x", scalar.value)
        } else {
          output.unicodeScalars.append(scalar)
        }
      }
    }
    output += "\""
  }
}

extension JSON: ExpressibleByStringLiteral, ExpressibleByBooleanLiteral, ExpressibleByIntegerLiteral,
  ExpressibleByDictionaryLiteral, ExpressibleByArrayLiteral
{
  public init(stringLiteral value: String) { self = .string(value) }
  public init(booleanLiteral value: Bool) { self = .bool(value) }
  public init(integerLiteral value: Int) { self = .number(Double(value)) }
  public init(dictionaryLiteral elements: (String, JSON)...) {
    self = .object(Dictionary(elements, uniquingKeysWith: { $1 }))
  }
  public init(arrayLiteral elements: JSON...) { self = .array(elements) }
}
