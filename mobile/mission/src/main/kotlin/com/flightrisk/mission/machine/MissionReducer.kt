package com.flightrisk.mission.machine

import com.flightrisk.mission.log.LogEntry
import com.flightrisk.mission.log.LogKind

/*
 * The mission reducer of spec section 4: a pure, total function of the state, one event and the
 * runner's clock time. It does no I/O, reads no clock and starts no thread. An event that does not
 * apply is ignored (same state, no commands), never an error.
 */

/** A Tello that is lost while landing gets another `Land` this often (R7). */
const val TELLO_LAND_REPEAT_MS: Long = 1000

/** The state before the first event. */
fun initialState(): MissionState = MissionState(
    phase = MissionPhase.IDLE,
    plan = null,
    drones = emptyList(),
    capAck = false,
    landingMark = false,
    lastTakeoffMs = null,
)

/** Applies [event] at the runner's clock time [nowMs] (spec sections 4.8 and 4.9). */
fun step(state: MissionState, event: Event, nowMs: Long): Step {
    val work = Work(state, nowMs)
    work.apply(event)
    work.afterStep()
    val commands = if (work.mark) {
        work.out.filter { it is DroneCommand.Land || it is Command.Log }
    } else {
        work.out.toList()
    }
    return Step(work.freeze(), commands)
}

/** True when any registered drone has a control link (`S-LANDALL`). It reads nothing else. */
fun landAllEnabled(state: MissionState): Boolean = state.drones.any { it.controlLink }

// -- State sets of spec section 4.2 -------------------------------------------------------------------------------------

private val DroneState.isGround: Boolean
    get() = this is DroneState.Linked || this is DroneState.Ready || this is DroneState.CheckFailed

/** Under mission control: return decisions apply here. */
private val DroneState.isControlled: Boolean
    get() = this is DroneState.TakingOff || isAirborneControlled

/** Under mission control and known to be in the air: the stale-battery rule applies here (R5). */
private val DroneState.isAirborneControlled: Boolean
    get() = this is DroneState.Climbing || this is DroneState.Lane || this is DroneState.Holding

/** Land decisions apply here. */
private val DroneState.isLandRule: Boolean
    get() = isControlled || this is DroneState.Returning

/** A mode change the phone did not command is judged here (R8). */
private val DroneState.isModeJudged: Boolean
    get() = isLandRule || this is DroneState.Landing

/** A drone in one of these states that reports on-ground and disarmed has landed. */
private val DroneState.isTouchdown: Boolean
    get() = isAirborneControlled || this is DroneState.Returning || this is DroneState.Landing ||
        this is DroneState.External

private val DroneState.isInFlight: Boolean
    get() = isTouchdown || this is DroneState.TakingOff

private fun DroneState.isClimbingOrLane(): Boolean = this is DroneState.Climbing || this is DroneState.Lane

// -- Working copy ------------------------------------------------------------------------------------------------------

/** A mutable copy of one [DroneStatus] for the length of one step. */
private class WorkDrone(
    val id: String,
    val kind: DroneKind,
    var link: Boolean = true,
    var control: Boolean = true,
    var state: DroneState = DroneState.Linked,
    var prior: DroneState? = null,
    var snap: Snapshot = Snapshot(),
    var plan: PlanDrone? = null,
    var problems: List<String> = emptyList(),
    var uploaded: Boolean = false,
    var takeoffSent: Boolean = false,
    var awaiting: Boolean = false,
    var heldFrom: DroneState? = null,
    var resumePending: Boolean = false,
    var lastLandMs: Long? = null,
) {
    constructor(s: DroneStatus) : this(
        s.id, s.kind, s.linkUp, s.controlLink, s.state, s.prior, s.snapshot, s.plan, s.problems, s.uploaded,
        s.takeoffSent, s.awaitingPreflight, s.heldFrom, s.resumePending, s.lastLandMs,
    )

    /** A lost drone counts as in flight when the state it comes back to is. */
    val inFlight: Boolean get() = state.isInFlight || (state is DroneState.Lost && prior?.isInFlight == true)

    fun freeze(): DroneStatus = DroneStatus(
        id = id, kind = kind, linkUp = link, controlLink = control, state = state, prior = prior, snapshot = snap,
        plan = plan, problems = problems, uploaded = uploaded, takeoffSent = takeoffSent,
        awaitingPreflight = awaiting, heldFrom = heldFrom, resumePending = resumePending, lastLandMs = lastLandMs,
    )
}

