// The mission reducer (spec.md section 4): a pure, total function of the state, one event and the runner's clock time.
// It does no I/O, reads no clock and starts no thread. An event that does not apply is ignored (same state, no
// commands), never an error. It mirrors the Kotlin reducer in mobile/mission/.../machine/MissionReducer.kt.

/// A Tello that is lost while landing gets another `Land` this often (R7).
public let telloLandRepeatMs: Int64 = 1000

/// The state before the first event.
public func initialState() -> MissionState {
    MissionState()
}

/// Applies `event` at the runner's clock time `nowMs` (spec.md sections 4.8 and 4.9).
public func step(_ state: MissionState, _ event: Event, nowMs: Int64) -> Step {
    var work = MissionWork(state: state, now: nowMs)
    work.apply(event)
    work.afterStep()
    let commands: [Command]
    if work.state.landingMark {
        // R1: after Land all, every command except `Land` is dropped; log entries stay.
        commands = work.out.filter {
            switch $0 {
            case .land, .log: return true
            default: return false
            }
        }
    } else {
        commands = work.out
    }
    return Step(state: work.state, commands: commands)
}

/// True when any registered drone has a control link (`S-LANDALL`). It reads nothing else: not the search, not the
/// mission state.
public func landAllEnabled(_ state: MissionState) -> Bool {
    state.drones.contains { $0.hasControlLink }
}

/// One step's working state and output.
private struct MissionWork {
    var state: MissionState
    let now: Int64
    var out: [Command] = []

    init(state: MissionState, now: Int64) {
        self.state = state
        self.now = now
    }

    // MARK: helpers

    private func index(_ id: String) -> Int? {
        state.drones.firstIndex { $0.id == id }
    }

    /// The registry indices of the planned drones, in plan order.
    private func plannedIndices() -> [Int] {
        guard let plan = state.plan else { return [] }
        return plan.drones.compactMap { index($0.id) }
    }

    private mutating func send(_ command: Command) {
        out.append(command)
    }

    private mutating func log(_ kind: String, _ drone: String?, _ data: [String: MissionLogValue] = [:]) {
        out.append(.log(MissionLogEntry(kind: kind, drone: drone, data: data)))
    }

    /// A drone in flight, a lost one included.
    private func inFlight(_ drone: MissionDrone) -> Bool {
        drone.state.isInFlight
    }

    /// A land decision: `Land` now, and `LANDING` (for a lost drone, as the state it comes back to).
    private mutating func land(_ i: Int, _ cause: LandCause) {
        let id = state.drones[i].id
        send(.land(id: id, cause: cause))
        state.drones[i].lastLandMs = now
        if case .lost = state.drones[i].state {
            state.drones[i].state = .lost(prior: .landing(cause))
        } else {
            state.drones[i].state = .landing(cause)
        }
        log("land", id, ["cause": .string(cause.rawValue)])
    }

    /// A return decision.
    private mutating func returnHome(_ i: Int, _ cause: ReturnCause) {
        let id = state.drones[i].id
        send(.returnHome(id: id, cause: cause))
        state.drones[i].state = .returning(cause)
        log("return", id, ["cause": .string(cause.rawValue)])
    }

    /// Fence (R6, `S-GEOFENCE`). An unknown position is no breach.
    private func fenceBreach(_ drone: MissionDrone, _ plan: PlanInputDrone) -> Bool {
        guard let x = drone.snapshot.xCm, let y = drone.snapshot.yCm else { return false }
        let reach = plan.geofenceCm + plan.fenceMarginCm
        return abs(x - plan.homeXCm) > reach || abs(y - plan.homeYCm) > reach
    }

    /// Stale battery (R5): only where the plan sets a stale time.
    private func batteryStale(_ drone: MissionDrone, _ plan: PlanInputDrone) -> Bool {
        guard let limit = plan.batteryStaleMs else { return false }
        guard let at = drone.snapshot.batteryAtMs else { return true }
        return now - at >= limit
    }

    // MARK: dispatch

    mutating func apply(_ event: Event) {
        switch event {
        case .linkUp(let id, let kind): onLinkUp(id, kind)
        case .linkDown(let id): onLinkDown(id)
        case .plan(let input): onPlan(input)
        case .check: onCheck()
        case .preflightResult(let id, let problems): onPreflightResult(id, problems)
        case .fly(let targetSet): onFly(targetSet)
        case .endAll:
            if state.phase == .flying { endAll(.end) }
        case .landAll: onLandAll()
        case .landOne(let id):
            if let i = index(id), state.drones[i].hasControlLink { land(i, .operator) }
        case .resume(let id): resume(id)
        case .matchAlert(let id, let scorePm, let lat, let lon): onMatchAlert(id, scorePm, lat, lon)
        case .notThem(let id): resume(id)
        case .found(let id, let lat, let lon): onFound(id, lat, lon)
        case .telemetry(let id, let update): onTelemetry(id, update)
        case .commandResult(let id, let cmd, let outcome): onCommandResult(id, cmd, outcome)
        case .tick: onTick()
        case .appStop: onAppStop()
        }
    }

