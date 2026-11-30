import Foundation
import MissionCore

/// What the planner does not know and a mission needs to run: the mission id (a UUID, it names the log file), the
/// altitude limit of this mission, whether the altitude cap is on, whether the user has seen the cap-off warning
/// (`capAck`, see `AltitudeCapPolicy`), and the takeoff stagger. Return floors are not here: only
/// `MissionRunner.setFloor` changes them, because lowering one needs a confirmation.
public struct MissionSetup: Equatable, Sendable {
    public var mission: String
    public var altitudeLimitCm: Int
    public var capOn: Bool
    /// The cap-off warning was shown and dismissed, or the user chose "Never show this again". Required when the cap
    /// is off; it is a warning record only, never a jurisdiction question or an acceptance of responsibility.
    public var capAck: Bool
    /// The known airframe maximum, for the cap-off log line. Nil when unknown.
    public var airframeMaxCm: Int?
    /// `plan.takeoff_stagger_s` times 1000 when nil.
    public var takeoffStaggerMs: Int64?

    public init(
        mission: String, altitudeLimitCm: Int, capOn: Bool = true, capAck: Bool = false, airframeMaxCm: Int? = nil,
        takeoffStaggerMs: Int64? = nil
    ) {
        self.mission = mission
        self.altitudeLimitCm = altitudeLimitCm
        self.capOn = capOn
        self.capAck = capAck
        self.airframeMaxCm = airframeMaxCm
        self.takeoffStaggerMs = takeoffStaggerMs
    }
}

/// The plan as the contract's `fleet_plan` payload (`coordinator.FleetPlan.to_dict()`), so the existing canvas draws
/// it unchanged. It encodes with the contract's snake case keys.
public struct FleetPlanPayload: Codable, Equatable, Sendable {
    public struct Lane: Codable, Equatable, Sendable {
        public let direction: String
        public let distanceCm: Int

        enum CodingKeys: String, CodingKey {
            case direction
            case distanceCm = "distance_cm"
        }
    }

    public struct Zone: Codable, Equatable, Sendable {
        public let droneId: String
        public let xCm: Int
        public let yCm: Int
        public let wCm: Int
        public let hCm: Int
        public let altCm: Int
        public let lanes: [Lane]

        enum CodingKeys: String, CodingKey {
            case droneId = "drone_id"
            case xCm = "x_cm"
            case yCm = "y_cm"
            case wCm = "w_cm"
            case hCm = "h_cm"
            case altCm = "alt_cm"
            case lanes
        }
    }

    public struct Grid: Codable, Equatable, Sendable {
        public let xCm: Int
        public let yCm: Int
        public let wCm: Int
        public let hCm: Int

        enum CodingKeys: String, CodingKey {
            case xCm = "x_cm"
            case yCm = "y_cm"
            case wCm = "w_cm"
            case hCm = "h_cm"
        }
    }

    public let zones: [Zone]
    public let grid: Grid
    public let gapCm: Int
    public let stripCm: Int
    /// Always empty: the phone planner refuses a plan it cannot cover instead of reporting a gap.
    public let uncovered: [String]

    enum CodingKeys: String, CodingKey {
        case zones, grid, uncovered
        case gapCm = "gap_cm"
        case stripCm = "strip_cm"
    }

    /// The JSON the contract's `FleetPlan` reads.
    public func json() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(self)
    }
}

/// The bridge from the planner's output to the reducer's plan input, and from the planner's route to what each
/// adapter flies. There is one route model: the planner's `DronePlan`, which the reducer carries unchanged in
/// `Upload` and `Lanes`. The adapters keep their own input types (`TelloMoves`, `MavMissionItem`), and the runner
/// derives them here, at the last moment, from that one `DronePlan`.
public enum RunnerPlan {
    private static func number(_ id: String, _ profile: String) -> Double {
        guard case .num(let value)? = PhoneParams.rowsById[id]?.defaults[profile] else {
            preconditionFailure("The registry has no number for \(id) in \(profile)")
        }
        return value
    }

