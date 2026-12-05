import Foundation

/// What one drone's preflight checks against: its plan values and its latest readings.
///
/// Which checks apply follows the profile the adapter declares, through the registry rows that profile has: GPS and
/// home checks where `gps.min_satellites` applies, the home offset where `home.max_offset_cm` applies, the board
/// temperature where `tello.temp_refuse_c` applies, and the autopilot failsafe and GCS checks on every GPS unit.
/// A reading that is nil is unknown and fails closed where a check needs it. An unknown board temperature never
/// refuses (`flightrisk/drone/temp_preflight.py`).
public struct PreflightInput {
    public var profile: String
    /// This drone's return floor after any change (section 6.4).
    public var floorPct: Int
    public var slotCm: Int
    public var ceilingCm: Int
    public var geofenceCm: Int
    /// The drone's altitude limit (`AltitudeLimit.limitCm`), or nil when it cannot be computed.
    public var altitudeLimitCm: Int?
    public var capOn: Bool
    /// Drones in the plan. The home offset is checked for 2 or more.
    public var fleetSize: Int
    public var batteryPct: Int?
    /// The GPS fix type as MAVLink reports it (3 is a 3D fix).
    public var gpsFixType: Int?
    public var satellites: Int?
    public var homeSet: Bool
    /// The drone's takeoff point minus its autopilot home, in the plan frame: how far to move the drone.
    public var homeOffsetXCm: Int?
    public var homeOffsetYCm: Int?
    /// The highest board temperature of a fresh reading, in degrees Celsius. Never shown to a user.
    public var boardTempHighC: Int?
    /// The autopilot name the adapter declared (`"ardupilot"` or `"px4"`).
    public var autopilot: String?
    /// The vehicle's own system id, which its system id parameter must match.
    public var sysid: Int?
    /// Reads the vehicle's parameters, fetched beforehand (`Preflight.paramNames`). Nil reads nothing.
    public var readParam: ((String) -> Double?)?

    public init(
        profile: String, floorPct: Int, slotCm: Int, ceilingCm: Int, geofenceCm: Int, altitudeLimitCm: Int?,
        capOn: Bool = true, fleetSize: Int = 1, batteryPct: Int? = nil, gpsFixType: Int? = nil,
        satellites: Int? = nil, homeSet: Bool = false, homeOffsetXCm: Int? = nil, homeOffsetYCm: Int? = nil,
        boardTempHighC: Int? = nil, autopilot: String? = nil, sysid: Int? = nil,
        readParam: ((String) -> Double?)? = nil
    ) {
        self.profile = profile; self.floorPct = floorPct; self.slotCm = slotCm; self.ceilingCm = ceilingCm
        self.geofenceCm = geofenceCm; self.altitudeLimitCm = altitudeLimitCm; self.capOn = capOn
        self.fleetSize = fleetSize; self.batteryPct = batteryPct; self.gpsFixType = gpsFixType
        self.satellites = satellites; self.homeSet = homeSet; self.homeOffsetXCm = homeOffsetXCm
        self.homeOffsetYCm = homeOffsetYCm; self.boardTempHighC = boardTempHighC; self.autopilot = autopilot
        self.sysid = sysid; self.readParam = readParam
    }
}

/// The preflight a `RunPreflight(id)` command runs (spec section 6). Pure: no I/O, no clock.
public enum Preflight {
    /// A 3D GPS fix in MAVLink's `GPS_FIX_TYPE`.
    public static let gpsFix3d = 3

    private static let gpsSatellitesId = "gps.min_satellites"
    private static let homeMaxOffsetId = "home.max_offset_cm"
    private static let tempRefuseId = "tello.temp_refuse_c"
    private static let fenceMarginId = "envelope.autopilot_fence_margin_cm"

    /// Every autopilot parameter the checks read, so the adapter can fetch them before the preflight.
    public static func paramNames(autopilot: String?) -> [String] {
        var names: [String] = []
        for n in FailsafeCheck.params(autopilot: autopilot) + GcsFailsafe.params(autopilot: autopilot)
        where !names.contains(n) { names.append(n) }
        return names
    }

