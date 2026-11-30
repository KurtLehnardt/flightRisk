// The reducer's state value (spec.md section 4.1). Read-only outside MissionCore; only `step` makes a new one.

/// One registered drone, as the reducer tracks it.
public struct MissionDrone: Equatable, Sendable {
    public let id: String
    public let kind: LinkKind
    public internal(set) var state: DroneState
    /// Packets are arriving. False between `LinkDown` and the next `LinkUp`.
    public internal(set) var linkUp: Bool
    /// A control link exists from the first `LinkUp` on and stays when the link is down (`S-LANDALL`).
    public let hasControlLink: Bool
    /// The merged telemetry.
    public internal(set) var snapshot: TelemetrySnapshot
    /// The problem codes of its last preflight.
    public internal(set) var problems: [String]
    /// Its part of the current plan, or nil when it is not planned.
    public internal(set) var plan: PlanInputDrone?
    /// Its `Upload` or `Lanes` succeeded in this flight.
    public internal(set) var uploaded: Bool
    /// Its `Takeoff` was sent in this flight.
    public internal(set) var takeoffSent: Bool
    /// It awaits a `PreflightResult`.
    public internal(set) var awaitingPreflight: Bool
    /// A `Resume` was sent and its result has not come yet.
    public internal(set) var resumePending: Bool
    /// The time of its last `Land` command.
    public internal(set) var lastLandMs: Int64?

    init(id: String, kind: LinkKind) {
        self.id = id
        self.kind = kind
        state = .linked
        linkUp = true
        hasControlLink = true
        snapshot = TelemetrySnapshot()
        problems = []
        plan = nil
        uploaded = false
        takeoffSent = false
        awaitingPreflight = false
        resumePending = false
        lastLandMs = nil
    }
}

/// The whole mission: an immutable value.
public struct MissionState: Equatable, Sendable {
    public internal(set) var phase: MissionPhase
    /// Every registered drone, in registry order (the order of each drone's first `LinkUp`).
    public internal(set) var drones: [MissionDrone]
    /// The current plan, or nil before the first accepted `Plan`.
    public internal(set) var plan: PlanInput?
    /// The cap-off acknowledgement is active (`S-ALTITUDE`, spec.md section 4.10).
    public internal(set) var capAck: Bool
    /// Land all was pressed: every command other than `Land` is dropped until a new plan (R1).
    public internal(set) var landingMark: Bool
    /// The time of the last `Takeoff` of this flight.
    public internal(set) var lastTakeoffMs: Int64?

    public init() {
        phase = .idle
        drones = []
        plan = nil
        capAck = false
        landingMark = false
        lastTakeoffMs = nil
    }

    /// The registered drone with this id.
    public func drone(_ id: String) -> MissionDrone? {
        drones.first { $0.id == id }
    }

    /// The planned drones, in plan order.
    public var plannedDrones: [MissionDrone] {
        guard let plan else { return [] }
        return plan.drones.compactMap { drone($0.id) }
    }
}

/// The result of one reducer step.
public struct Step: Equatable, Sendable {
    public let state: MissionState
    /// The commands to execute, in order; `Log` entries are interleaved where they were decided.
    public let commands: [Command]

    public init(state: MissionState, commands: [Command]) {
        self.state = state
        self.commands = commands
    }
}
