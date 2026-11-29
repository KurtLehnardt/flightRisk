package com.flightrisk.mission.machine

/**
 * The kind of link a drone's adapter declares in `LinkUp` (spec section 4.3). The reducer never
 * branches on the kind itself: it reads the behaviours declared here, once per kind, which are
 * the Tello and MAVLink columns of the rule table (spec section 4.7).
 */
enum class DroneKind(
    val wire: String,
    /**
     * The phone flies the lanes move by move (`Lanes` at Fly, `StartLanes` after the takeoff).
     * Otherwise the drone flies an uploaded mission (`Upload`) that ends with its own return.
     */
    val phoneFliesLanes: Boolean,
    /** A fence breach lands the drone (R6). Otherwise it returns home. */
    val fenceBreachLands: Boolean,
    /**
     * A link loss in flight is a land decision, repeated while the link is down (R7). Otherwise
     * the phone sends nothing and the autopilot's GCS failsafe returns the drone.
     */
    val landsWhenLinkLost: Boolean,
    /** The app stopping lands the drone (`S-LIFECYCLE`). Otherwise its GCS failsafe acts. */
    val landsOnAppStop: Boolean,
) {
    TELLO("tello", phoneFliesLanes = true, fenceBreachLands = true, landsWhenLinkLost = true, landsOnAppStop = true),
    MAVLINK("mavlink", phoneFliesLanes = false, fenceBreachLands = false, landsWhenLinkLost = false, landsOnAppStop = false),
    ;

    companion object {
        fun fromWire(text: String): DroneKind? = entries.firstOrNull { it.wire == text }
    }
}

/** Why a drone returns home (spec section 4.2). */
enum class ReturnCause(val wire: String) {
    BATTERY("battery"),
    BATTERY_STALE("battery_stale"),
    FENCE("fence"),
    LANES_DONE("lanes_done"),
    END("end"),
    FOUND("found"),
    ;

    companion object {
        fun fromWire(text: String): ReturnCause? = entries.firstOrNull { it.wire == text }
    }
}

/** Why a drone lands (spec section 4.2). */
enum class LandCause(val wire: String) {
    LAND_ALL("land_all"),
    OPERATOR("operator"),
    CRITICAL("critical"),
    ALTITUDE("altitude"),
    FENCE("fence"),
    LINK("link"),
    TAKEOFF_FAILED("takeoff_failed"),
    LANES_FAILED("lanes_failed"),
    RETURN_FAILED("return_failed"),
    APP_STOP("app_stop"),
    ;

    companion object {
        fun fromWire(text: String): LandCause? = entries.firstOrNull { it.wire == text }
    }
}

/** The mission state (spec section 4.2). */
enum class MissionPhase { IDLE, PLANNED, CHECKING, READY, FLYING, RETURNING, DONE, LANDING_ALL }

/** A drone's state (spec section 4.2). [label] is the `NAME` or `NAME(arg)` form of the cases. */
sealed interface DroneState {
    val label: String

    /** Registered, on the ground, not (or no longer) checked. */
    data object Linked : DroneState {
        override val label = "LINKED"
    }

    /** Its last preflight found problems ([DroneStatus.problems]). */
    data object CheckFailed : DroneState {
        override val label = "CHECK_FAILED"
    }

    /** Passed preflight; before Fly, or waiting for its takeoff. */
    data object Ready : DroneState {
        override val label = "READY"
    }

    /** Takeoff sent: the MAVLink start sequence, or the Tello takeoff, settle and slot move. */
    data object TakingOff : DroneState {
        override val label = "TAKING_OFF"
    }

    /** MAVLink: mission started, before the first lane. */
    data object Climbing : DroneState {
        override val label = "CLIMBING"
    }

    /** On lane [index] of its zone. */
    data class Lane(val index: Int) : DroneState {
        override val label get() = "LANE($index)"
    }

    /** Held on a match alert. */
    data object Holding : DroneState {
        override val label = "HOLDING(alert)"
    }

    data class Returning(val cause: ReturnCause) : DroneState {
        override val label get() = "RETURNING(${cause.wire})"
    }

    data class Landing(val cause: LandCause) : DroneState {
        override val label get() = "LANDING(${cause.wire})"
    }

    /** On the ground after the flight, or left out of this flight. */
    data object Landed : DroneState {
        override val label = "LANDED"
    }

    /** Link down; [DroneStatus.prior] is the state it comes back to. */
    data object Lost : DroneState {
        override val label = "LOST"
    }

    /** MAVLink: the autopilot or a pilot changed mode; the phone sends only Land. */
    data object External : DroneState {
        override val label = "EXTERNAL"
    }
}

/**
 * The MAVLink mission items or the Tello moves that the planner made for one drone. The reducer
 * never reads them: it passes them unchanged in `Upload` or `Lanes`. The planner's output types
 * implement this interface.
 */
interface DroneRoute

/** One drone of the plan input (spec section 4.5), in takeoff order. */
data class PlanDrone(
    val id: String,
    val kind: DroneKind,
    val slotCm: Int,
    val ceilingCm: Int,
    val homeXCm: Int,
    val homeYCm: Int,
    val geofenceCm: Int,
    val fenceMarginCm: Int,
    val floorPct: Int,
    val criticalPct: Int,
    /** `link.drone_stale_s` times 1000 on MAVLink; null on Tello, which has no stale rule. */
    val batteryStaleMs: Long?,
    /** The index of the first item (MAVLink) or move (Tello) of each lane. */
    val laneItems: List<Int>,
    /** The index of the final return item (MAVLink only). */
    val rtlItem: Int?,
    val route: DroneRoute? = null,
)