    /// Every problem of one drone, in check order. Empty when it may take off.
    public static func problems(_ input: PreflightInput) -> [PreflightProblem] {
        var out: [PreflightProblem] = []
        out += BatteryRules.takeoffProblems(
            batteryPct: input.batteryPct, floorPct: input.floorPct,
            minTakeoffPct: BatteryRules.minTakeoffPct(profile: input.profile))
        let minSatellites = CheckDefaults.int(gpsSatellitesId, profile: input.profile)
        if let minSatellites { out += gpsProblems(input, minSatellites: minSatellites) }
        if let maxOffset = CheckDefaults.int(homeMaxOffsetId, profile: input.profile), input.fleetSize >= 2,
           let p = homeOffsetProblem(input, maxOffsetCm: maxOffset) {
            out.append(p)
        }
        if let refuseC = CheckDefaults.int(tempRefuseId, profile: input.profile),
           let temp = input.boardTempHighC, temp >= refuseC {
            // The threshold is a development-drone fact: the problem carries no number to show.
            out.append(.tooHot)
        }
        if let limit = input.altitudeLimitCm {
            if input.ceilingCm > limit { out.append(.ceilingAboveLimit(ceilingCm: input.ceilingCm, limitCm: limit)) }
        } else {
            out.append(.altitudeLimitUnknown)
        }
        if minSatellites != nil { out += autopilotProblems(input) }
        return out
    }

    /// The problem when no drone of the mission has live video (Fly needs at least one). Nil otherwise.
    public static func videoProblem(liveVideoDrones: Int) -> PreflightProblem? {
        liveVideoDrones > 0 ? nil : .noLiveVideo
    }

    private static func gpsProblems(_ input: PreflightInput, minSatellites: Int) -> [PreflightProblem] {
        var out: [PreflightProblem] = []
        if input.gpsFixType.map({ $0 < gpsFix3d }) ?? true { out.append(.gpsNo3dFix(fixType: input.gpsFixType)) }
        if input.satellites.map({ $0 < minSatellites }) ?? true {
            out.append(.gpsFewSatellites(count: input.satellites, need: minSatellites))
        }
        if !input.homeSet { out.append(.homeNotSet) }
        return out
    }

    private static func homeOffsetProblem(_ input: PreflightInput, maxOffsetCm: Int) -> PreflightProblem? {
        guard input.homeSet else { return nil } // Reported as homeNotSet.
        guard let dx = input.homeOffsetXCm, let dy = input.homeOffsetYCm else {
            return .homeOffset(dxCm: nil, dyCm: nil, maxCm: maxOffsetCm)
        }
        let offset = (Double(dx) * Double(dx) + Double(dy) * Double(dy)).squareRoot()
        return offset <= Double(maxOffsetCm) ? nil : .homeOffset(dxCm: dx, dyCm: dy, maxCm: maxOffsetCm)
    }

    private static func autopilotProblems(_ input: PreflightInput) -> [PreflightProblem] {
        guard !FailsafeCheck.params(autopilot: input.autopilot).isEmpty else {
            return [.autopilotUnknown(name: input.autopilot)]
        }
        let read: (String) -> Double? = input.readParam ?? { _ in nil }
        let boundM = input.altitudeLimitCm.map { AltitudeLimit.fenceBoundM(capOn: input.capOn, limitCm: $0) }
            ?? FailsafeCheck.maxFenceAltitudeM
        let failsafe = FailsafeCheck.problems(
            autopilot: input.autopilot, read: read, geofenceCm: input.geofenceCm, ceilingCm: input.ceilingCm,
            slotCm: input.slotCm, sysid: input.sysid ?? FailsafeCheck.defaultSysid,
            altitudeLimitCm: Int((boundM * 100).rounded()),
            fenceMarginCm: CheckDefaults.int(fenceMarginId, profile: input.profile) ?? 500)
        return failsafe.map { .failsafe($0) } + GcsFailsafe.problems(autopilot: input.autopilot, read: read)
    }
}
