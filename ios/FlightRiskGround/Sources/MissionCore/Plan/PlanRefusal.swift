/// Why the planner refused an input.
///
/// `id` is a stable refusal id: one of the ids of `tests/fixtures/mission_core/plan_vectors.json` (derived there from
/// the Python reference's `ValueError` text) or one of `PlanRefusal.phoneIds`. `values` are the numbers the Python
/// reference names in its message, in the same order, so a screen can word the refusal itself. `subject` names the
/// field or fields the refusal is about when the reference names them.
public struct PlanRefusal: Equatable, Sendable, Error {
    public let id: String
    public let values: [Double]
    public let subject: String?

    public init(id: String, values: [Double] = [], subject: String? = nil) {
        self.id = id
        self.values = values
        self.subject = subject
    }

    /// Refusal ids the phone adds to the reference's: a field plan needs an area and an anchor, the profile must be
    /// known, the fleet size is capped per profile, the ceiling must stay within the altitude limit, and a scale the
    /// coordinator cannot lay out is refused rather than crashing.
    public static let phoneIds: [String] = [
        "area_missing",
        "anchor_missing",
        "profile_unknown",
        "too_many_drones",
        "ceiling_above_altitude_limit",
        "coordinator_area_not_positive",
        "coordinator_strip_not_positive",
    ]
}

extension PlanRefusal: CustomStringConvertible {
    public var description: String {
        "plan refused: \(id)" + (values.isEmpty ? "" : " \(values)") + (subject.map { " (\($0))" } ?? "")
    }
}

/// Builds the error the planner functions throw, as the Python reference raises `ValueError`.
func refusal(_ id: String, _ values: Double..., subject: String? = nil) -> PlanRefusal {
    PlanRefusal(id: id, values: values, subject: subject)
}
