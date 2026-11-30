import Foundation

/// The GCS failsafe check (spec section 6.2, `S-GCS`), pinned by `gcs_failsafe_cases.json` `gcs`.
///
/// The phone is the ground control station, so losing it must return the drone home. Each autopilot's checks run in
/// a fixed order and every failed check is one problem. An unreadable parameter fails closed (`unreadable`).
public enum GcsFailsafe {
    /// ArduPilot `FS_GCS_ENABLE` values that return home: 1 RTL, 3 SmartRTL or RTL, 6 DO_LAND_START or RTL.
    static let apReturnActions: Set<Int> = [1, 3, 6]
    /// ArduPilot `FS_OPTIONS` bit 1 (value 2): continue the mission in Auto on a GCS failsafe.
    static let apContinueInAutoBit: Int64 = 2
    /// PX4 `NAV_DLL_ACT` value 2: Return.
    static let px4ReturnActions: Set<Int> = [2]
    /// PX4 `COM_DLL_EXCEPT` bits 0 (Mission) and 1 (Hold): either keeps a drone flying without the phone.
    static let px4ExceptRefusedBits: Int64 = 3
    /// The name the problem uses when neither ArduPilot GCS system id name can be read.
    public static let apSysidNames = "SYSID_MYGCS / MAV_GCS_SYSID"

    /// Every parameter the check may read for `autopilot`, so an adapter can fetch them once.
    public static func params(autopilot: String?) -> [String] {
        switch autopilot {
        case "ardupilot":
            return ["FS_GCS_ENABLE", "FS_GCS_TIMEOUT", "FS_OPTIONS", "SYSID_MYGCS", "MAV_GCS_SYSID", "MAV_GCS_SYSID_HI"]
        case "px4":
            return ["NAV_DLL_ACT", "COM_DL_LOSS_T", "COM_DLL_EXCEPT"]
        default:
            return []
        }
    }

    /// The GCS failsafe problems of a vehicle. Empty when losing the phone returns it home.
    public static func problems(autopilot: String?, read: (String) -> Double?) -> [PreflightProblem] {
        func finite(_ name: String) -> Double? {
            guard let v = read(name), v.isFinite else { return nil }
            return v
        }
        var out: [PreflightProblem] = []
        switch autopilot {
        case "ardupilot":
            if let v = finite("FS_GCS_ENABLE") {
                if !FailsafeCheck.isWhole(v, in: apReturnActions) {
                    out.append(.gcsActionNotReturn(param: "FS_GCS_ENABLE", value: v))
                }
            } else { out.append(.unreadable(param: "FS_GCS_ENABLE")) }
            out += timeoutProblem("FS_GCS_TIMEOUT", finite)
            if let v = finite("FS_OPTIONS") {
                // A bitmask that is not a whole number cannot be judged, so it fails closed.
                if !isWholeNumber(v) || Int64(v) & apContinueInAutoBit != 0 {
                    out.append(.gcsContinuesMission(param: "FS_OPTIONS", value: v))
                }
            } else { out.append(.unreadable(param: "FS_OPTIONS")) }
            if let p = ardupilotSysid(finite) { out.append(p) }
        case "px4":
            if let v = finite("NAV_DLL_ACT") {
                if !FailsafeCheck.isWhole(v, in: px4ReturnActions) {
                    out.append(.gcsActionNotReturn(param: "NAV_DLL_ACT", value: v))
                }
            } else { out.append(.unreadable(param: "NAV_DLL_ACT")) }
            out += timeoutProblem("COM_DL_LOSS_T", finite)
            if let v = finite("COM_DLL_EXCEPT") {
                if !isWholeNumber(v) || Int64(v) & px4ExceptRefusedBits != 0 {
                    out.append(.gcsContinuesMission(param: "COM_DLL_EXCEPT", value: v))
                }
            } else { out.append(.unreadable(param: "COM_DLL_EXCEPT")) }
        default:
            return [.autopilotUnknown(name: autopilot)]
        }
        return out
    }

    private static func timeoutProblem(_ param: String, _ finite: (String) -> Double?) -> [PreflightProblem] {
        guard let v = finite(param) else { return [.unreadable(param: param)] }
        return v <= 0 ? [.gcsTimeoutUnset(param: param, value: v)] : []
    }

    private static func isWholeNumber(_ v: Double) -> Bool { v.isFinite && v == v.rounded(.down) && abs(v) < 9e15 }

    /// Whether the vehicle accepts the phone's system id. 4.6 has `SYSID_MYGCS`. 4.7 renamed it `MAV_GCS_SYSID` and
    /// added `MAV_GCS_SYSID_HI`, read only after `MAV_GCS_SYSID`: when it is at least `MAV_GCS_SYSID`, the range is
    /// accepted.
    private static func ardupilotSysid(_ finite: (String) -> Double?) -> PreflightProblem? {
        let gcs = Double(PhoneParams.gcsSystemId)
        if let old = finite("SYSID_MYGCS") {
            return old == gcs ? nil : .gcsSysidMismatch(param: "SYSID_MYGCS", value: old)
        }
        guard let lo = finite("MAV_GCS_SYSID") else { return .unreadable(param: apSysidNames) }
        if lo == gcs { return nil }
        if let hi = finite("MAV_GCS_SYSID_HI"), hi >= lo, lo <= gcs, gcs <= hi { return nil }
        return .gcsSysidMismatch(param: "MAV_GCS_SYSID", value: lo)
    }
}
