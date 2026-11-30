// The mission reducer's states, events, commands and plan input (spec.md sections 4.2 to 4.6).

/// The mission state (spec.md section 4.2).
public enum MissionPhase: String, Equatable, Sendable, CaseIterable {
    case idle = "IDLE"
    case planned = "PLANNED"
    case checking = "CHECKING"
    case ready = "READY"
    case flying = "FLYING"
    case returning = "RETURNING"
    case done = "DONE"
    case landingAll = "LANDING_ALL"
}

/// Why a drone returns home.
public enum ReturnCause: String, Equatable, Sendable, CaseIterable {
    case battery
    case batteryStale = "battery_stale"
    case fence
    case lanesDone = "lanes_done"
    case end
    case found
}

/// Why a drone lands.
public enum LandCause: String, Equatable, Sendable, CaseIterable {
    case landAll = "land_all"
    case `operator`
    case critical
    case altitude
    case fence
    case link
    case takeoffFailed = "takeoff_failed"
    case lanesFailed = "lanes_failed"
    case returnFailed = "return_failed"
    case appStop = "app_stop"
}

/// One drone's state (spec.md section 4.2).
public indirect enum DroneState: Equatable, Sendable {
    /// Registered, on the ground, not (or no longer) checked.
    case linked
    /// Its last preflight found problems.
    case checkFailed
    /// Passed preflight; before Fly, or waiting for its takeoff.
    case ready
    /// Takeoff sent.
    case takingOff
    /// Mission started, before the first lane (uploaded missions only).
    case climbing
    /// On lane i of its zone.
    case lane(Int)
    /// Held on a match alert; `from` is the state a resume goes back to.
    case holding(from: DroneState)
    case returning(ReturnCause)
    case landing(LandCause)
    /// On the ground after the flight, or left out of this flight.
    case landed
    /// Link down; `prior` is the state it comes back to.
    case lost(prior: DroneState)
    /// The autopilot or a pilot changed mode; the phone sends only Land.
    case external

    /// The state as the case files write it: `NAME` or `NAME(arg)`.
    public var label: String {
        switch self {
        case .linked: return "LINKED"
        case .checkFailed: return "CHECK_FAILED"
        case .ready: return "READY"
        case .takingOff: return "TAKING_OFF"
        case .climbing: return "CLIMBING"
        case .lane(let index): return "LANE(\(index))"
        case .holding: return "HOLDING(alert)"
        case .returning(let cause): return "RETURNING(\(cause.rawValue))"
        case .landing(let cause): return "LANDING(\(cause.rawValue))"
        case .landed: return "LANDED"
        case .lost: return "LOST"
        case .external: return "EXTERNAL"
        }
    }

    /// `LINKED`, `READY` or `CHECK_FAILED`.
    public var isGround: Bool {
        switch self {
        case .linked, .ready, .checkFailed: return true
        default: return false
        }
    }

    /// Under mission control: `TAKING_OFF`, `CLIMBING`, `LANE` or `HOLDING`.
    public var isControlled: Bool {
        self == .takingOff || isAirborneControlled
    }

    /// Under mission control and known to be in the air: `CLIMBING`, `LANE` or `HOLDING`.
    public var isAirborneControlled: Bool {
        switch self {
        case .climbing, .lane, .holding: return true
        default: return false
        }
    }

    /// Land decisions apply here: controlled or `RETURNING`.
    var isLandRule: Bool {
        if case .returning = self { return true }
        return isControlled
    }

    /// A mode the phone did not command is judged here (R8): land-rule states or `LANDING`.
    var isModeJudged: Bool {
        if case .landing = self { return true }
        return isLandRule
    }

    /// A drone here that reports on-ground and disarmed has landed.
    var isTouchdown: Bool {
        switch self {
        case .climbing, .lane, .holding, .returning, .landing, .external: return true
        default: return false
        }
    }

    /// In the air or possibly in the air. A `LOST` drone is in flight when its prior state is.
    public var isInFlight: Bool {
        if case .lost(let prior) = self { return prior.isInFlight }
        return self == .takingOff || isTouchdown
    }
}

/// The control link a drone's adapter declares in `LinkUp` (`tello` or `mavlink`). The reducer never branches on the
/// name: it reads these behaviour flags, which hold the differences between the Tello and MAVLink columns of the
/// rules (spec.md section 4.7). The name only selects them.
public struct LinkKind: Hashable, Sendable {
    public let name: String
    /// The vehicle flies an uploaded mission: Fly sends `Upload`, the takeoff climbs into the whole mission, and the
    /// lane progress comes from the reported mission item. Otherwise Fly sends `Lanes` and the phone flies the moves
    /// after the takeoff (`StartLanes`).
    public let uploadsMission: Bool
    /// The vehicle has no ground-station failsafe, so the phone lands it itself when the link goes (R7, repeated while
    /// lost) or the app stops. Otherwise the autopilot's GCS failsafe returns it and the phone sends nothing.
    public let phoneLandsOnLoss: Bool
    /// A fence breach lands in place (dead-reckoned position). Otherwise it returns home (GPS position).
    public let fenceLands: Bool

