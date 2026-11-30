/// The two plan scales, named as the reference's envelope profiles.
public enum Environments {
    public static let room = "room"
    public static let field = "field"

    /// The registry profile column whose values a scale uses (`safety._registry_profile`).
    public static func profileOf(_ environment: String) throws -> String {
        switch environment {
        case room: return PhoneParams.profileTello
        case field: return PhoneParams.profileGeneric
        default: throw refusal("environment_unknown")
        }
    }

    /// The scale a unit flies, from the profile its adapter declares.
    public static func environmentOf(_ profile: String) throws -> String {
        switch profile {
        case PhoneParams.profileTello: return room
        case PhoneParams.profileGeneric: return field
        default: throw refusal("profile_unknown", subject: profile)
        }
    }
}

/// Registry reads for the planner. Every number comes from the generated `PhoneParams`.
enum PlanParams {
    private static func row(_ id: String) -> ParamRow {
        guard let r = PhoneParams.rowsById[id] else { preconditionFailure("PhoneParams has no row \(id)") }
        return r
    }

    static func num(_ id: String, _ profile: String) -> Double {
        if case .num(let v)? = row(id).defaults[profile] { return v }
        preconditionFailure("registry row \(id) has no number for \(profile)")
    }

    static func nums(_ id: String, _ profile: String) -> [Double] {
        if case .nums(let v)? = row(id).defaults[profile] { return v }
        preconditionFailure("registry row \(id) has no number list for \(profile)")
    }

    static func bound(_ id: String, _ profile: String) -> ParamBound {
        guard let b = row(id).bounds[profile], let bound = b else {
            preconditionFailure("registry row \(id) has no bound for \(profile)")
        }
        return bound
    }

    private static func numOrNil(_ id: String, _ profile: String) -> Double? {
        if case .num(let v)? = PhoneParams.rowsById[id]?.defaults[profile] { return v }
        return nil
    }

    /// The shortest single move (registry row `move.min_cm`); 20 cm in both columns if the export lacks the row.
    static func moveMinCm(_ profile: String) -> Int { Int(numOrNil("move.min_cm", profile) ?? 20.0) }

    /// The longest single move of the room scale (registry row `move.max_cm`, `tello` column); 500 cm if the export
    /// lacks the row. The coordinator segments every zone's lanes with the room move range.
    static func roomMoveMaxCm() -> Int { Int(numOrNil("move.max_cm", PhoneParams.profileTello) ?? 500.0) }
}

/// Python's `round()` on a float: half to even on the exact binary value.
func roundHalfEven(_ x: Double) -> Int { Int(x.rounded(.toNearestOrEven)) }

/// Floor division of integers, as Java's `Math.floorDiv`.
func floorDiv(_ a: Int, _ b: Int) -> Int {
    let q = a / b
    return (a % b != 0 && ((a < 0) != (b < 0))) ? q - 1 : q
}