/** The plan input (spec section 4.5): the plan with the limits it was built with. */
data class PlanInput(
    val mission: String,
    val takeoffStaggerMs: Long,
    /** True when this mission's plan carries a valid cap-off acknowledgement (spec section 6.3). */
    val capAck: Boolean,
    val drones: List<PlanDrone>,
)

/** A drone's stored telemetry (spec section 4.6). Every value starts null. */
data class Snapshot(
    val airborne: Boolean? = null,
    val armed: Boolean? = null,
    val xCm: Int? = null,
    val yCm: Int? = null,
    val altCm: Int? = null,
    val batteryPct: Int? = null,
    /** The runner's clock time of the battery reading. */
    val batteryAtMs: Long? = null,
    val mode: String? = null,
    val commanded: Boolean? = null,
    val missionItem: Int? = null,
    val latE7: Int? = null,
    val lonE7: Int? = null,
) {
    /** This snapshot with every [Field.Set] of [update] applied. */
    fun merge(update: TelemetryUpdate): Snapshot = Snapshot(
        airborne = update.airborne.orStored(airborne),
        armed = update.armed.orStored(armed),
        xCm = update.xCm.orStored(xCm),
        yCm = update.yCm.orStored(yCm),
        altCm = update.altCm.orStored(altCm),
        batteryPct = update.batteryPct.orStored(batteryPct),
        batteryAtMs = update.batteryAtMs.orStored(batteryAtMs),
        mode = update.mode.orStored(mode),
        commanded = update.commanded.orStored(commanded),
        missionItem = update.missionItem.orStored(missionItem),
        latE7 = update.latE7.orStored(latE7),
        lonE7 = update.lonE7.orStored(lonE7),
    )

    /** An update that replaces every stored value with this snapshot's. */
    fun asUpdate(): TelemetryUpdate = TelemetryUpdate(
        Field.Set(airborne), Field.Set(armed), Field.Set(xCm), Field.Set(yCm), Field.Set(altCm),
        Field.Set(batteryPct), Field.Set(batteryAtMs), Field.Set(mode), Field.Set(commanded),
        Field.Set(missionItem), Field.Set(latE7), Field.Set(lonE7),
    )
}

/** One field of a telemetry update: [Keep] leaves the stored value, [Set] replaces it, null included. */
sealed interface Field<out T> {
    data object Keep : Field<Nothing>

    data class Set<out T>(val value: T?) : Field<T>
}

private fun <T> Field<T>.orStored(stored: T?): T? = when (this) {
    Field.Keep -> stored
    is Field.Set -> value
}

/** The keys a `Telemetry` event carries (spec section 4.6); a missing key keeps the stored value. */
data class TelemetryUpdate(
    val airborne: Field<Boolean> = Field.Keep,
    val armed: Field<Boolean> = Field.Keep,
    val xCm: Field<Int> = Field.Keep,
    val yCm: Field<Int> = Field.Keep,
    val altCm: Field<Int> = Field.Keep,
    val batteryPct: Field<Int> = Field.Keep,
    val batteryAtMs: Field<Long> = Field.Keep,
    val mode: Field<String> = Field.Keep,
    val commanded: Field<Boolean> = Field.Keep,
    val missionItem: Field<Int> = Field.Keep,
    val latE7: Field<Int> = Field.Keep,
    val lonE7: Field<Int> = Field.Keep,
)

/**
 * One registered drone, in registry order (the order of each drone's first `LinkUp`).
 *
 * The flags after [problems] are the reducer's bookkeeping; they are exposed read-only so that a
 * screen can show progress, and only the reducer changes them.
 */
data class DroneStatus(
    val id: String,
    val kind: DroneKind,
    /** Packets are arriving (between `LinkUp` and `LinkDown`). */
    val linkUp: Boolean,
    /** A control link exists: from the first `LinkUp` on, kept while the link is down. */
    val controlLink: Boolean,
    val state: DroneState,
    /** For a [DroneState.Lost] drone, the state it comes back to; null otherwise. */
    val prior: DroneState?,
    val snapshot: Snapshot,
    /** The drone's entry in the current plan, or null when it is not planned. */
    val plan: PlanDrone?,
    /** The problem codes of its last preflight. */
    val problems: List<String>,
    val uploaded: Boolean,
    val takeoffSent: Boolean,
    val awaitingPreflight: Boolean,
    /** The state a held drone resumes to. */
    val heldFrom: DroneState?,
    val resumePending: Boolean,
    val lastLandMs: Long?,
)

/**
 * The reducer's state: an immutable value (spec section 4.1).
 *
 * [landingMark] is set by Land all: every later command for every drone is dropped except
 * `Land`, until a new plan. [capAck] is the cap-off acknowledgement of the current mission.
 */
data class MissionState(
    val phase: MissionPhase,
    val plan: PlanInput?,
    val drones: List<DroneStatus>,
    val capAck: Boolean,
    val landingMark: Boolean,
    val lastTakeoffMs: Long?,
) {
    fun drone(id: String): DroneStatus? = drones.firstOrNull { it.id == id }
}
