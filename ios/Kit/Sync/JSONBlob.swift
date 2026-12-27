import Foundation

/// Any JSON, so a blob of it (a photo's metadata) can ride inside a typed payload as real
/// JSON instead of a quoted string.
nonisolated enum JSONBlob: Codable, Sendable, Equatable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONBlob])
    case object([String: JSONBlob])

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let v = try? c.decode(Bool.self) { self = .bool(v) }
        else if let v = try? c.decode(Double.self) { self = .number(v) }
        else if let v = try? c.decode(String.self) { self = .string(v) }
        else if let v = try? c.decode([JSONBlob].self) { self = .array(v) }
        else { self = .object(try c.decode([String: JSONBlob].self)) }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let v): try c.encode(v)
        case .number(let v): try c.encode(v)
        case .string(let v): try c.encode(v)
        case .array(let v): try c.encode(v)
        case .object(let v): try c.encode(v)
        }
    }

    /// Parses JSON text; nil if it isn't JSON.
    init?(text: String) {
        guard let v = try? JSONDecoder().decode(JSONBlob.self, from: Data(text.utf8)) else { return nil }
        self = v
    }

    /// Back to JSON text, keys sorted so the same value always reads the same.
    var text: String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(self)).map { String(decoding: $0, as: UTF8.self) }
    }
}
