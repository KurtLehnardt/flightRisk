import Foundation

/// A resolved-values set the altitude limit cannot be computed from. `message` is Python's text.
public struct AltitudeLimitError: Error, Equatable, Sendable {
    public let message: String
}

/// The altitude limit and the cap-off acknowledgement (spec section 6.3): a port of `flightrisk/params/altitude.py`,
/// pinned by `altitude_vectors.json`.
///
/// The regulatory cap is on by default. With it on, the limit is the cap, or the airframe maximum when that is known
/// and lower. With it off, the limit is the airframe maximum, which must be known. The cap goes off only with an
/// acknowledgement record made for one mission. Nothing here reads a clock: the caller passes `now`.
public enum AltitudeLimit {
    public static let capId = "regulatory.altitude_cap_cm"
    public static let capOnId = "regulatory.altitude_cap_on"
    public static let airframeMaxId = "envelope.max_altitude_cm"

    /// The registry's marker for a value that is not set.
    public static let unset = "unset"
    /// The id of the acknowledgement record. The user sees only a warning, never a jurisdiction question.
    public static let ackId = "outside_faa_jurisdiction"
    /// The `by` the phone writes into its acknowledgement records.
    public static let ackByPhone = "phone"

    /// How far the acknowledgement's `at` may be ahead of `now`, for clock skew.
    public static let ackMaxFuture: TimeInterval = 5 * 60
    /// How old the acknowledgement's `at` may be, so it is never carried over from an old mission.
    public static let ackMaxAge: TimeInterval = 24 * 60 * 60

    /// The 120 m cap's upper bound for the autopilot altitude fence while the cap is on (Python's bound).
    public static let capFenceBoundM = FailsafeCheck.maxFenceAltitudeM

    private static let recordKeys: Set<String> = ["value", "ack"]
    private static let ackKeys: Set<String> = ["id", "text_version", "at", "by"]
    private static let atNotUtc =
        "the acknowledgement `at` is not an ISO 8601 time in UTC (YYYY-MM-DDTHH:MM:SS with Z or +00:00)"
    // swiftlint:disable:next line_length
    private static let atForm = try! NSRegularExpression(
        pattern: "^([0-9]{4})-([0-9]{2})-([0-9]{2})T([0-9]{2}):([0-9]{2}):([0-9]{2})(\\.[0-9]{1,6})?(Z|\\+00:00)$")

    private static func value(_ values: [String: CheckValue], _ id: String) throws -> CheckValue {
        guard let v = values[id] else { throw AltitudeLimitError(message: "\(id) is missing from the resolved values") }
        return v
    }

    private static func toInt(_ id: String, _ n: Double) throws -> Int {
        guard n.isFinite, abs(n) < 9e15 else {
            throw AltitudeLimitError(message: "\(id) is \(CheckValue.number(n).pythonRepr), not a number")
        }
        return Int(n.rounded(.towardZero))
    }

    /// The known airframe maximum in centimetres, or nil when it is unknown (null or `unset`).
    public static func airframeMaxCm(_ values: [String: CheckValue]) throws -> Int? {
        let v = try value(values, airframeMaxId)
        switch v {
        case .null: return nil
        case .string(let s) where s == unset: return nil
        case .number(let n): return try toInt(airframeMaxId, n)
        default: throw AltitudeLimitError(message: "\(airframeMaxId) is \(v.pythonRepr), not a number")
        }
    }

    /// The highest altitude in centimetres the unit may fly, from resolved values keyed by parameter id. Throws for
    /// a missing row, a value of the wrong type, and when the cap is off and the airframe maximum is unknown.
    public static func limitCm(_ values: [String: CheckValue]) throws -> Int {
        let capOnValue = try value(values, capOnId)
        guard case .bool(let capOn) = capOnValue else {
            throw AltitudeLimitError(message: "\(capOnId) is \(capOnValue.pythonRepr), not true or false")
        }
        let capValue = try value(values, capId)
        guard case .number(let capNumber) = capValue else {
            throw AltitudeLimitError(message: "\(capId) is \(capValue.pythonRepr), not a number")
        }
        let capCm = try toInt(capId, capNumber)
        let known = try airframeMaxCm(values)
        if capOn { return known.map { min(capCm, $0) } ?? capCm }
        guard let known else {
            throw AltitudeLimitError(message: "the altitude cap cannot be turned off: this unit has no known airframe maximum")
        }
        return known
    }