    public init(name: String, uploadsMission: Bool, phoneLandsOnLoss: Bool, fenceLands: Bool) {
        self.name = name
        self.uploadsMission = uploadsMission
        self.phoneLandsOnLoss = phoneLandsOnLoss
        self.fenceLands = fenceLands
    }

    /// The development drone: phone-driven moves over its own Wi-Fi.
    public static let tello = LinkKind(name: "tello", uploadsMission: false, phoneLandsOnLoss: true, fenceLands: true)
    /// PX4 and ArduPilot units over MAVLink 2.
    public static let mavlink = LinkKind(name: "mavlink", uploadsMission: true, phoneLandsOnLoss: false, fenceLands: false)

    public static let all: [LinkKind] = [tello, mavlink]

    /// The kind with this wire name, or nil.
    public static func named(_ name: String) -> LinkKind? {
        all.first { $0.name == name }
    }
}

/// What the planner hands an adapter for one drone: MAVLink mission items or Tello moves. The reducer never reads it;
/// it passes it unchanged in `Upload` or `Lanes`. The planner's `DronePlan` conforms, and so do string arrays (the case files
/// and tests build empty routes with them). It matches the Kotlin `DroneRoute` marker interface.
public protocol DroneRoute: Sendable {
    func isSameRoute(as other: any DroneRoute) -> Bool
}

extension DroneRoute where Self: Equatable {
    public func isSameRoute(as other: any DroneRoute) -> Bool {
        (other as? Self) == self
    }
}

extension Array: DroneRoute where Element == String {}

/// A drone's planned route, carried opaquely through the reducer.
public struct PlanRoute: Equatable, Sendable {
    public let payload: any DroneRoute

    public init(_ payload: any DroneRoute) {
        self.payload = payload
    }

    /// No items or moves (the case files build routes this way).
    public static let empty = PlanRoute([String]())

    public static func == (a: PlanRoute, b: PlanRoute) -> Bool {
        a.payload.isSameRoute(as: b.payload)
    }
}

/// One drone of the plan input, in takeoff order (spec.md section 4.5).
public struct PlanInputDrone: Equatable, Sendable {
    public let id: String
    public let kind: LinkKind
    public let slotCm: Int
    public let ceilingCm: Int
    public let homeXCm: Int
    public let homeYCm: Int
    /// Half-width of its square fence.
    public let geofenceCm: Int
    public let fenceMarginCm: Int
    /// Its return floor after any change.
    public let floorPct: Int
    public let criticalPct: Int
    /// The age at which a battery reading is stale, or nil when the stale rule does not apply.
    public let batteryStaleMs: Int64?
    /// The index of the first item or move of each lane.
    public let laneItems: [Int]
    /// The index of the final return item, or nil.
    public let rtlItem: Int?
    /// The MAVLink items or Tello moves.
    public let route: PlanRoute

    public init(
        id: String, kind: LinkKind, slotCm: Int, ceilingCm: Int, homeXCm: Int, homeYCm: Int, geofenceCm: Int,
        fenceMarginCm: Int, floorPct: Int, criticalPct: Int, batteryStaleMs: Int64?, laneItems: [Int], rtlItem: Int?,
        route: PlanRoute = .empty
    ) {
        self.id = id
        self.kind = kind
        self.slotCm = slotCm
        self.ceilingCm = ceilingCm
        self.homeXCm = homeXCm
        self.homeYCm = homeYCm
        self.geofenceCm = geofenceCm
        self.fenceMarginCm = fenceMarginCm
        self.floorPct = floorPct
        self.criticalPct = criticalPct
        self.batteryStaleMs = batteryStaleMs
        self.laneItems = laneItems
        self.rtlItem = rtlItem
        self.route = route
    }
}

/// The plan input (spec.md section 4.5).
public struct PlanInput: Equatable, Sendable {
    public let mission: String
    public let takeoffStaggerMs: Int64
    /// True when this mission's plan carries a valid cap-off acknowledgement.
    public let capAck: Bool
    public let drones: [PlanInputDrone]

    public init(mission: String, takeoffStaggerMs: Int64, capAck: Bool, drones: [PlanInputDrone]) {
        self.mission = mission
        self.takeoffStaggerMs = takeoffStaggerMs
        self.capAck = capAck
        self.drones = drones
    }
}

/// A drone's last known telemetry (spec.md section 4.6). Every key starts nil.
public struct TelemetrySnapshot: Equatable, Sendable {
    public var airborne: Bool?
    public var armed: Bool?
    /// Plan-frame position.
    public var xCm: Int?
    public var yCm: Int?
    /// Altitude above home.
    public var altCm: Int?
    public var batteryPct: Int?
    /// The runner's clock time of the battery reading.
    public var batteryAtMs: Int64?
    /// The autopilot mode name.
    public var mode: String?
    /// Whether the vehicle is in the mode role the phone commanded; nil on Tello.
    public var commanded: Bool?
    /// The plan's item index (MAVLink) or the index of the move being flown (Tello).
    public var missionItem: Int?
    public var latE7: Int?
    public var lonE7: Int?

    public init() {}
}

