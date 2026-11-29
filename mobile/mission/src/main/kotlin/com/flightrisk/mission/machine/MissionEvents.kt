package com.flightrisk.mission.machine

import com.flightrisk.mission.log.LogEntry

/** The operation a `CommandResult` reports on (spec section 4.3). */
enum class ResultCommand(val wire: String) {
    UPLOAD("upload"),
    LANES("lanes"),
    TAKEOFF("takeoff"),
    START_LANES("start_lanes"),
    HOLD("hold"),
    RESUME("resume"),
    RETURN_HOME("return_home"),
    LAND("land"),
    ;

    companion object {
        fun fromWire(text: String): ResultCommand? = entries.firstOrNull { it.wire == text }
    }
}

/** How an adapter operation ended: `refused` means the vehicle said no, or a guard landed the drone. */
enum class Outcome(val wire: String) {
    OK("ok"),
    REFUSED("refused"),
    TIMEOUT("timeout"),
    ;

    companion object {
        fun fromWire(text: String): Outcome? = entries.firstOrNull { it.wire == text }
    }
}

/** The reducer's events (spec section 4.3). */
sealed interface Event {
    /** The adapter's first packet after connect, or packets again after a loss. */
    data class LinkUp(val id: String, val kind: DroneKind) : Event

    /** No packet for `link.loss_detect_s`. */
    data class LinkDown(val id: String) : Event

    data class Plan(val input: PlanInput) : Event

    data object Check : Event

    data class PreflightResult(val id: String, val problems: List<String>) : Event

    data class Fly(val targetSet: Boolean) : Event

    data object EndAll : Event

    data object LandAll : Event

    data class LandOne(val id: String) : Event

    /** The per-drone resume of a held drone. */
    data class Resume(val id: String) : Event

    /** A match from the search pipeline: the score times 1000, rounded half up, and the place if known. */
    data class MatchAlert(val id: String, val scorePm: Int, val latE7: Int?, val lonE7: Int?) : Event

    data class NotThem(val id: String) : Event

    data class Found(val id: String, val latE7: Int?, val lonE7: Int?) : Event

    data class Telemetry(val id: String, val update: TelemetryUpdate) : Event

    data class CommandResult(val id: String, val cmd: ResultCommand, val outcome: Outcome) : Event

    /** Sent by the runner at least every 100 ms. */
    data object Tick : Event

    /** Android `onDestroy` (`S-LIFECYCLE`); iOS never sends it. */
    data object AppStop : Event
}

/** The reducer's commands (spec section 4.4). The runner executes them through the adapters. */
sealed interface Command {
    /** The runner appends the entry to the mission log (spec section 7). */
    data class Log(val entry: LogEntry) : Command
}

/** A command for one drone's adapter. */
sealed interface DroneCommand : Command {
    val id: String

    /** Read parameters and state, then report `PreflightResult`. */
    data class RunPreflight(override val id: String) : DroneCommand

    /** MAVLink: upload the mission; result `upload`. */
    data class Upload(override val id: String, val route: DroneRoute?) : DroneCommand

    /** Tello: store the moves; result `lanes`. */
    data class Lanes(override val id: String, val route: DroneRoute?) : DroneCommand

    /** MAVLink: the start sequence (the uploaded mission takes off to the slot). Tello: takeoff, settle, slot move. */
    data class Takeoff(override val id: String, val slotCm: Int) : DroneCommand

    /** Tello only: fly the stored moves; result `start_lanes` when all are flown. */
    data class StartLanes(override val id: String) : DroneCommand

    data class Hold(override val id: String) : DroneCommand

    data class Resume(override val id: String) : DroneCommand

    data class ReturnHome(override val id: String, val cause: ReturnCause) : DroneCommand

    /** Land with the adapter's escalation; a land pre-empts any other operation. */
    data class Land(override val id: String, val cause: LandCause) : DroneCommand
}

/** The result of one step: the new state and the commands, in order. */
data class Step(val state: MissionState, val commands: List<Command>)
