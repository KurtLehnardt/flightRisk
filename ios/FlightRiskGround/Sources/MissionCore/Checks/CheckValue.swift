import Foundation

/// A loosely typed value: a resolved parameter value or a stored acknowledgement record, as JSON holds it.
///
/// The altitude limit and the cap acknowledgement take these because their inputs are stored records whose shape
/// must be checked, exactly as Python checks them.
public indirect enum CheckValue: Equatable, Sendable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case list([CheckValue])
    case object([String: CheckValue])

    /// The value as Python's `repr` writes it, for messages that quote a bad value. Whole numbers are written without
    /// a fraction, because JSON does not keep Python's distinction between `1` and `1.0`.
    public var pythonRepr: String {
        switch self {
        case .null: return "None"
        case .bool(let b): return b ? "True" : "False"
        case .number(let n):
            if n.isFinite, n == n.rounded(), abs(n) < 1e16 { return String(Int64(n)) }
            if n.isNaN { return "nan" }
            if n.isInfinite { return n < 0 ? "-inf" : "inf" }
            return "\(n)"
        case .string(let s): return Self.reprString(s)
        case .list(let items): return "[" + items.map(\.pythonRepr).joined(separator: ", ") + "]"
        case .object(let fields):
            let keys = fields.keys.sorted(by: CheckValue.codePointOrder)
            return "{" + keys.map { "\(Self.reprString($0)): \(fields[$0]!.pythonRepr)" }.joined(separator: ", ") + "}"
        }
    }

    /// Python's `repr` of a string: single quotes unless the text holds a single quote and no double quote.
    static func reprString(_ s: String) -> String {
        let quote: Character = (s.contains("'") && !s.contains("\"")) ? "\"" : "'"
        var out = String(quote)
        for scalar in s.unicodeScalars {
            switch scalar {
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default:
                if Character(scalar) == quote {
                    out += "\\\(quote)"
                } else if scalar.value < 0x20 || scalar.value == 0x7f {
                    out += String(format: "\\x%02x", scalar.value)
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        out.append(quote)
        return out
    }

    /// Orders strings by Unicode code point, as Python's `sorted` does.
    static func codePointOrder(_ a: String, _ b: String) -> Bool {
        a.unicodeScalars.map(\.value).lexicographicallyPrecedes(b.unicodeScalars.map(\.value))
    }
}
