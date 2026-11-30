import Foundation

/// The exact text Python's `failsafe_problems` returns for a problem, for parity with `failsafe_vectors.json`.
///
/// This is a test oracle, not operator wording: the UI words problems from `PreflightProblem.code` and its numbers.
/// Numbers are formatted as Python's `{:g}` and `{:.0f}`.
public enum FailsafeText {
    /// Why each failsafe action matters, as Python's `need(...)` words it (`autopilot.py:378-405`).
    static let actionReasons: [String: String] = [
        "FENCE_ACTION": "a fence breach must land or return",
        "BATT_FS_LOW_ACT": "low battery must land or return; 5 terminates",
        "BATT_FS_CRT_ACT": "critical battery must land or return; 5 terminates",
        "FS_THR_ENABLE": "RC loss must land or return",
        "GF_ACTION": "a fence breach must hold, return or land",
        "COM_LOW_BAT_ACT": "low battery must land or return",
        "NAV_RCL_ACT": "RC loss must return or land; 1 hovers, 5 and 6 stop the motors",
        "NAV_DLL_ACT": "data-link loss must return or land; 1 hovers, 5 and 6 stop the motors",
    ]

    /// Python's text for a failsafe problem, or nil for a problem `failsafe_problems` never returns.
    public static func text(_ problem: PreflightProblem) -> String? {
        switch problem {
        case .failsafe(let inner):
            return text(inner)
        case .autopilotUnknown(let name):
            let shown = name.map { CheckValue.string($0).pythonRepr } ?? "None"
            return "autopilot type unknown (\(shown)); cannot check its failsafes"
        case .unreadable(let param):
            if param == "FENCE_TYPE" {
                return "cannot read FENCE_TYPE; need the circle (2) and max-altitude (1) fences"
            }
            if let why = actionReasons[param] { return "cannot read \(param); need \(why)" }
            return "cannot read \(param)"
        case .fenceDisabled(let param, let value):
            return "\(param)=\(value.map(g) ?? "unreadable"); need 1 (autopilot fence on)"
        case .fenceTypeNoCircle(let param, let bits):
            return "\(param)=\(bits); need the circle fence (bit 2) so its radius can be checked"
        case .fenceTypeNoAltMax(let param, let bits):
            return "\(param)=\(bits); need the max-altitude fence (bit 1)"
        case .actionNotAllowed(let param, let value, let allowed):
            let list = "[" + allowed.map(String.init).joined(separator: ", ") + "]"
            return "\(param)=\(g(value)); need one of \(list) (\(actionReasons[param] ?? ""))"
        case .fenceInsideGeofence(let param, let valueM, let needM):
            return "\(param)=\(g(valueM)) m is inside the edge geofence; need at least \(String(format: "%.0f", needM)) m"
        case .fenceUnset(let param, _):
            return "need \(param) above 0 (horizontal autopilot fence)"
        case .altitudeFenceOutOfRange(let param, let valueM, let ceilingM, let maxM):
            let low = ceilingM.map { "above the \(g($0)) m ceiling and " } ?? ""
            let shown = valueM.map { "\(g($0)) m" } ?? "unreadable"
            return "\(param)=\(shown); need \(low)at most \(g(maxM)) m"
        case .altitudeFrameNotAboveHome(let param, let value):
            return "\(param)=\(value.map(g) ?? "unreadable"); \(param) must be 1 (altitude above home), "
                + "because FENCE_ALT_MAX is checked as metres above home"
        case .lowBatteryThresholdUnset(let params):
            return "need \(params.joined(separator: " or ")) above 0 (low-battery threshold)"
        case .armVoltageUnset(let param, _):
            return "need \(param) above 0 (a partly used pack reads 100% after boot)"
        case .returnAltitudeUnreadable(let names):
            return "cannot read \(names) (return altitude)"
        case .returnAboveSlot(let param, let returnM, let slotM):
            return "\(param) return altitude \(g(returnM)) m is above this drone's slot \(g(slotM)) m; "
                + "the autopilot's own RC-loss or battery return would climb through other slots (set it at or below "
                + "the slot; 0 returns at the current height)"
        case .systemIdUnreadable(let names):
            return "cannot read \(names) (system id)"
        case .systemIdMismatch(_, let found, let expected):
            return "autopilot system id is \(g(found)), expected \(expected) (--mavlink-sysid)"
        default:
            return nil
        }
    }

    /// Python's `format(v, "g")`, which is C's `%g`.
    static func g(_ v: Double) -> String { String(format: "%g", v) }
}