    // MARK: links

    private mutating func onLinkUp(_ id: String, _ kind: LinkKind) {
        guard let i = index(id) else {
            state.drones.append(MissionDrone(id: id, kind: kind))
            log("link", id, ["up": .bool(true)])
            return
        }
        if state.drones[i].linkUp { return }
        state.drones[i].linkUp = true
        log("link", id, ["up": .bool(true)])
        guard case .lost(let back) = state.drones[i].state else { return }
        switch back {
        case .linked, .ready, .checkFailed:
            state.drones[i].state = .linked
        case .landing(let cause):
            state.drones[i].state = back
            send(.land(id: id, cause: cause))
            state.drones[i].lastLandMs = now
        case .returning(let cause) where cause != .lanesDone:
            state.drones[i].state = back
            send(.returnHome(id: id, cause: cause))
        default:
            state.drones[i].state = back
        }
    }

    private mutating func onLinkDown(_ id: String) {
        guard let i = index(id), state.drones[i].linkUp else { return }
        state.drones[i].linkUp = false
        log("link", id, ["up": .bool(false)])
        let current = state.drones[i].state
        if case .landed = current { return }
        if case .lost = current { return }
        if current.isGround {
            if (state.phase == .flying || state.phase == .returning) && state.drones[i].plan != nil {
                state.drones[i].state = .landed
            } else {
                state.drones[i].state = .lost(prior: current)
            }
            state.drones[i].awaitingPreflight = false
            return
        }
        if state.drones[i].kind.phoneLandsOnLoss {
            var cause = LandCause.link
            if case .landing(let existing) = current { cause = existing }
            state.drones[i].state = .lost(prior: current)
            land(i, cause)
        } else {
            state.drones[i].state = .lost(prior: current)
        }
    }

    // MARK: plan, check, fly

    private mutating func onPlan(_ input: PlanInput) {
        if state.phase == .flying || state.phase == .returning { return }
        if state.drones.contains(where: { inFlight($0) }) { return }
        for spec in input.drones {
            guard let i = index(spec.id), state.drones[i].kind == spec.kind else { return }
        }
        state.plan = input
        state.phase = .planned
        state.landingMark = false
        state.capAck = input.capAck
        state.lastTakeoffMs = nil
        for i in state.drones.indices {
            state.drones[i].plan = nil
            state.drones[i].uploaded = false
            state.drones[i].takeoffSent = false
            state.drones[i].awaitingPreflight = false
            state.drones[i].resumePending = false
            state.drones[i].problems = []
            if case .lost = state.drones[i].state {
                state.drones[i].state = .lost(prior: .linked)
            } else {
                state.drones[i].state = .linked
            }
        }
        for spec in input.drones {
            if let i = index(spec.id) { state.drones[i].plan = spec }
        }
        log("plan", nil, ["drones": .int(input.drones.count), "cap_ack": .bool(state.capAck)])
    }

    private mutating func finishCheck() {
        let planned = plannedIndices()
        if planned.contains(where: { state.drones[$0].awaitingPreflight }) { return }
        let allReady = planned.allSatisfy { state.drones[$0].state == .ready }
        state.phase = allReady ? .ready : .planned
    }

    private mutating func onCheck() {
        guard state.phase == .planned || state.phase == .checking || state.phase == .ready else { return }
        state.phase = .checking
        for i in plannedIndices() {
            let waits = state.drones[i].linkUp && state.drones[i].state.isGround
            state.drones[i].awaitingPreflight = waits
            if waits {
                state.drones[i].state = .linked
                state.drones[i].problems = []
                send(.runPreflight(id: state.drones[i].id))
            }
        }
        finishCheck()
    }

    private mutating func onPreflightResult(_ id: String, _ problems: [String]) {
        guard let i = index(id), state.phase == .checking, state.drones[i].awaitingPreflight else { return }
        state.drones[i].awaitingPreflight = false
        state.drones[i].problems = problems
        state.drones[i].state = problems.isEmpty ? .ready : .checkFailed
        log("preflight", id, ["ok": .bool(problems.isEmpty), "problems": .strings(problems)])
        finishCheck()
    }

    private mutating func onFly(_ targetSet: Bool) {
        guard state.phase == .ready, targetSet else { return }
        state.phase = .flying
        for i in plannedIndices() {
            guard let plan = state.drones[i].plan else { continue }
            let id = state.drones[i].id
            send(state.drones[i].kind.uploadsMission ? .upload(id: id, route: plan.route) : .lanes(id: id, route: plan.route))
        }
    }

    // MARK: operator