/** One step's working state and output. */
private class Work(state: MissionState, private val now: Long) {
    var phase: MissionPhase = state.phase
    var plan: PlanInput? = state.plan
    val drones: LinkedHashMap<String, WorkDrone> = LinkedHashMap<String, WorkDrone>().apply {
        for (d in state.drones) put(d.id, WorkDrone(d))
    }
    var mark: Boolean = state.landingMark
    var capAck: Boolean = state.capAck
    var lastTakeoffMs: Long? = state.lastTakeoffMs
    val out = ArrayList<Command>()

    fun freeze(): MissionState = MissionState(
        phase = phase,
        plan = plan,
        drones = drones.values.map { it.freeze() },
        capAck = capAck,
        landingMark = mark,
        lastTakeoffMs = lastTakeoffMs,
    )

    // -- helpers --------------------------------------------------------------------------------------------------------

    private fun send(command: DroneCommand) {
        out.add(command)
    }

    private fun log(kind: String, drone: String?, data: Map<String, Any?>) {
        out.add(Command.Log(LogEntry(kind, drone, data)))
    }

    /** The planned drones in plan order. M-PLAN guarantees that each is registered. */
    private fun planDrones(): List<WorkDrone> = plan?.drones?.map { drones.getValue(it.id) } ?: emptyList()

    /** A land decision: `Land` now, and `LANDING` (for a lost drone, as the state it comes back to). */
    private fun land(d: WorkDrone, cause: LandCause) {
        send(DroneCommand.Land(d.id, cause))
        d.lastLandMs = now
        d.heldFrom = null
        if (d.state is DroneState.Lost) d.prior = DroneState.Landing(cause) else d.state = DroneState.Landing(cause)
        log(LogKind.LAND, d.id, mapOf("cause" to cause.wire))
    }

    /** A return decision. */
    private fun returnHome(d: WorkDrone, cause: ReturnCause) {
        send(DroneCommand.ReturnHome(d.id, cause))
        d.heldFrom = null
        d.state = DroneState.Returning(cause)
        log(LogKind.RETURN, d.id, mapOf("cause" to cause.wire))
    }

    /** Fence (R6, `S-GEOFENCE`). An unknown position is no breach. */
    private fun fenceBreach(d: WorkDrone, p: PlanDrone): Boolean {
        val x = d.snap.xCm ?: return false
        val y = d.snap.yCm ?: return false
        val reach = p.geofenceCm.toLong() + p.fenceMarginCm
        return Math.abs(x.toLong() - p.homeXCm) > reach || Math.abs(y.toLong() - p.homeYCm) > reach
    }

    /** Stale battery (R5): only where the plan sets a stale time. */
    private fun batteryStale(d: WorkDrone, p: PlanDrone): Boolean {
        val limit = p.batteryStaleMs ?: return false
        val at = d.snap.batteryAtMs ?: return true
        return now - at >= limit
    }

    // -- dispatch -------------------------------------------------------------------------------------------------------

