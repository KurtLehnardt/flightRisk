// The mission log line writer (spec.md section 7, `L-FORMAT`, `L-KINDS` and `L-PRIVACY`), pinned by
// tests/fixtures/mission_core/log_vectors.json `lines`. It formats lines and counts them; it does no I/O.

/// Formats the JSON Lines of one mission's log. Each written line takes the next `seq`, from 0.
public struct MissionLogWriter: Sendable {
    public let mission: String
    /// The `seq` of the next written line.
    public private(set) var nextSeq: Int

    public init(mission: String, nextSeq: Int = 0) {
        self.mission = mission
        self.nextSeq = nextSeq
    }

    /// The line for `entry` at wall-clock time `t` (milliseconds since the epoch), ending in a newline, or nil when
    /// the kind is unknown. An unknown kind uses no `seq`.
    public mutating func line(t: Int64, entry: MissionLogEntry) -> String? {
        line(t: t, kind: entry.kind, drone: entry.drone, data: entry.data)
    }

    /// The line for one entry given by its parts; see `line(t:entry:)`.
    public mutating func line(t: Int64, kind: String, drone: String?, data: [String: MissionLogValue]) -> String? {
        guard let allowed = MissionLogKinds.fields[kind] else { return nil }
        var body: [String] = []
        for key in data.keys.sorted(by: MissionLogText.codePointLess) {
            guard let type = allowed[key], let value = data[key], let kept = Self.kept(value, as: type) else {
                continue
            }
            body.append(MissionLogText.quoted(key) + ":" + kept)
        }
        let droneText = drone.map { MissionLogText.quoted(MissionLogText.cut($0)) } ?? "null"
        let text = "{\"v\":1,\"t\":\(t),\"mission\":\(MissionLogText.quoted(mission)),\"seq\":\(nextSeq),"
            + "\"kind\":\(MissionLogText.quoted(kind)),\"drone\":\(droneText),\"data\":{\(body.joined(separator: ","))}}\n"
        nextSeq += 1
        return text
    }

    /// The JSON text of `value` when it has the field's type, cut to the privacy limits; nil drops the field.
    static func kept(_ value: MissionLogValue, as type: MissionLogFieldType) -> String? {
        switch (type, value) {
        case (.int, .int(let number)), (.optionalInt, .int(let number)), (.scalar, .int(let number)):
            return String(number)
        case (.optionalInt, .null), (.optionalString, .null), (.scalar, .null):
            return "null"
        case (.bool, .bool(let flag)), (.scalar, .bool(let flag)):
            return flag ? "true" : "false"
        case (.string, .string(let text)), (.optionalString, .string(let text)), (.scalar, .string(let text)):
            return MissionLogText.quoted(MissionLogText.cut(text))
        case (.strings, .list(let items)):
            var texts: [String] = []
            for item in items {
                guard case .string(let text) = item else { return nil }
                texts.append(text)
            }
            let kept = texts.prefix(MissionLogKinds.maxList).map { MissionLogText.quoted(MissionLogText.cut($0)) }
            return "[" + kept.joined(separator: ",") + "]"
        default:
            return nil
        }
    }
}

/// The string rules of `L-FORMAT` and `L-PRIVACY`.
enum MissionLogText {
    /// `text` cut to `MissionLogKinds.maxString` code points.
    static func cut(_ text: String) -> String {
        let scalars = text.unicodeScalars
        guard scalars.count > MissionLogKinds.maxString else { return text }
        var view = String.UnicodeScalarView()
        view.append(contentsOf: scalars.prefix(MissionLogKinds.maxString))
        return String(view)
    }

    /// `text` as a JSON string: `"` and `\` escaped with a backslash, newline, carriage return and tab as `\n`, `\r`
    /// and `\t`, other code points below U+0020 as `\u00xx` in lowercase hex, and everything else raw.
    static func quoted(_ text: String) -> String {
        var out = String.UnicodeScalarView()
        out.append("\"")
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": out.append(contentsOf: "\\\"".unicodeScalars)
            case "\\": out.append(contentsOf: "\\\\".unicodeScalars)
            case "\n": out.append(contentsOf: "\\n".unicodeScalars)
            case "\r": out.append(contentsOf: "\\r".unicodeScalars)
            case "\t": out.append(contentsOf: "\\t".unicodeScalars)
            default:
                if scalar.value < 0x20 {
                    let hex = String(scalar.value, radix: 16, uppercase: false)
                    out.append(contentsOf: ("\\u" + String(repeating: "0", count: 4 - hex.count) + hex).unicodeScalars)
                } else {
                    out.append(scalar)
                }
            }
        }
        out.append("\"")
        return String(out)
    }

    /// Orders strings by code point, as the spec sorts data keys and file names.
    static func codePointLess(_ a: String, _ b: String) -> Bool {
        a.unicodeScalars.lexicographicallyPrecedes(b.unicodeScalars) { $0.value < $1.value }
    }
}
