import Foundation

/// The autopilot failsafe check (spec section 6.1): the port of `failsafe_problems`
/// (`flightrisk/drone/autopilot.py:301-414`), pinned by `failsafe_vectors.json`.
///
/// Each autopilot's rules are data in `FailsafeCheck.rules`: the parameter names, the allowed values and the order.
/// The engine runs those steps without knowing which autopilot it checks. The adapter declares the autopilot name
/// from the HEARTBEAT; an unknown name is a problem. The check fails closed: an unreadable parameter is a problem.
public enum FailsafeCheck {
    /// One check step. Its associated values are the parameter names and limits from the rule table.
    enum Step {
        /// The fence switch must be exactly 1.
        case fenceEnabled(String)
        /// The fence type bitmask must hold the circle and the maximum-altitude bits.
        case fenceTypeBits(String, circleBit: Int, altMaxBit: Int)
        /// A whole value in `allowed`.
        case action(String, allowed: Set<Int>)
        /// A fence radius in metres: unreadable is a problem, and so is a radius inside the geofence plus the margin.
        case fenceRadius(String)
        /// A horizontal fence distance in metres: unreadable or not above 0 is unset; then as `fenceRadius`.
        case horizontalFence(String)
        /// An altitude fence in metres: unreadable is its own problem; above the limit or not above the ceiling fails.
        case altitudeFence(String)
        /// A vertical fence distance in metres: unreadable, not above 0, above the limit or not above the ceiling fails.
        case verticalFence(String)
        /// The altitude fence frame must be `aboveHome`. A missing frame is accepted only on firmware that answers
        /// to the old return-altitude name and not to the new one.
        case altitudeFrame(String, aboveHome: Double, newReturnName: String, oldReturnName: String)
        /// At least one of these thresholds must be above 0.
        case anyPositive([String])
        /// This value must be readable and above 0.
        case armVoltage(String)
    }

    /// One autopilot's failsafe rules, as data.
    struct RuleSet {
        let steps: [Step]
        /// The return altitude's names in read order, each with its factor to centimetres.
        let returnAltitude: [(name: String, factor: Double)]
        /// The system id's names in read order, each with its factor.
        let systemId: [(name: String, factor: Double)]
    }

    /// The rule tables, keyed by the autopilot name the adapter declares. Sources: `flightrisk/drone/autopilot.py`
    /// lines 195-252 (allowed values and the ArduCopter 4.7 renames) and 330-414 (the checks and their order).
    static let rules: [String: RuleSet] = [
        "ardupilot": RuleSet(
            steps: [
                .fenceEnabled("FENCE_ENABLE"),
                .fenceTypeBits("FENCE_TYPE", circleBit: 2, altMaxBit: 1),
                .action("FENCE_ACTION", allowed: [1, 2, 3, 4, 5]),
                .fenceRadius("FENCE_RADIUS"),
                .altitudeFence("FENCE_ALT_MAX"),
                .altitudeFrame("FENCE_ALT_MAX_TP", aboveHome: 1, newReturnName: "RTL_ALT_M", oldReturnName: "RTL_ALT"),
                .action("BATT_FS_LOW_ACT", allowed: [1, 2, 3, 4, 6, 7]),
                .action("BATT_FS_CRT_ACT", allowed: [1, 2, 3, 4, 6, 7]),
                .anyPositive(["BATT_LOW_VOLT", "BATT_LOW_MAH"]),
                .armVoltage("BATT_ARM_VOLT"),
                .action("FS_THR_ENABLE", allowed: [1, 3, 4, 5, 6, 7]),
            ],
            returnAltitude: [("RTL_ALT_M", 100.0), ("RTL_ALT", 1.0)],
            systemId: [("MAV_SYSID", 1.0), ("SYSID_THISMAV", 1.0)]
        ),
        "px4": RuleSet(
            steps: [
                .action("GF_ACTION", allowed: [2, 3, 5]),
                .horizontalFence("GF_MAX_HOR_DIST"),
                .verticalFence("GF_MAX_VER_DIST"),
                .action("COM_LOW_BAT_ACT", allowed: [2, 3]),
                .action("NAV_RCL_ACT", allowed: [2, 3]),
                .action("NAV_DLL_ACT", allowed: [2, 3]),
            ],
            returnAltitude: [("RTL_RETURN_ALT", 100.0)],
            systemId: [("MAV_SYS_ID", 1.0)]
        ),
    ]

