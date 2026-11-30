import Foundation

/// The outcome of a return floor change.
public enum FloorResult: String, Equatable, Sendable {
    case ok
    case needsConfirmation = "needs_confirmation"
    case refused
}

/// A return floor change decision and the range a floor may take.
public struct FloorChange: Equatable, Sendable {
    public let result: FloorResult
    public let minPct: Int
    public let maxPct: Int
}

/// The return floor and takeoff battery rules (spec section 6.4), pinned by `gcs_failsafe_cases.json` `floor` and
/// `takeoff_battery`.
///
/// Owner decision, which overrides any registry lower bound: the floor defaults to the registry's
/// `battery.return_floor_pct` (25 % on Tello, 30 % on other drones). A user may lower it per drone only after an
/// explicit confirmation, and never below `battery.critical_pct` + 1 (16 %), because at the critical level the drone
/// lands in place. Raising it needs no confirmation, up to the registry's upper bound.
public enum BatteryRules {
    public static let returnFloorId = "battery.return_floor_pct"
    public static let criticalId = "battery.critical_pct"
    public static let minTakeoffId = "battery.min_takeoff_pct"

    private static func intDefault(_ id: String, _ profile: String) -> Int {
        guard let n = CheckDefaults.int(id, profile: profile) else {
            preconditionFailure("\(id) has no default for profile \(profile)")
        }
        return n
    }

    /// The return floor a drone of `profile` starts with.
    public static func defaultFloorPct(profile: String) -> Int { intDefault(returnFloorId, profile) }

    /// The battery level at which a drone of `profile` lands in place.
    public static func criticalPct(profile: String) -> Int { intDefault(criticalId, profile) }

    /// The lowest battery level a drone of `profile` may take off with.
    public static func minTakeoffPct(profile: String) -> Int { intDefault(minTakeoffId, profile) }

    /// The lowest floor a user may confirm: one above the critical level.
    public static func lowestFloorPct(criticalPct: Int) -> Int { criticalPct + 1 }

    /// The highest floor: the registry's upper bound for `profile`.
    public static func highestFloorPct(profile: String) -> Int {
        guard let hi = CheckDefaults.upperBound(returnFloorId, profile: profile) else {
            preconditionFailure("\(returnFloorId) has no bounds for profile \(profile)")
        }
        return hi
    }

    /// The decision on changing a floor from `currentPct` to `requestedPct`.
    ///
    /// Above `maxPct` or below `criticalPct` + 1 is refused, confirmed or not. Raising or keeping the floor is `ok`.
    /// Any other lowering is `needsConfirmation` until `confirmed`, then `ok`.
    public static func floorChange(
        currentPct: Int, requestedPct: Int, confirmed: Bool, criticalPct: Int, maxPct: Int
    ) -> FloorChange {
        let minPct = lowestFloorPct(criticalPct: criticalPct)
        let result: FloorResult
        if requestedPct > maxPct || requestedPct < minPct {
            result = .refused
        } else if requestedPct >= currentPct || confirmed {
            result = .ok
        } else {
            result = .needsConfirmation
        }
        return FloorChange(result: result, minPct: minPct, maxPct: maxPct)
    }

    /// `floorChange(currentPct:requestedPct:confirmed:criticalPct:maxPct:)` with the critical level and the upper
    /// bound of `profile`.
    public static func floorChange(profile: String, currentPct: Int, requestedPct: Int, confirmed: Bool) -> FloorChange {
        floorChange(currentPct: currentPct, requestedPct: requestedPct, confirmed: confirmed,
                    criticalPct: criticalPct(profile: profile), maxPct: highestFloorPct(profile: profile))
    }

    /// The takeoff battery problems, in the order `batteryBelowTakeoff`, `batteryNotAboveFloor`; only
    /// `batteryUnknown` without a reading.
    public static func takeoffProblems(batteryPct: Int?, floorPct: Int, minTakeoffPct: Int) -> [PreflightProblem] {
        guard let pct = batteryPct else { return [.batteryUnknown] }
        var problems: [PreflightProblem] = []
        if pct < minTakeoffPct { problems.append(.batteryBelowTakeoff(pct: pct, minPct: minTakeoffPct)) }
        if pct <= floorPct { problems.append(.batteryNotAboveFloor(pct: pct, floorPct: floorPct)) }
        return problems
    }
}