/// One key of a telemetry update: keep the stored value, or replace it (nil included).
public enum SnapshotPatch<Value: Equatable & Sendable>: Equatable, Sendable {
    case keep
    case set(Value?)

    func applied(to stored: Value?) -> Value? {
        switch self {
        case .keep: return stored
        case .set(let value): return value
        }
    }
}

/// A `Telemetry` event's snapshot: a key that is set replaces the stored value, nil included, and a kept key keeps it.
public struct TelemetryUpdate: Equatable, Sendable {
    public var airborne: SnapshotPatch<Bool> = .keep
    public var armed: SnapshotPatch<Bool> = .keep
    public var xCm: SnapshotPatch<Int> = .keep
    public var yCm: SnapshotPatch<Int> = .keep
    public var altCm: SnapshotPatch<Int> = .keep
    public var batteryPct: SnapshotPatch<Int> = .keep
    public var batteryAtMs: SnapshotPatch<Int64> = .keep
    public var mode: SnapshotPatch<String> = .keep
    public var commanded: SnapshotPatch<Bool> = .keep
    public var missionItem: SnapshotPatch<Int> = .keep
    public var latE7: SnapshotPatch<Int> = .keep
    public var lonE7: SnapshotPatch<Int> = .keep

    /// An update that keeps every key.
    public init() {}

    /// An update that sets every key to the snapshot's value.
    public init(replacingWith snapshot: TelemetrySnapshot) {
        airborne = .set(snapshot.airborne)
        armed = .set(snapshot.armed)
        xCm = .set(snapshot.xCm)
        yCm = .set(snapshot.yCm)
        altCm = .set(snapshot.altCm)
        batteryPct = .set(snapshot.batteryPct)
        batteryAtMs = .set(snapshot.batteryAtMs)
        mode = .set(snapshot.mode)
        commanded = .set(snapshot.commanded)
        missionItem = .set(snapshot.missionItem)
        latE7 = .set(snapshot.latE7)
        lonE7 = .set(snapshot.lonE7)
    }

    /// `stored` with this update merged in.
    public func merged(into stored: TelemetrySnapshot) -> TelemetrySnapshot {
        var out = stored
        out.airborne = airborne.applied(to: stored.airborne)
        out.armed = armed.applied(to: stored.armed)
        out.xCm = xCm.applied(to: stored.xCm)
        out.yCm = yCm.applied(to: stored.yCm)
        out.altCm = altCm.applied(to: stored.altCm)
        out.batteryPct = batteryPct.applied(to: stored.batteryPct)
        out.batteryAtMs = batteryAtMs.applied(to: stored.batteryAtMs)
        out.mode = mode.applied(to: stored.mode)
        out.commanded = commanded.applied(to: stored.commanded)
        out.missionItem = missionItem.applied(to: stored.missionItem)
        out.latE7 = latE7.applied(to: stored.latE7)
        out.lonE7 = lonE7.applied(to: stored.lonE7)
        return out
    }
}

/// The adapter operation a `CommandResult` reports on.
public enum ResultCommand: String, Equatable, Sendable, CaseIterable {
    case upload
    case lanes
    case takeoff
    case startLanes = "start_lanes"
    case hold
    case resume
    case returnHome = "return_home"
    case land
}

/// How an adapter operation ended.
public enum CommandOutcome: String, Equatable, Sendable, CaseIterable {
    case ok
    /// The vehicle said no, or a guard landed the drone.
    case refused
    case timeout
}

/// The reducer's events (spec.md section 4.3).
public enum Event: Equatable, Sendable {
    case linkUp(id: String, kind: LinkKind)
    case linkDown(id: String)
    case plan(PlanInput)
    case check
    case preflightResult(id: String, problems: [String])
    case fly(targetSet: Bool)
    case endAll
    case landAll
    case landOne(id: String)
    case resume(id: String)
    /// `scorePm` is the score times 1000, rounded half up.
    case matchAlert(id: String, scorePm: Int, latE7: Int?, lonE7: Int?)
    case notThem(id: String)
    case found(id: String, latE7: Int?, lonE7: Int?)
    case telemetry(id: String, update: TelemetryUpdate)
    case commandResult(id: String, cmd: ResultCommand, outcome: CommandOutcome)
    case tick
    case appStop
}

/// The reducer's commands (spec.md section 4.4).
public enum Command: Equatable, Sendable {
    case runPreflight(id: String)
    case upload(id: String, route: PlanRoute)
    case lanes(id: String, route: PlanRoute)
    case takeoff(id: String, slotCm: Int)
    case startLanes(id: String)
    case hold(id: String)
    case resume(id: String)
    case returnHome(id: String, cause: ReturnCause)
    case land(id: String, cause: LandCause)
    case log(MissionLogEntry)

    /// The drone the command is for, or nil for a log entry.
    public var droneId: String? {
        switch self {
        case .runPreflight(let id), .upload(let id, _), .lanes(let id, _), .takeoff(let id, _), .startLanes(let id),
             .hold(let id), .resume(let id), .returnHome(let id, _), .land(let id, _):
            return id
        case .log:
            return nil
        }
    }
}

extension DronePlan: DroneRoute {}