    /// `limitCm(_:)` over typed values: the cap switch, the cap and the airframe maximum (nil when unknown).
    public static func limitCm(capOn: Bool, capCm: Int, airframeMaxCm: Int?) throws -> Int {
        try limitCm([
            capOnId: .bool(capOn),
            capId: .number(Double(capCm)),
            airframeMaxId: airframeMaxCm.map { .number(Double($0)) } ?? .null,
        ])
    }

    /// The bound of the autopilot's altitude fence for the failsafe check, in metres: the 120 m of Python while the
    /// cap is on, and the altitude limit when it is off.
    public static func fenceBoundM(capOn: Bool, limitCm: Int) -> Double {
        capOn ? capFenceBoundM : Double(limitCm) / 100.0
    }

    /// The cap-off acknowledgement record the phone stores in a mission's plan:
    /// `{"value": false, "ack": {"id", "text_version", "at", "by": "phone"}}`, with `at` in whole UTC seconds.
    public static func capOffRecord(textVersion: String, at: Date) -> CheckValue {
        let seconds = Int64(at.timeIntervalSince1970.rounded(.down))
        let c = utcCalendar.dateComponents([.year, .month, .day, .hour, .minute, .second],
                                           from: Date(timeIntervalSince1970: TimeInterval(seconds)))
        let text = String(format: "%04d-%02d-%02dT%02d:%02d:%02dZ", c.year!, c.month!, c.day!, c.hour!, c.minute!, c.second!)
        return .object([
            "value": .bool(false),
            "ack": .object([
                "id": .string(ackId),
                "text_version": .string(textVersion),
                "at": .string(text),
                "by": .string(ackByPhone),
            ]),
        ])
    }

    /// Nil for a complete cap-off acknowledgement record, or what is wrong with it (Python's text).
    ///
    /// No key beyond those of `capOffRecord` is accepted. `at` must be no more than `ackMaxFuture` after `now` and
    /// no more than `ackMaxAge` before it.
    public static func acknowledgementProblem(_ record: CheckValue?, now: Date) -> String? {
        guard case .object(let fields)? = record else {
            return "the confirmation is not an acknowledgement record with `value` and `ack`"
        }
        let extra = fields.keys.filter { !recordKeys.contains($0) }.sorted(by: CheckValue.codePointOrder)
        if !extra.isEmpty { return "the confirmation has unknown keys \(extra.joined(separator: ", "))" }
        if fields["value"] != .bool(false) { return "the confirmation's `value` is not false" }
        guard case .object(let ack)? = fields["ack"] else { return "the confirmation has no `ack` object" }
        let extraAck = ack.keys.filter { !ackKeys.contains($0) }.sorted(by: CheckValue.codePointOrder)
        if !extraAck.isEmpty { return "the acknowledgement has unknown keys \(extraAck.joined(separator: ", "))" }
        if ack["id"] != .string(ackId) { return "the acknowledgement `id` is not \(ackId)" }
        for key in ["text_version", "by"] {
            guard case .string(let s)? = ack[key], !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return "the acknowledgement has no `\(key)`"
            }
        }
        return atProblem(ack["at"], now: now)
    }

    private static let utcCalendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()

    private static func atProblem(_ value: CheckValue?, now: Date) -> String? {
        guard case .string(let text)? = value, let at = parseUtc(text) else { return atNotUtc }
        if at > now.addingTimeInterval(ackMaxFuture) {
            return "the acknowledgement `at` \(text) is more than 5 minutes in the future"
        }
        if at < now.addingTimeInterval(-ackMaxAge) {
            return "the acknowledgement `at` \(text) is more than 24 hours old; the operator must acknowledge again"
        }
        return nil
    }

    /// The instant of an ISO 8601 time in UTC, or nil when the text is not one or names a day that does not exist.
    static func parseUtc(_ text: String) -> Date? {
        let range = NSRange(text.startIndex..., in: text)
        guard let m = atForm.firstMatch(in: text, range: range) else { return nil }
        func group(_ i: Int) -> String {
            Range(m.range(at: i), in: text).map { String(text[$0]) } ?? ""
        }
        var parts = DateComponents()
        parts.year = Int(group(1)); parts.month = Int(group(2)); parts.day = Int(group(3))
        parts.hour = Int(group(4)); parts.minute = Int(group(5)); parts.second = Int(group(6))
        guard let date = utcCalendar.date(from: parts) else { return nil }
        let back = utcCalendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        guard back.year == parts.year, back.month == parts.month, back.day == parts.day,
              back.hour == parts.hour, back.minute == parts.minute, back.second == parts.second else { return nil }
        let fraction = Double("0" + group(7)) ?? 0
        return date.addingTimeInterval(fraction)
    }
}
