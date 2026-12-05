import Foundation

/// The MAVLink commands a phone mission uses, with their `MAV_CMD` numbers.
public enum MavCommand: Int, Equatable, Sendable {
    case navWaypoint = 16
    case navReturnToLaunch = 20
    case navTakeoff = 22
    case doChangeSpeed = 178
}

/// One item of a drone's GPS mission, in plan order (no home placeholder: the ArduPilot adapter adds one at
/// sequence 0). Every item is flown in `MAV_FRAME_GLOBAL_RELATIVE_ALT_INT` (`MissionItem.frame`). `latE7`, `lonE7`
/// and `altCm` are 0 for items without a position; `speedCmS` is set only on `doChangeSpeed` (a ground speed).
public struct MissionItem: Equatable, Sendable {
    /// `MAV_FRAME_GLOBAL_RELATIVE_ALT_INT`: latitude and longitude times 10^7, altitude above home.
    public static let frame = 6

    public let command: MavCommand
    public let latE7: Int
    public let lonE7: Int
    public let altCm: Int
    public let speedCmS: Int?

    public init(_ command: MavCommand, latE7: Int = 0, lonE7: Int = 0, altCm: Int = 0, speedCmS: Int? = nil) {
        self.command = command
        self.latE7 = latE7
        self.lonE7 = lonE7
        self.altCm = altCm
        self.speedCmS = speedCmS
    }
}

/// One drone's part of a mission plan.
///
/// `homeXCm` and `homeYCm` are its takeoff point in the plan frame (drone 1's home is the origin). `moves` are its
/// zone's relative moves (what a room drone flies); `path` is the plan-frame points they reach, starting at the home.
/// `items` is its GPS mission (empty on the room scale). `laneItems` is the index of the first item (GPS) or move
/// (room) of each lane, and `rtlItem` the index of the final return item (GPS only), as the reducer's plan input
/// wants them.
public struct DronePlan: Equatable, Sendable {
    public let id: String
    public let slotCm: Int
    public let ceilingCm: Int
    public let homeXCm: Int
    public let homeYCm: Int
    public let geofenceCm: Int
    public let moves: [Move]
    public let path: [FramePoint]
    public let items: [MissionItem]
    public let laneItems: [Int]
    public let rtlItem: Int?
}

/// A planned mission. `ceilingNeedsConfirmation` is true when the derived ceiling is above the registry's default
/// ceiling, which the registry only allows after the less-safe confirmation (plan section 2.4).
public struct MissionPlan: Equatable, Sendable {
    public let profile: String
    public let environment: String
    public let anchor: PlanAnchor?
    public let scale: FleetScale
    public let zones: ZonePlan
    public let drones: [DronePlan]
    public let ceilingCm: Int
    public let ceilingNeedsConfirmation: Bool
}

/// What the user asked for. `profile` is the registry profile the adapters declare. `droneIds` are in takeoff order.
/// `altitudeLimitCm` is the mission's altitude limit. A field plan needs `areaM` and `anchor` (drone 1's home and the
/// search heading); `heightCm` is the lowest slot (nil: the registry's), and `camera`, `overlap` and `geofenceM` are
/// optional. A room plan takes none of the field inputs.
public struct MissionPlanRequest: Equatable, Sendable {
    public var profile: String
    public var droneIds: [String]
    public var altitudeLimitCm: Int
    public var anchor: PlanAnchor?
    public var areaM: AreaM?
    public var heightCm: Int?
    public var camera: CameraValues?
    public var overlap: Double?
    public var geofenceM: Double?

    public init(
        profile: String, droneIds: [String], altitudeLimitCm: Int, anchor: PlanAnchor? = nil, areaM: AreaM? = nil,
        heightCm: Int? = nil, camera: CameraValues? = nil, overlap: Double? = nil, geofenceM: Double? = nil
    ) {
        self.profile = profile
        self.droneIds = droneIds
        self.altitudeLimitCm = altitudeLimitCm
        self.anchor = anchor
        self.areaM = areaM
        self.heightCm = heightCm
        self.camera = camera
        self.overlap = overlap
        self.geofenceM = geofenceM
    }
}

