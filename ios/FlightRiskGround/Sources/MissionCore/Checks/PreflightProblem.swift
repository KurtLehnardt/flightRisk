import Foundation

/// One preflight problem (spec section 6): a stable code plus the numbers the UI needs to word it.
///
/// The checks never word a problem for the operator. `code`, `param` and `value` are what the reducer, the mission
/// log and the case files carry; the associated values hold the other numbers (for example the satellites needed or
/// the distance to move). A problem never carries a Tello tuning threshold.
public indirect enum PreflightProblem: Equatable, Sendable {
    // Shared by the autopilot failsafe check (6.1) and the GCS failsafe check (6.2).

    /// The autopilot type is not one the checks know. `name` is the type as declared, or nil when none was.
    case autopilotUnknown(name: String?)
    /// A parameter that cannot be read. The check fails closed.
    case unreadable(param: String)

    // Autopilot failsafes (6.1), the port of `failsafe_problems`.

    /// A problem found by the autopilot failsafe check. The full preflight wraps each one so that its code is
    /// `failsafe`, the code the Kotlin core also uses; `param` and `value` read through to the wrapped problem.
    case failsafe(PreflightProblem)

    /// The autopilot's own fence is not on (`value` nil when unreadable).
    case fenceDisabled(param: String, value: Double?)
    /// The fence type lacks the circle fence, so its radius cannot be checked.
    case fenceTypeNoCircle(param: String, bits: Int)
    /// The fence type lacks the maximum-altitude fence.
    case fenceTypeNoAltMax(param: String, bits: Int)
    /// A failsafe action that neither lands nor returns.
    case actionNotAllowed(param: String, value: Double, allowed: [Int])
    /// The autopilot's horizontal fence is inside the phone's geofence plus the margin.
    case fenceInsideGeofence(param: String, valueM: Double, needM: Double)
    /// The autopilot's horizontal fence distance is missing or not above 0.
    case fenceUnset(param: String, value: Double?)
    /// The autopilot's altitude fence is not above the ceiling, or above the altitude limit.
    case altitudeFenceOutOfRange(param: String, valueM: Double?, ceilingM: Double?, maxM: Double)
    /// The altitude fence is not measured above home (`value` nil when unreadable).
    case altitudeFrameNotAboveHome(param: String, value: Double?)
    /// Neither low-battery threshold is above 0.
    case lowBatteryThresholdUnset(params: [String])
    /// The arming voltage is missing or not above 0, so a partly used pack would read 100 %.
    case armVoltageUnset(param: String, value: Double?)
    /// No return altitude could be read under any of its names (`names` joined by " / ").
    case returnAltitudeUnreadable(names: String)
    /// The autopilot's own return altitude is above this drone's slot.
    case returnAboveSlot(param: String, returnM: Double, slotM: Double)
    /// No system id could be read under any of its names (`names` joined by " / ").
    case systemIdUnreadable(names: String)
    /// The autopilot's system id is not the one the plan expects.
    case systemIdMismatch(param: String, found: Double, expected: Int)

    // GCS failsafe (6.2, `S-GCS`).

    case gcsActionNotReturn(param: String, value: Double)
    case gcsTimeoutUnset(param: String, value: Double)
    case gcsContinuesMission(param: String, value: Double)
    case gcsSysidMismatch(param: String, value: Double)

    // Takeoff battery (6.4, `S-BATTERY`).

    case batteryUnknown
    case batteryBelowTakeoff(pct: Int, minPct: Int)
    case batteryNotAboveFloor(pct: Int, floorPct: Int)

    // Other checks (6.5).

    /// No 3D GPS fix (`fixType` nil when none was reported).
    case gpsNo3dFix(fixType: Int?)
    /// Too few satellites (`count` nil when none was reported).
    case gpsFewSatellites(count: Int?, need: Int)
    case homeNotSet
    /// The drone's home is too far from its planned takeoff point, or its offset is not known (`dxCm` and `dyCm` nil).
    /// Moving the drone by (`dxCm`, `dyCm`) in the plan frame puts it on the takeoff point.
    case homeOffset(dxCm: Int?, dyCm: Int?, maxCm: Int)
    /// No drone in the mission has a live video.
    case noLiveVideo
    /// The drone is too hot to take off. It carries no number on purpose: the threshold is never shown.
    case tooHot
    /// The drone has not reported its temperature, so the check cannot clear it. Takeoff is refused until it does.
    case temperatureUnknown

    // Altitude (6.3).

    /// The altitude limit cannot be computed for this drone.
    case altitudeLimitUnknown
    /// The drone's ceiling is above its altitude limit.
    case ceilingAboveLimit(ceilingCm: Int, limitCm: Int)

    /// The stable code the reducer, the log and the case files carry.
    public var code: String {
        switch self {
        case .autopilotUnknown: return "autopilot_unknown"
        case .failsafe: return "failsafe"
        case .unreadable, .returnAltitudeUnreadable, .systemIdUnreadable: return "unreadable"
        case .fenceDisabled: return "fence_disabled"
        case .fenceTypeNoCircle: return "fence_type_no_circle"
        case .fenceTypeNoAltMax: return "fence_type_no_alt_max"
        case .actionNotAllowed: return "action_not_allowed"
        case .fenceInsideGeofence: return "fence_inside_geofence"
        case .fenceUnset: return "fence_unset"
        case .altitudeFenceOutOfRange: return "altitude_fence_out_of_range"
        case .altitudeFrameNotAboveHome: return "altitude_frame_not_above_home"
        case .lowBatteryThresholdUnset: return "low_battery_threshold_unset"
        case .armVoltageUnset: return "arm_voltage_unset"
        case .returnAboveSlot: return "return_above_slot"
        case .systemIdMismatch: return "sysid_mismatch"
        case .gcsActionNotReturn: return "gcs_action_not_return"
        case .gcsTimeoutUnset: return "gcs_timeout_unset"
        case .gcsContinuesMission: return "gcs_continues_mission"
        case .gcsSysidMismatch: return "gcs_sysid_mismatch"
        case .batteryUnknown: return "battery_unknown"
        case .batteryBelowTakeoff: return "battery_below_takeoff"
        case .batteryNotAboveFloor: return "battery_not_above_floor"
        case .gpsNo3dFix: return "gps_fix"
        case .gpsFewSatellites: return "gps_satellites"
        case .homeNotSet: return "home_unset"
        case .homeOffset: return "home_offset"
        case .noLiveVideo: return "video_none"
        case .tooHot: return "temperature_high"
        case .temperatureUnknown: return "temperature_unknown"
        case .altitudeLimitUnknown: return "altitude_limit_unknown"
        case .ceilingAboveLimit: return "ceiling_above_limit"
        }
    }

    /// The autopilot parameter the problem is about, or nil when it is about none.
    public var param: String? {
        switch self {
        case .failsafe(let inner):
            return inner.param
        case .autopilotUnknown, .batteryUnknown, .batteryBelowTakeoff, .batteryNotAboveFloor, .gpsNo3dFix,
             .gpsFewSatellites, .homeNotSet, .homeOffset, .noLiveVideo, .tooHot, .temperatureUnknown, .altitudeLimitUnknown,
             .ceilingAboveLimit:
            return nil
        case .unreadable(let p), .fenceDisabled(let p, _), .fenceTypeNoCircle(let p, _), .fenceTypeNoAltMax(let p, _),
             .actionNotAllowed(let p, _, _), .fenceInsideGeofence(let p, _, _), .fenceUnset(let p, _),
             .altitudeFenceOutOfRange(let p, _, _, _), .altitudeFrameNotAboveHome(let p, _), .armVoltageUnset(let p, _),
             .returnAboveSlot(let p, _, _), .systemIdMismatch(let p, _, _), .gcsActionNotReturn(let p, _),
             .gcsTimeoutUnset(let p, _), .gcsContinuesMission(let p, _), .gcsSysidMismatch(let p, _):
            return p
        case .returnAltitudeUnreadable(let names), .systemIdUnreadable(let names):
            return names
        case .lowBatteryThresholdUnset(let params):
            return params.joined(separator: " / ")
        }
    }

    /// The value read, or nil when it was unreadable or the problem has none.
    public var value: Double? {
        switch self {
        case .failsafe(let inner):
            return inner.value
        case .autopilotUnknown, .unreadable, .returnAltitudeUnreadable, .systemIdUnreadable,
             .lowBatteryThresholdUnset, .batteryUnknown, .homeNotSet, .noLiveVideo, .tooHot, .temperatureUnknown,
             .altitudeLimitUnknown:
            return nil
        case .homeOffset(let dx, let dy, _):
            guard let dx, let dy else { return nil }
            return (Double(dx) * Double(dx) + Double(dy) * Double(dy)).squareRoot().rounded()
        case .ceilingAboveLimit(let ceiling, _):
            return Double(ceiling)
        case .fenceDisabled(_, let v), .fenceUnset(_, let v), .altitudeFrameNotAboveHome(_, let v),
             .armVoltageUnset(_, let v), .altitudeFenceOutOfRange(_, let v, _, _):
            return v
        case .fenceTypeNoCircle(_, let bits), .fenceTypeNoAltMax(_, let bits):
            return Double(bits)
        case .actionNotAllowed(_, let v, _), .fenceInsideGeofence(_, let v, _), .returnAboveSlot(_, let v, _),
             .systemIdMismatch(_, let v, _), .gcsActionNotReturn(_, let v), .gcsTimeoutUnset(_, let v),
             .gcsContinuesMission(_, let v), .gcsSysidMismatch(_, let v):
            return v
        case .batteryBelowTakeoff(let pct, _), .batteryNotAboveFloor(let pct, _):
            return Double(pct)
        case .gpsNo3dFix(let fix):
            return fix.map(Double.init)
        case .gpsFewSatellites(let count, _):
            return count.map(Double.init)
        }
    }
}

/// Registry defaults the checks need, read from the generated `PhoneParams`. Nothing here restates a registry number.
public enum CheckDefaults {
    /// The registry default of `id` for `profile` as a whole number, or nil when the row is absent for that profile.
    public static func int(_ id: String, profile: String) -> Int? {
        guard case .num(let v)? = PhoneParams.rowsById[id]?.defaults[profile] else { return nil }
        return Int(exactly: v)
    }

    /// The registry's upper bound of `id` for `profile`, or nil when the row has no bounds for that profile.
    public static func upperBound(_ id: String, profile: String) -> Int? {
        guard let bound = PhoneParams.rowsById[id]?.bounds[profile] ?? nil else { return nil }
        return Int(exactly: bound.hi)
    }
}