    fun apply(event: Event) {
        when (event) {
            is Event.LinkUp -> onLinkUp(event)
            is Event.LinkDown -> onLinkDown(event)
            is Event.Plan -> onPlan(event.input)
            Event.Check -> onCheck()
            is Event.PreflightResult -> onPreflightResult(event)
            is Event.Fly -> onFly(event)
            Event.EndAll -> if (phase == MissionPhase.FLYING) endAll(ReturnCause.END)
            Event.LandAll -> onLandAll()
            is Event.LandOne -> drones[event.id]?.takeIf { it.control }?.let { land(it, LandCause.OPERATOR) }
            is Event.Resume -> resume(event.id)
            is Event.MatchAlert -> onMatchAlert(event)
            is Event.NotThem -> resume(event.id)
            is Event.Found -> onFound(event)
            is Event.Telemetry -> onTelemetry(event)
            is Event.CommandResult -> onCommandResult(event)
            Event.Tick -> onTick()
            Event.AppStop -> onAppStop()
        }
    }

    // -- links ----------------------------------------------------------------------------------------------------------

    private fun onLinkUp(ev: Event.LinkUp) {
        val d = drones[ev.id]
        if (d == null) {
            drones[ev.id] = WorkDrone(ev.id, ev.kind)
            log(LogKind.LINK, ev.id, mapOf("up" to true))
            return
        }
        if (d.link) return
        d.link = true
        log(LogKind.LINK, d.id, mapOf("up" to true))
        if (d.state !is DroneState.Lost) return
        val back = d.prior ?: DroneState.Linked
        d.prior = null
        when {
            back.isGround -> d.state = DroneState.Linked
            back is DroneState.Landing -> {
                d.state = back
                send(DroneCommand.Land(d.id, back.cause))
                d.lastLandMs = now
            }
            back is DroneState.Returning && back.cause != ReturnCause.LANES_DONE -> {
                d.state = back
                send(DroneCommand.ReturnHome(d.id, back.cause))
            }
            else -> d.state = back
        }
    }

    private fun onLinkDown(ev: Event.LinkDown) {
        val d = drones[ev.id] ?: return
        if (!d.link) return
        d.link = false
        log(LogKind.LINK, d.id, mapOf("up" to false))
        val current = d.state
        if (current is DroneState.Landed || current is DroneState.Lost) return
        if (current.isGround) {
            if ((phase == MissionPhase.FLYING || phase == MissionPhase.RETURNING) && d.plan != null) {
                d.state = DroneState.Landed
            } else {
                d.prior = current
                d.state = DroneState.Lost
            }
            d.awaiting = false
            return
        }
        if (d.kind.landsWhenLinkLost) {
            val cause = (current as? DroneState.Landing)?.cause ?: LandCause.LINK
            d.state = DroneState.Lost
            land(d, cause)
        } else {
            d.prior = current
            d.state = DroneState.Lost
        }
    }

    // -- plan, check, fly -------------------------------------------------------------------------------------------------

    private fun onPlan(input: PlanInput) {
        if (phase == MissionPhase.FLYING || phase == MissionPhase.RETURNING) return
        if (drones.values.any { it.inFlight }) return
        for (spec in input.drones) {
            val d = drones[spec.id] ?: return
            if (d.kind != spec.kind) return
        }
        plan = input
        phase = MissionPhase.PLANNED
        mark = false
        capAck = input.capAck
        lastTakeoffMs = null
        for (d in drones.values) {
            d.plan = null
            d.uploaded = false
            d.takeoffSent = false
            d.awaiting = false
            d.resumePending = false
            d.heldFrom = null
            d.problems = emptyList()
            if (d.state is DroneState.Lost) d.prior = DroneState.Linked else d.state = DroneState.Linked
        }
        for (spec in input.drones) drones.getValue(spec.id).plan = spec
        log(LogKind.PLAN, null, mapOf("drones" to input.drones.size, "cap_ack" to capAck))
    }

    private fun finishCheck() {
        val planned = planDrones()
        if (planned.any { it.awaiting }) return
        phase = if (planned.all { it.state is DroneState.Ready }) MissionPhase.READY else MissionPhase.PLANNED
    }

