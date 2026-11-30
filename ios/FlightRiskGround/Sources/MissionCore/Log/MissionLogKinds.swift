// The mission log's kinds, their fields and the privacy limits (spec.md section 7, `L-KINDS` and `L-PRIVACY`).
// The table equals the `kinds` and `limits` of tests/fixtures/mission_core/log_vectors.json; a test pins that.

/// The value type a log field must have to be written. The raw values are the names `log_vectors.json` uses.
public enum MissionLogFieldType: String, Equatable, Sendable, CaseIterable {
    case int = "int"
    case optionalInt = "int?"
    case bool = "bool"
    case string = "str"
    case optionalString = "str?"
    case strings = "str[]"
    /// A string, an integer, a boolean or null.
    case scalar = "scalar"
}

public enum MissionLogKinds {
    /// Strings are cut to this many code points (`L-PRIVACY`).
    public static let maxString = 64
    /// Lists are cut to this many items (`L-PRIVACY`).
    public static let maxList = 16
    /// The newest this many mission files are kept (`L-RETENTION`).
    public static let keepFiles = 20

    /// Every kind and the fields it may carry. A field that is not listed for its kind is dropped, and an entry of a
    /// kind that is not listed writes nothing. No kind carries an image, an embedding, a target photo or a key.
    public static let fields: [String: [String: MissionLogFieldType]] = [
        "plan": ["drones": .int, "cap_ack": .bool],
        "preflight": ["ok": .bool, "problems": .strings],
        "nondefault": ["param": .string, "value": .scalar],
        "cap_ack": ["text_version": .string, "airframe_max_cm": .int],
        "floor_change": ["from_pct": .int, "to_pct": .int],
        "takeoff": ["slot_cm": .int],
        "lane": ["lane": .int],
        "hold": ["cause": .string],
        "resume": [:],
        "alert": ["score_pm": .int, "lat_e7": .optionalInt, "lon_e7": .optionalInt],
        "found": ["lat_e7": .optionalInt, "lon_e7": .optionalInt],
        "return": ["cause": .string],
        "land": ["cause": .string, "landed": .bool],
        "land_all": ["drones": .int],
        "link": ["up": .bool],
        "external": ["mode": .optionalString],
        "battery": ["pct": .optionalInt],
        "fence": ["x_cm": .optionalInt, "y_cm": .optionalInt],
        "done": ["landed": .int],
    ]
}