/// The phone's lane planner (plan section 2.3): the ported scale and zone split, plus the phone's rules on top:
/// registry field slots, one takeoff point per zone, the ceiling check, and each drone's GPS mission or room moves
/// with the reducer's lane and return indices.
public enum MissionPlanner {
    public static func plan(_ request: MissionPlanRequest) throws -> MissionPlan {
        let profile = request.profile
        let environment = try Environments.environmentOf(profile)
        let ids = request.droneIds
        let n = ids.count
        if n < 1 { throw refusal("drones_not_positive", Double(n)) }
        let maxDrones = environment == Environments.room ? PhoneParams.maxTelloDrones : PhoneParams.maxMavlinkDrones
        if n > maxDrones { throw refusal("too_many_drones", Double(n), Double(maxDrones)) }
        let scale: FleetScale
        if environment == Environments.room {
            let given = FieldOptions(
                areaM: request.areaM,
                altSlotsM: request.heightCm.map { [Double($0) / 100.0] },
                overlap: request.overlap,
                geofenceM: request.geofenceM
            )
            scale = try scaleFor(environment, nDrones: n, camera: request.camera, options: given)
        } else {
            let slots = fieldSlotsCm(n, lowestCm: request.heightCm).map { Double($0) / 100.0 }
            let options = FieldOptions(areaM: request.areaM, altSlotsM: slots, overlap: request.overlap, geofenceM: request.geofenceM)
            scale = try scaleFor(environment, nDrones: n, camera: request.camera, options: options)
        }
        let anchor = request.anchor
        if environment == Environments.field && anchor == nil { throw refusal("anchor_missing") }
        let zones = try ZonePlanner.plan(scale, droneIds: ids)

        let ceilingCm = zones.zones.map(\.altCm).max()! + Int(PlanParams.num("envelope.ceiling_margin_cm", profile))
        if ceilingCm > request.altitudeLimitCm {
            throw refusal("ceiling_above_altitude_limit", Double(ceilingCm), Double(request.altitudeLimitCm))
        }
        let ceilingNeedsConfirmation = Double(ceilingCm) > PlanParams.num("envelope.ceiling_cm", profile)
        let geofenceCm = Int(min(scale.geofenceCm.rounded(.up), PlanParams.num("envelope.max_geofence_cm", profile)))
        let origin = zones.zones[0]
        let drones: [DronePlan] = zones.zones.map { zone in
            let homeX = zone.xCm - origin.xCm
            let homeY = zone.yCm - origin.yCm
            let path = pathOf(zone.lanes)
            let lanes = laneStarts(zone.lanes)
            if environment == Environments.field {
                let mission = gpsItems(anchor!, homeX: homeX, homeY: homeY, zone: zone, path: path, lanes: lanes, profile: profile)
                return DronePlan(
                    id: zone.droneId, slotCm: zone.altCm, ceilingCm: ceilingCm, homeXCm: homeX, homeYCm: homeY,
                    geofenceCm: geofenceCm, moves: zone.lanes, path: path, items: mission.items,
                    laneItems: mission.laneItems, rtlItem: mission.items.count - 1
                )
            }
            return DronePlan(
                id: zone.droneId, slotCm: zone.altCm, ceilingCm: ceilingCm, homeXCm: homeX, homeYCm: homeY,
                geofenceCm: geofenceCm, moves: zone.lanes, path: path, items: [],
                laneItems: lanes.map(\.first), rtlItem: nil
            )
        }
        return MissionPlan(
            profile: profile, environment: environment, anchor: anchor, scale: scale, zones: zones, drones: drones,
            ceilingCm: ceilingCm, ceilingNeedsConfirmation: ceilingNeedsConfirmation
        )
    }

    /// The points the moves reach from the home, the home first.
    static func pathOf(_ moves: [Move]) -> [FramePoint] {
        var x = 0.0
        var y = 0.0
        var points = [FramePoint(x: x, y: y)]
        for m in moves {
            x += Double(m.direction.dxSign * m.distanceCm)
            y += Double(m.direction.dySign * m.distanceCm)
            points.append(FramePoint(x: x, y: y))
        }
        return points
    }

    /// The lanes of a move list as (first move, last move) index pairs: a lane is a maximal run of along-track moves
    /// in one direction; the sideways moves between lanes are connectors.
    static func laneStarts(_ moves: [Move]) -> [(first: Int, last: Int)] {
        var lanes: [(first: Int, last: Int)] = []
        var i = 0
        while i < moves.count {
            let d = moves[i].direction
            if d == .forward || d == .back {
                var j = i
                while j + 1 < moves.count && moves[j + 1].direction == d { j += 1 }
                lanes.append((i, j))
                i = j + 1
            } else {
                i += 1
            }
        }
        return lanes
    }

    private struct GpsMission {
        let items: [MissionItem]
        let laneItems: [Int]
    }

    /// A drone's GPS mission: `navTakeoff` to its slot over its home, `doChangeSpeed` to `move.speed_cm_s`, a waypoint
    /// at both ends of every lane (the collinear moves of a lane merged), and `navReturnToLaunch`.
    private static func gpsItems(
        _ anchor: PlanAnchor, homeX: Int, homeY: Int, zone: Zone, path: [FramePoint],
        lanes: [(first: Int, last: Int)], profile: String
    ) -> GpsMission {
        func at(_ p: FramePoint) -> LatLon { frameToLatLon(anchor, xCm: Double(homeX) + p.x, yCm: Double(homeY) + p.y) }
        let home = at(path[0])
        var items = [
            MissionItem(.navTakeoff, latE7: home.latE7, lonE7: home.lonE7, altCm: zone.altCm),
            MissionItem(.doChangeSpeed, speedCmS: Int(PlanParams.num("move.speed_cm_s", profile))),
        ]
        var laneItems: [Int] = []
        for (first, last) in lanes {
            laneItems.append(items.count)
            for p in [path[first], path[last + 1]] {
                let ll = at(p)
                items.append(MissionItem(.navWaypoint, latE7: ll.latE7, lonE7: ll.lonE7, altCm: zone.altCm))
            }
        }
        items.append(MissionItem(.navReturnToLaunch))
        return GpsMission(items: items, laneItems: laneItems)
    }
}
