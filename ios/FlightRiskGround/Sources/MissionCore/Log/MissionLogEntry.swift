// One mission log entry as the reducer emits it and the writer receives it (spec.md section 7).

/// A value in a log entry's data. The writer keeps only the types its kind table allows (`L-KINDS`), so a value of
/// another type, such as a floating-point number, is representable here but never written.
public enum MissionLogValue: Equatable, Sendable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case list([MissionLogValue])

    /// An optional integer: the integer, or null.
    public static func optional(_ value: Int?) -> MissionLogValue {
        value.map { .int($0) } ?? .null
    }

    /// An optional string: the string, or null.
    public static func optional(_ value: String?) -> MissionLogValue {
        value.map { .string($0) } ?? .null
    }

    /// A list of strings.
    public static func strings(_ values: [String]) -> MissionLogValue {
        .list(values.map { .string($0) })
    }
}

/// A log entry without its time and sequence number, which the writer stamps (`L-FORMAT`).
public struct MissionLogEntry: Equatable, Sendable {
    /// One of the kinds of `MissionLogKinds.fields`; the writer ignores any other kind.
    public let kind: String
    /// The drone id, or nil for a mission-wide entry.
    public let drone: String?
    public let data: [String: MissionLogValue]

    public init(kind: String, drone: String?, data: [String: MissionLogValue]) {
        self.kind = kind
        self.drone = drone
        self.data = data
    }
}