    private fun onCheck() {
        if (phase != MissionPhase.PLANNED && phase != MissionPhase.CHECKING && phase != MissionPhase.READY) return
        phase = MissionPhase.CHECKING
        for (d in planDrones()) {
            d.awaiting = d.link && d.state.isGround
            if (d.awaiting) {
                d.state = DroneState.Linked
                d.problems = emptyList()
                send(DroneCommand.RunPreflight(d.id))
            }
        }
        finishCheck()
    }

    private fun onPreflightResult(ev: Event.PreflightResult) {
        val d = drones[ev.id] ?: return
        if (phase != MissionPhase.CHECKING || !d.awaiting) return
        d.awaiting = false
        val problems = ev.problems.toList()
        d.problems = problems
        d.state = if (problems.isEmpty()) DroneState.Ready else DroneState.CheckFailed
        log(LogKind.PREFLIGHT, d.id, mapOf("ok" to problems.isEmpty(), "problems" to problems))
        finishCheck()
    }

    private fun onFly(ev: Event.Fly) {
        if (phase != MissionPhase.READY || !ev.targetSet) return
        phase = MissionPhase.FLYING
        for (d in planDrones()) {
            val p = d.plan ?: continue
            send(if (d.kind.phoneFliesLanes) DroneCommand.Lanes(d.id, p.route) else DroneCommand.Upload(d.id, p.route))
        }
    }

    // -- operator -------------------------------------------------------------------------------------------------------

    /** End all (R11, R12): every controlled planned drone returns home. */
    private fun endAll(cause: ReturnCause) {
        phase = MissionPhase.RETURNING
        for (d in drones.values) {
            if (d.plan == null) continue
            val current = d.state
            when {
                current.isControlled -> returnHome(d, cause)
                current is DroneState.Ready && !d.takeoffSent -> d.state = DroneState.Landed
                current is DroneState.Lost && d.prior?.isControlled == true -> {
                    d.prior = DroneState.Returning(cause)
                    d.heldFrom = null
                }
            }
        }
    }

    private fun onFound(ev: Event.Found) {
        if (phase != MissionPhase.FLYING) return
        log(LogKind.FOUND, ev.id, mapOf("lat_e7" to ev.latE7, "lon_e7" to ev.lonE7))
        endAll(ReturnCause.FOUND)
    }

    private fun onLandAll() {
        mark = true
        phase = MissionPhase.LANDING_ALL
        val targets = drones.values.filter { it.control }
        log(LogKind.LAND_ALL, null, mapOf("drones" to targets.size))
        for (d in targets) land(d, LandCause.LAND_ALL)
    }

    private fun onAppStop() {
        for (d in drones.values) {
            if (d.kind.landsOnAppStop && d.inFlight) land(d, LandCause.APP_STOP)
        }
    }

    // -- search ---------------------------------------------------------------------------------------------------------

    private fun onMatchAlert(ev: Event.MatchAlert) {
        val d = drones[ev.id] ?: return
        if (phase != MissionPhase.FLYING || d.plan == null) return
        log(LogKind.ALERT, d.id, mapOf("score_pm" to ev.scorePm, "lat_e7" to ev.latE7, "lon_e7" to ev.lonE7))
        if (d.state.isClimbingOrLane()) {
            d.heldFrom = d.state
            d.resumePending = false
            d.state = DroneState.Holding
            send(DroneCommand.Hold(d.id))
            log(LogKind.HOLD, d.id, mapOf("cause" to "alert"))
        }
    }

    /** `NotThem` or `Resume` (R10): back to the held-from state. */
    private fun resume(id: String) {
        val d = drones[id] ?: return
        if (d.state !is DroneState.Holding || phase != MissionPhase.FLYING) return
        val back = d.heldFrom ?: return
        d.heldFrom = null
        d.resumePending = true
        d.state = back
        send(DroneCommand.Resume(d.id))
        log(LogKind.RESUME, d.id, emptyMap())
    }

    // -- results --------------------------------------------------------------------------------------------------------