    /// End all (R11, R12): every controlled planned drone returns home.
    private mutating func endAll(_ cause: ReturnCause) {
        state.phase = .returning
        for i in state.drones.indices {
            if state.drones[i].plan == nil { continue }
            let current = state.drones[i].state
            if current.isControlled {
                returnHome(i, cause)
            } else if current == .ready && !state.drones[i].takeoffSent {
                state.drones[i].state = .landed
            } else if case .lost(let prior) = current, prior.isControlled {
                state.drones[i].state = .lost(prior: .returning(cause))
            }
        }
    }

    private mutating func onFound(_ id: String, _ lat: Int?, _ lon: Int?) {
        guard state.phase == .flying else { return }
        log("found", id, ["lat_e7": .optional(lat), "lon_e7": .optional(lon)])
        endAll(.found)
    }

    private mutating func onLandAll() {
        state.landingMark = true
        state.phase = .landingAll
        let targets = state.drones.indices.filter { state.drones[$0].hasControlLink }
        log("land_all", nil, ["drones": .int(targets.count)])
        for i in targets { land(i, .landAll) }
    }

    private mutating func onAppStop() {
        for i in state.drones.indices {
            if state.drones[i].kind.phoneLandsOnLoss && inFlight(state.drones[i]) { land(i, .appStop) }
        }
    }

    // MARK: search

    private mutating func onMatchAlert(_ id: String, _ scorePm: Int, _ lat: Int?, _ lon: Int?) {
        guard let i = index(id), state.phase == .flying, state.drones[i].plan != nil else { return }
        log("alert", id, ["score_pm": .int(scorePm), "lat_e7": .optional(lat), "lon_e7": .optional(lon)])
        if state.drones[i].state.isClimbingOrLane {
            state.drones[i].resumePending = false
            state.drones[i].state = .holding(from: state.drones[i].state)
            send(.hold(id: id))
            log("hold", id, ["cause": .string("alert")])
        }
    }

    /// `NotThem` or `Resume` (R10): back to the held-from state.
    private mutating func resume(_ id: String) {
        guard let i = index(id), state.phase == .flying, case .holding(let back) = state.drones[i].state else { return }
        state.drones[i].resumePending = true
        state.drones[i].state = back
        send(.resume(id: id))
        log("resume", id)
    }

    // MARK: results

    private mutating func onCommandResult(_ id: String, _ cmd: ResultCommand, _ outcome: CommandOutcome) {
        guard let i = index(id) else { return }
        let ok = outcome == .ok
        let current = state.drones[i].state
        switch cmd {
        case .upload, .lanes:
            if state.phase == .flying, current == .ready, state.drones[i].plan != nil, !state.drones[i].takeoffSent {
                if ok { state.drones[i].uploaded = true } else { state.drones[i].state = .landed }
            }
        case .takeoff:
            guard current == .takingOff else { return }
            if !ok {
                land(i, .takeoffFailed)
            } else if !state.drones[i].kind.uploadsMission {
                state.drones[i].state = .lane(0)
                send(.startLanes(id: id))
                log("lane", id, ["lane": .int(0)])
            } else {
                state.drones[i].state = .climbing
            }
        case .startLanes:
            if state.drones[i].kind.uploadsMission { return }
            switch current {
            case .lane, .holding:
                if ok { returnHome(i, .lanesDone) } else { land(i, .lanesFailed) }
            default:
                return
            }
        case .hold:
            if case .holding(let back) = current, !ok { state.drones[i].state = back }
        case .resume:
            if state.drones[i].resumePending && current.isClimbingOrLane {
                state.drones[i].resumePending = false
                if !ok { state.drones[i].state = .holding(from: current) }
            }
        case .returnHome:
            if case .returning = current, !ok { land(i, .returnFailed) }
        case .land:
            // The adapter already escalated; the UI shows the result.
            break
        }
    }

    // MARK: telemetry

    private mutating func onTelemetry(_ id: String, _ update: TelemetryUpdate) {
        guard let i = index(id) else { return }
        state.drones[i].snapshot = update.merged(into: state.drones[i].snapshot)
        let snap = state.drones[i].snapshot
        let current = state.drones[i].state
        if case .lost = current { return }
        // 1. Touchdown.
        if current.isTouchdown && snap.airborne == false && snap.armed == false {
            state.drones[i].state = .landed
            log("land", id, ["landed": .bool(true)])
            return
        }
        // 2. R8: a mode the phone did not command.
        if current.isModeJudged && snap.commanded == false {
            state.drones[i].state = .external
            log("external", id, ["mode": .optional(snap.mode)])
            return
        }
        // 3. Only a planned drone goes on.
        guard let plan = state.drones[i].plan else { return }
        // 4. Land decisions: R3, R4, then R6 where a breach lands.
        if current.isLandRule {
            if let pct = snap.batteryPct, pct <= plan.criticalPct {
                log("battery", id, ["pct": .int(pct)])
                land(i, .critical)
                return
            }
            if let alt = snap.altCm, alt > plan.ceilingCm {
                land(i, .altitude)
                return
            }
            if state.drones[i].kind.fenceLands && fenceBreach(state.drones[i], plan) {
                log("fence", id, ["x_cm": .optional(snap.xCm), "y_cm": .optional(snap.yCm)])
                land(i, .fence)
                return
            }
        }
        // 5. Return decisions: R5 floor, R5 stale, then R6 where a breach returns.
        if current.isControlled && returnRules(i, plan) { return }
        // 6. Progress.
        if current.isClimbingOrLane, let item = snap.missionItem { progress(i, plan, current, item) }
    }