    /// The highest an autopilot altitude fence may be while the altitude cap is on (Python's 120 m bound).
    public static let maxFenceAltitudeM = 120.0

    /// The system id Python expects when the plan names none.
    public static let defaultSysid = 1

    /// The autopilot names the check knows.
    public static var knownAutopilots: [String] { rules.keys.sorted() }

    /// Every parameter the check may read for `autopilot`, so an adapter can fetch them once.
    public static func params(autopilot: String?) -> [String] {
        guard let name = autopilot, let set = rules[name] else { return [] }
        var names: [String] = []
        func add(_ n: String) { if !names.contains(n) { names.append(n) } }
        for step in set.steps {
            switch step {
            case .fenceEnabled(let p), .fenceTypeBits(let p, _, _), .action(let p, _), .fenceRadius(let p),
                 .horizontalFence(let p), .altitudeFence(let p), .verticalFence(let p), .armVoltage(let p):
                add(p)
            case .altitudeFrame(let p, _, let newName, let oldName):
                add(p); add(newName); add(oldName)
            case .anyPositive(let ps):
                ps.forEach(add)
            }
        }
        set.returnAltitude.forEach { add($0.name) }
        set.systemId.forEach { add($0.name) }
        return names
    }

    /// Every required autopilot setting that is missing or unsafe, in check order. An empty list means it passes.
    ///
    /// - Parameters:
    ///   - autopilot: the autopilot name the adapter declares, or nil when none was declared.
    ///   - read: a parameter's value, or nil when it does not exist or cannot be read. A value that is not finite
    ///     counts as unreadable.
    ///   - geofenceCm: the drone's geofence half-width, or nil to skip the fence-size checks.
    ///   - ceilingCm: the drone's ceiling, or nil to skip the "above the ceiling" checks.
    ///   - slotCm: the drone's altitude slot, or nil to skip the return-altitude bound.
    ///   - sysid: the expected system id, or nil to skip the system id check.
    ///   - altitudeLimitCm: the highest the altitude fence may be: the altitude limit (section 6.3). With the cap on
    ///     and no lower airframe maximum it is the 120 m cap, which gives Python's results.
    ///   - fenceMarginCm: `envelope.autopilot_fence_margin_cm`, the margin by which the autopilot fence must contain
    ///     the geofence's circumscribed circle.
    public static func problems(
        autopilot: String?,
        read: (String) -> Double?,
        geofenceCm: Int?,
        ceilingCm: Int?,
        slotCm: Int?,
        sysid: Int?,
        altitudeLimitCm: Int,
        fenceMarginCm: Int
    ) -> [PreflightProblem] {
        guard let name = autopilot, let ruleSet = rules[name] else {
            return [.autopilotUnknown(name: autopilot)]
        }
        func value(_ param: String) -> Double? {
            guard let v = read(param), v.isFinite else { return nil }
            return v
        }
        let fenceNeededM: Double? = geofenceCm.map {
            2.0.squareRoot() * Double($0) / 100.0 + Double(fenceMarginCm) / 100.0
        }
        let ceilingM: Double? = ceilingCm.map { Double($0) / 100.0 }
        let maxM = Double(altitudeLimitCm) / 100.0
        var problems: [PreflightProblem] = []

        for step in ruleSet.steps {
            switch step {
            case .fenceEnabled(let param):
                let v = value(param)
                if v != 1 { problems.append(.fenceDisabled(param: param, value: v)) }

            case .fenceTypeBits(let param, let circleBit, let altMaxBit):
                guard let v = value(param), let bits = Int(exactly: v) else {
                    problems.append(.unreadable(param: param))
                    break
                }
                if bits & circleBit == 0 { problems.append(.fenceTypeNoCircle(param: param, bits: bits)) }
                if bits & altMaxBit == 0 { problems.append(.fenceTypeNoAltMax(param: param, bits: bits)) }

            case .action(let param, let allowed):
                guard let v = value(param) else {
                    problems.append(.unreadable(param: param))
                    break
                }
                if !isWhole(v, in: allowed) {
                    problems.append(.actionNotAllowed(param: param, value: v, allowed: allowed.sorted()))
                }

            case .fenceRadius(let param):
                guard let radius = value(param) else {
                    problems.append(.unreadable(param: param))
                    break
                }
                if let need = fenceNeededM, radius < need {
                    problems.append(.fenceInsideGeofence(param: param, valueM: radius, needM: need))
                }

            case .horizontalFence(let param):
                guard let distance = value(param), distance > 0 else {
                    problems.append(.fenceUnset(param: param, value: value(param)))
                    break
                }
                if let need = fenceNeededM, distance < need {
                    problems.append(.fenceInsideGeofence(param: param, valueM: distance, needM: need))
                }

            case .altitudeFence(let param):
                guard let alt = value(param) else {
                    problems.append(.unreadable(param: param))
                    break
                }
                if alt > maxM || (ceilingM.map { alt <= $0 } ?? false) {
                    problems.append(.altitudeFenceOutOfRange(param: param, valueM: alt, ceilingM: ceilingM, maxM: maxM))
                }

            case .verticalFence(let param):
                let v = value(param)
                let bad: Bool
                if let ver = v {
                    bad = ver <= 0 || ver > maxM || (ceilingM.map { ver <= $0 } ?? false)
                } else {
                    bad = true
                }
                if bad {
                    problems.append(.altitudeFenceOutOfRange(param: param, valueM: v, ceilingM: ceilingM, maxM: maxM))
                }

            case .altitudeFrame(let param, let aboveHome, let newName, let oldName):
                let raw = read(param)
                let absentOnOldFirmware = raw == nil && value(newName) == nil && value(oldName) != nil
                let finite = raw.flatMap { $0.isFinite ? $0 : nil }
                if !absentOnOldFirmware && finite != aboveHome {
                    problems.append(.altitudeFrameNotAboveHome(param: param, value: finite))
                }

            case .anyPositive(let params):
                if !params.compactMap(value).contains(where: { $0 > 0 }) {
                    problems.append(.lowBatteryThresholdUnset(params: params))
                }

            case .armVoltage(let param):
                let v = value(param)
                if v == nil || v! <= 0 { problems.append(.armVoltageUnset(param: param, value: v)) }
            }
        }

        let (returnCm, returnName) = readFirst(value, ruleSet.returnAltitude)
        if let rtl = returnCm {
            if let slot = slotCm, rtl > Double(slot) + 1e-6 {
                problems.append(.returnAboveSlot(param: returnName, returnM: rtl / 100.0, slotM: Double(slot) / 100.0))
            }
        } else {
            problems.append(.returnAltitudeUnreadable(names: returnName))
        }

        if let expected = sysid {
            let (found, sysidName) = readFirst(value, ruleSet.systemId)
            if let f = found {
                // Python compares int(found) with int(sysid): the value truncated toward zero.
                if f.rounded(.towardZero) != Double(expected) {
                    problems.append(.systemIdMismatch(param: sysidName, found: f, expected: expected))
                }
            } else {
                problems.append(.systemIdUnreadable(names: sysidName))
            }
        }
        return problems
    }

    /// The first readable value among `names` times its factor, and the name it was read from. When none is
    /// readable, nil and every name tried joined by " / ".
    static func readFirst(
        _ value: (String) -> Double?, _ names: [(name: String, factor: Double)]
    ) -> (Double?, String) {
        for (name, factor) in names {
            if let v = value(name) { return (v * factor, name) }
        }
        return (nil, names.map(\.name).joined(separator: " / "))
    }

    /// True when `v` is a whole number in `allowed`.
    static func isWhole(_ v: Double, in allowed: Set<Int>) -> Bool {
        guard let n = Int(exactly: v) else { return false }
        return allowed.contains(n)
    }
}