    private fun onCommandResult(ev: Event.CommandResult) {
        val d = drones[ev.id] ?: return
        val ok = ev.outcome == Outcome.OK
        when (ev.cmd) {
            ResultCommand.UPLOAD, ResultCommand.LANES -> {
                if (phase == MissionPhase.FLYING && d.state is DroneState.Ready && d.plan != null && !d.takeoffSent) {
                    if (ok) d.uploaded = true else d.state = DroneState.Landed
                }
            }
            ResultCommand.TAKEOFF -> {
                if (d.state !is DroneState.TakingOff) return
                when {
                    !ok -> land(d, LandCause.TAKEOFF_FAILED)
                    d.kind.phoneFliesLanes -> {
                        d.state = DroneState.Lane(0)
                        send(DroneCommand.StartLanes(d.id))
                        log(LogKind.LANE, d.id, mapOf("lane" to 0))
                    }
                    else -> d.state = DroneState.Climbing
                }
            }
            ResultCommand.START_LANES -> {
                if (!d.kind.phoneFliesLanes) return
                if (d.state !is DroneState.Lane && d.state !is DroneState.Holding) return
                if (ok) returnHome(d, ReturnCause.LANES_DONE) else land(d, LandCause.LANES_FAILED)
            }
            ResultCommand.HOLD -> {
                if (d.state is DroneState.Holding && !ok) {
                    val back = d.heldFrom ?: return
                    d.heldFrom = null
                    d.state = back
                }
            }
            ResultCommand.RESUME -> {
                if (d.resumePending && d.state.isClimbingOrLane()) {
                    d.resumePending = false
                    if (!ok) {
                        d.heldFrom = d.state
                        d.state = DroneState.Holding
                    }
                }
            }
            ResultCommand.RETURN_HOME -> {
                if (d.state is DroneState.Returning && !ok) land(d, LandCause.RETURN_FAILED)
            }
            // The adapter already escalated; the UI shows the result.
            ResultCommand.LAND -> Unit
        }
    }

    // -- telemetry ------------------------------------------------------------------------------------------------------

    private fun onTelemetry(ev: Event.Telemetry) {
        val d = drones[ev.id] ?: return
        d.snap = d.snap.merge(ev.update)
        val snap = d.snap
        val current = d.state
        if (current is DroneState.Lost) return
        // 1. Touchdown.
        if (current.isTouchdown && snap.airborne == false && snap.armed == false) {
            d.heldFrom = null
            d.state = DroneState.Landed
            log(LogKind.LAND, d.id, mapOf("landed" to true))
            return
        }
        // 2. R8: a mode the phone did not command.
        if (current.isModeJudged && snap.commanded == false) {
            d.heldFrom = null
            d.state = DroneState.External
            log(LogKind.EXTERNAL, d.id, mapOf("mode" to snap.mode))
            return
        }
        // 3. Only a planned drone goes on.
        val p = d.plan ?: return
        // 4. Land decisions: R3, R4, then R6 where a breach lands.
        if (current.isLandRule) {
            val pct = snap.batteryPct
            if (pct != null && pct <= p.criticalPct) {
                log(LogKind.BATTERY, d.id, mapOf("pct" to pct))
                land(d, LandCause.CRITICAL)
                return
            }
            val alt = snap.altCm
            if (alt != null && alt > p.ceilingCm) {
                land(d, LandCause.ALTITUDE)
                return
            }
            if (d.kind.fenceBreachLands && fenceBreach(d, p)) {
                log(LogKind.FENCE, d.id, mapOf("x_cm" to snap.xCm, "y_cm" to snap.yCm))
                land(d, LandCause.FENCE)
                return
            }
        }
        // 5. Return decisions: R5 floor, R5 stale, then R6 where a breach returns.
        if (current.isControlled && returnRules(d, p)) return
        // 6. Progress.
        val item = snap.missionItem
        if (current.isClimbingOrLane() && item != null) progress(d, p, current, item)
    }

