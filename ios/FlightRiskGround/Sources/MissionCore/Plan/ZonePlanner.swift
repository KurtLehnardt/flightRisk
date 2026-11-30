/// A horizontal move direction relative to the plan heading; `wire` is the fleet protocol's name.
public enum MoveDirection: String, Equatable, Sendable, CaseIterable {
    case forward, back, right, left

    public var wire: String { rawValue }

    public var dxSign: Int {
        switch self {
        case .right: return 1
        case .left: return -1
        default: return 0
        }
    }

    public var dySign: Int {
        switch self {
        case .forward: return 1
        case .back: return -1
        default: return 0
        }
    }
}

/// One relative move of a lane plan, in centimetres.
public struct Move: Equatable, Sendable {
    public let direction: MoveDirection
    public let distanceCm: Int

    public init(_ direction: MoveDirection, _ distanceCm: Int) {
        self.direction = direction
        self.distanceCm = distanceCm
    }
}

/// One drone's zone on the shared grid, its altitude slot and its lanes (`coordinator.ZoneAssignment`).
public struct Zone: Equatable, Sendable {
    public let droneId: String
    public let xCm: Int
    public let yCm: Int
    public let wCm: Int
    public let hCm: Int
    public let altCm: Int
    public let lanes: [Move]
}

/// The zone split of a scale (`coordinator.FleetPlan` of `FleetCoordinator.plan()`), in centimetres.
public struct ZonePlan: Equatable, Sendable {
    public let zones: [Zone]
    public let widthCm: Int
    public let depthCm: Int
    public let gapCm: Int
    public let stripCm: Int
}

/// The coordinator's zone and lane generation (port of `FleetCoordinator.plan()`, with `split_parallel_track_zones`,
/// `generate_parallel_track` and `_split_long_move` of `search.py`).
///
/// Zones lie side by side across the width, separated by the scale's gap; each takes the next altitude slot in turn.
/// Every zone flies the same parallel track from its own near-left corner: strips along the depth, stepping right,
/// each leg split into moves of the room move range.
public enum ZonePlanner {
    public static func plan(_ scale: FleetScale, droneIds: [String]) throws -> ZonePlan {
        precondition(!droneIds.isEmpty, "the plan needs at least one drone")
        precondition(Set(droneIds).count == droneIds.count, "drone ids must be unique, got \(droneIds)")
        precondition(!scale.altSlotsCm.isEmpty, "the scale has no altitude slot")
        precondition(scale.geofenceCm.isFinite && scale.geofenceCm > 0, "the scale's geofence must be positive")
        if scale.widthCm <= 0 || scale.depthCm <= 0 {
            throw refusal("coordinator_area_not_positive", Double(scale.widthCm), Double(scale.depthCm))
        }
        if scale.stripCm <= 0 { throw refusal("coordinator_strip_not_positive", Double(scale.stripCm)) }
        if scale.zoneGapCm < 0 { throw refusal("coordinator_zone_gap_negative", Double(scale.zoneGapCm)) }
        let n = droneIds.count
        let zoneW = floorDiv(scale.widthCm - scale.zoneGapCm * (n - 1), n)
        if zoneW < PlanParams.moveMinCm(PhoneParams.profileTello) {
            throw refusal("coordinator_area_too_narrow", Double(scale.widthCm), Double(n), Double(scale.zoneGapCm))
        }
        // Each drone takes off at its own zone corner, so the sideways offset the reference's splitter adds for a
        // shared launch point is dropped and every zone flies the same pattern.
        let pattern = parallelTrack(widthCm: zoneW, depthCm: scale.depthCm, stripCm: scale.stripCm)
        let zones = droneIds.enumerated().map { i, id in
            Zone(
                droneId: id, xCm: i * (zoneW + scale.zoneGapCm), yCm: 0, wCm: zoneW, hCm: scale.depthCm,
                altCm: scale.altSlotsCm[i % scale.altSlotsCm.count], lanes: pattern
            )
        }
        return ZonePlan(zones: zones, widthCm: scale.widthCm, depthCm: scale.depthCm, gapCm: scale.zoneGapCm, stripCm: scale.stripCm)
    }

    /// The parallel track (lawnmower) of one zone (`search.generate_parallel_track`).
    static func parallelTrack(widthCm: Int, depthCm: Int, stripCm: Int) -> [Move] {
        let strips = max(1, floorDiv(widthCm, stripCm))
        var moves: [Move] = []
        var forward = true
        for i in 0..<strips {
            moves += splitLongMove(forward ? .forward : .back, totalCm: depthCm)
            if i < strips - 1 { moves += splitLongMove(.right, totalCm: stripCm) }
            forward.toggle()
        }
        return moves
    }

    /// A leg as moves of at most the longest room move, as long as possible; a remainder shorter than the shortest
    /// move is lengthened to it (`search._split_long_move`).
    static func splitLongMove(_ direction: MoveDirection, totalCm: Int) -> [Move] {
        let shortest = PlanParams.moveMinCm(PhoneParams.profileTello)
        let longest = PlanParams.roomMoveMaxCm()
        var moves: [Move] = []
        var remaining = totalCm
        while remaining > 0 {
            let segment = max(shortest, min(remaining, longest))
            moves.append(Move(direction, segment))
            remaining -= segment
        }
        return moves
    }
}