    private mutating func returnRules(_ i: Int, _ plan: PlanInputDrone) -> Bool {
        let drone = state.drones[i]
        let snap = drone.snapshot
        if let pct = snap.batteryPct, pct <= plan.floorPct {
            log("battery", drone.id, ["pct": .int(pct)])
            returnHome(i, .battery)
            return true
        }
        if drone.state.isAirborneControlled && batteryStale(drone, plan) {
            log("battery", drone.id, ["pct": .null])
            returnHome(i, .batteryStale)
            return true
        }
        if !drone.kind.fenceLands && fenceBreach(drone, plan) {
            log("fence", drone.id, ["x_cm": .optional(snap.xCm), "y_cm": .optional(snap.yCm)])
            returnHome(i, .fence)
            return true
        }
        return false
    }

    /// Lane progress (R12): at or after `rtlItem` the uploaded mission is returning by itself; otherwise the lane is
    /// the last one whose first item is at or below `item`. Never moves a drone back to `CLIMBING`.
    private mutating func progress(_ i: Int, _ plan: PlanInputDrone, _ current: DroneState, _ item: Int) {
        let id = state.drones[i].id
        if let rtl = plan.rtlItem, item >= rtl {
            state.drones[i].state = .returning(.lanesDone)
            log("return", id, ["cause": .string(ReturnCause.lanesDone.rawValue)])
            return
        }
        var lane: Int?
        for (index, start) in plan.laneItems.enumerated() where item >= start { lane = index }
        guard let reached = lane else { return }
        if current == .lane(reached) { return }
        state.drones[i].state = .lane(reached)
        log("lane", id, ["lane": .int(reached)])
    }

    // MARK: tick

    private mutating func onTick() {
        for i in state.drones.indices {
            let drone = state.drones[i]
            if drone.kind.phoneLandsOnLoss, case .lost(let back) = drone.state, case .landing(let cause) = back {
                if drone.lastLandMs == nil || now - (drone.lastLandMs ?? 0) >= telloLandRepeatMs {
                    send(.land(id: drone.id, cause: cause))
                    state.drones[i].lastLandMs = now
                }
                continue
            }
            guard let plan = drone.plan else { continue }
            if drone.state.isAirborneControlled && drone.linkUp && batteryStale(drone, plan) {
                log("battery", drone.id, ["pct": .null])
                returnHome(i, .batteryStale)
            }
        }
    }

    // MARK: after every step (spec.md section 4.9)

    mutating func afterStep() {
        let planned = plannedIndices()
        // 1. A READY mission with a planned drone that is not READY falls back to PLANNED.
        if state.phase == .ready && planned.contains(where: { state.drones[$0].state != .ready }) {
            state.phase = .planned
        }
        // 2. Takeoff scheduler (M-STAGGER): at most one takeoff per step, in plan order.
        if state.phase == .flying, let plan = state.plan {
            let head = planned.first { state.drones[$0].state == .ready && !state.drones[$0].takeoffSent }
            if let head, state.drones[head].uploaded,
               state.lastTakeoffMs == nil || now - (state.lastTakeoffMs ?? 0) >= plan.takeoffStaggerMs {
                let slot = state.drones[head].plan?.slotCm ?? 0
                state.drones[head].takeoffSent = true
                state.lastTakeoffMs = now
                send(.takeoff(id: state.drones[head].id, slotCm: slot))
                state.drones[head].state = .takingOff
                log("takeoff", state.drones[head].id, ["slot_cm": .int(slot)])
            }
        }
        // 3. R13: every planned drone landed.
        if state.plan != nil,
           state.phase == .flying || state.phase == .returning || state.phase == .landingAll,
           planned.allSatisfy({ state.drones[$0].state == .landed }) {
            state.phase = .done
            state.capAck = false
            log("done", nil, ["landed": .int(planned.count)])
        }
    }
}

extension DroneState {
    /// `CLIMBING` or `LANE`.
    var isClimbingOrLane: Bool {
        switch self {
        case .climbing, .lane: return true
        default: return false
        }
    }
}