    private fun returnRules(d: WorkDrone, p: PlanDrone): Boolean {
        val snap = d.snap
        val pct = snap.batteryPct
        if (pct != null && pct <= p.floorPct) {
            log(LogKind.BATTERY, d.id, mapOf("pct" to pct))
            returnHome(d, ReturnCause.BATTERY)
            return true
        }
        if (d.state.isAirborneControlled && batteryStale(d, p)) {
            log(LogKind.BATTERY, d.id, mapOf("pct" to null))
            returnHome(d, ReturnCause.BATTERY_STALE)
            return true
        }
        if (!d.kind.fenceBreachLands && fenceBreach(d, p)) {
            log(LogKind.FENCE, d.id, mapOf("x_cm" to snap.xCm, "y_cm" to snap.yCm))
            returnHome(d, ReturnCause.FENCE)
            return true
        }
        return false
    }

    /**
     * Lane progress (R12): at or after `rtl_item` the uploaded mission is returning by itself; otherwise
     * the lane is the last one whose first item is at or below [item]. Never moves a drone back to
     * `CLIMBING`.
     */
    private fun progress(d: WorkDrone, p: PlanDrone, current: DroneState, item: Int) {
        val rtl = p.rtlItem
        if (rtl != null && item >= rtl) {
            d.state = DroneState.Returning(ReturnCause.LANES_DONE)
            log(LogKind.RETURN, d.id, mapOf("cause" to ReturnCause.LANES_DONE.wire))
            return
        }
        var lane: Int? = null
        p.laneItems.forEachIndexed { index, start -> if (item >= start) lane = index }
        val reached = lane ?: return
        val next = DroneState.Lane(reached)
        if (next == current) return
        d.state = next
        log(LogKind.LANE, d.id, mapOf("lane" to reached))
    }

    // -- tick -----------------------------------------------------------------------------------------------------------

    private fun onTick() {
        for (d in drones.values) {
            val back = d.prior
            if (d.kind.landsWhenLinkLost && d.state is DroneState.Lost && back is DroneState.Landing) {
                val last = d.lastLandMs
                if (last == null || now - last >= TELLO_LAND_REPEAT_MS) {
                    send(DroneCommand.Land(d.id, back.cause))
                    d.lastLandMs = now
                }
                continue
            }
            val p = d.plan ?: continue
            if (d.state.isAirborneControlled && d.link && batteryStale(d, p)) {
                log(LogKind.BATTERY, d.id, mapOf("pct" to null))
                returnHome(d, ReturnCause.BATTERY_STALE)
            }
        }
    }

    // -- after every step (spec section 4.9) ----------------------------------------------------------------------------

    fun afterStep() {
        val planned = planDrones()
        // 1. A READY mission with a planned drone that is not READY falls back to PLANNED.
        if (phase == MissionPhase.READY && planned.any { it.state !is DroneState.Ready }) {
            phase = MissionPhase.PLANNED
        }
        // 2. Takeoff scheduler (M-STAGGER): at most one takeoff per step, in plan order.
        val current = plan
        if (phase == MissionPhase.FLYING && current != null) {
            val head = planned.firstOrNull { it.state is DroneState.Ready && !it.takeoffSent }
            val last = lastTakeoffMs
            if (head != null && head.uploaded && (last == null || now - last >= current.takeoffStaggerMs)) {
                val slot = head.plan?.slotCm ?: 0
                head.takeoffSent = true
                lastTakeoffMs = now
                send(DroneCommand.Takeoff(head.id, slot))
                head.state = DroneState.TakingOff
                log(LogKind.TAKEOFF, head.id, mapOf("slot_cm" to slot))
            }
        }
        // 3. R13: every planned drone landed.
        if (current != null &&
            (phase == MissionPhase.FLYING || phase == MissionPhase.RETURNING || phase == MissionPhase.LANDING_ALL) &&
            planned.all { it.state is DroneState.Landed }
        ) {
            phase = MissionPhase.DONE
            capAck = false
            log(LogKind.DONE, null, mapOf("landed" to planned.size))
        }
    }
}