    /// The reducer's plan input for `plan` (spec section 4.5), one entry per drone in takeoff order. `floors` holds
    /// the return floors the user changed; a drone without an entry keeps the registry default.
    public static func input(_ plan: MissionPlan, setup: MissionSetup, floors: [String: Int] = [:]) -> PlanInput {
        let profile = plan.profile
        let kind = kindOf(profile: profile)
        let stagger = setup.takeoffStaggerMs ?? Int64(number("plan.takeoff_stagger_s", profile) * 1000)
        let gps = kind == .mavlink
        return PlanInput(
            mission: setup.mission,
            takeoffStaggerMs: stagger,
            capAck: setup.capAck,
            drones: plan.drones.map { d in
                PlanInputDrone(
                    id: d.id, kind: kind, slotCm: d.slotCm, ceilingCm: d.ceilingCm, homeXCm: d.homeXCm, homeYCm: d.homeYCm,
                    geofenceCm: d.geofenceCm,
                    fenceMarginCm: gps ? Int(number("envelope.fence_breach_margin_cm", profile)) : 0,
                    floorPct: floors[d.id] ?? BatteryRules.defaultFloorPct(profile: profile),
                    criticalPct: BatteryRules.criticalPct(profile: profile),
                    batteryStaleMs: gps ? Int64(number("link.drone_stale_s", profile) * 1000) : nil,
                    laneItems: d.laneItems, rtlItem: d.rtlItem, route: PlanRoute(d))
            })
    }

    public static func kindOf(profile: String) -> LinkKind {
        profile == PhoneParams.profileTello ? .tello : .mavlink
    }

    /// The registry profile a link kind's drones are checked under.
    public static func profileOf(_ kind: LinkKind) -> String {
        kind == .tello ? PhoneParams.profileTello : PhoneParams.profileGeneric
    }

    /// The moves the Tello adapter flies, from the planner's route.
    public static func telloMoves(_ route: DronePlan) -> TelloMoves {
        TelloMoves(
            route.moves.map { TelloMove($0.direction.wire, $0.distanceCm) },
            homeXCm: route.homeXCm, homeYCm: route.homeYCm, ceilingCm: route.ceilingCm)
    }

    /// The mission items the MAVLink client uploads, from the planner's route.
    public static func mavItems(_ route: DronePlan) -> [MavMissionItem] {
        route.items.compactMap { item in
            switch item.command {
            case .navTakeoff: return .takeoff(latE7: item.latE7, lonE7: item.lonE7, altCm: item.altCm)
            case .doChangeSpeed: return item.speedCmS.map { .speed(cmPerS: $0) }
            case .navWaypoint: return .waypoint(latE7: item.latE7, lonE7: item.lonE7, altCm: item.altCm)
            case .navReturnToLaunch: return .return
            }
        }
    }

    /// The home the ArduPilot placeholder takes: the mission's takeoff point. Nil for a route without a takeoff item.
    public static func homePoint(_ route: DronePlan) -> HomePoint? {
        route.items.first { $0.command == .navTakeoff }.map { HomePoint(latE7: $0.latE7, lonE7: $0.lonE7) }
    }

    /// The plan as the contract's `fleet_plan` payload (plan section 2.3).
    public static func fleetPlan(_ plan: MissionPlan) -> FleetPlanPayload {
        let zones = plan.zones
        return FleetPlanPayload(
            zones: zones.zones.map { z in
                FleetPlanPayload.Zone(
                    droneId: z.droneId, xCm: z.xCm, yCm: z.yCm, wCm: z.wCm, hCm: z.hCm, altCm: z.altCm,
                    lanes: z.lanes.map { FleetPlanPayload.Lane(direction: $0.direction.wire, distanceCm: $0.distanceCm) })
            },
            grid: FleetPlanPayload.Grid(xCm: 0, yCm: 0, wCm: zones.widthCm, hCm: zones.depthCm),
            gapCm: zones.gapCm, stripCm: zones.stripCm, uncovered: [])
    }
}
