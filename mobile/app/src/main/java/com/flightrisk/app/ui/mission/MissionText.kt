package com.flightrisk.app.ui.mission

import com.flightrisk.mission.checks.CheckProblem
import com.flightrisk.mission.checks.ProblemCodes
import com.flightrisk.mission.machine.DroneState
import com.flightrisk.mission.runtime.LandStatus
import kotlin.math.abs
import kotlin.math.roundToInt

/**
 * Every string of the phone mission screens. The iOS `MissionText.swift` carries the same strings.
 * Titles are at most [MAX_TITLE] characters and hints at most [MAX_HINT]; a unit test holds both caps.
 * Nothing here names a registry parameter id or a drone-specific limit.
 */
object MissionText {
    const val MAX_TITLE = 24
    const val MAX_HINT = 60

    // Titles and hints, one pair per screen.
    const val TITLE_DRONES = "Drones"
    const val TITLE_PLAN = "Plan"
    const val TITLE_CHECK = "Check"
    const val TITLE_FLY = "Fly"
    const val TITLE_DONE = "Done"

    const val HINT_DRONES = "Join the drone's Wi-Fi, then Connect."
    const val HINT_PLAN = "Point the phone at the search area."
    const val HINT_CHECK = "Fix every red row to fly."
    const val HINT_FLY = "Keep FlightRisk open while flying."

    /** One line each, shown on the Drones screen (plan section 8.7). */
    val NETWORK_HINTS = listOf(
        "Turn on mobile data before joining the drone Wi-Fi.",
        "If asked, keep the drone Wi-Fi without internet.",
        "Samsung: turn off Switch to mobile data in Intelligent Wi-Fi.",
    )

    const val MODE_PHONE = "Fly from this phone"
    const val MODE_GROUND = "Use a ground station"

    const val ADD = "+ Add"
    const val ADD_TELLO = "Add Tello"
    const val ADD_MAVLINK = "Add MAVLink drone"
    const val HOST_LABEL = "host:port"
    const val CONNECT = "Connect"
    const val CONNECTED = "Connected"
    const val NEXT = "Next"
    const val BACK = "Back"
    const val CHECK_BUTTON = "Check"
    const val FLY_BUTTON = "Fly"
    const val END = "End (return all)"
    const val LAND_ALL = "Land all"
    const val NO_DRONES = "No drones yet."
    const val VIDEO_ON = "Video"
    const val VIDEO_OFF = "No video"

    const val WIDTH = "Width (m)"
    const val DEPTH = "Depth (m)"
    const val HEIGHT = "Height (m)"
    const val SET_DIRECTION = "Set direction"
    const val DIRECTION_SET = "Direction set"

    const val ALL_GOOD = "Ready"
    const val FLOOR_LABEL = "Return at"
    const val CAP_LABEL = "Height cap"
    const val CAP_ON = "On"
    const val CAP_OFF = "Off"

    const val ALERT_TITLE = "Possible match"
    const val NOT_THEM = "Not them"
    const val FOUND = "Found"

    const val EXPORT_LOG = "Export log"
    const val NEW_MISSION = "New mission"
    const val NO_FINDS = "No finds."

    // Dialogs.
    const val FLOOR_DIALOG_BODY_SUFFIX = "The drone may not get home."
    const val CANCEL = "Cancel"
    const val LOWER = "Lower"
    const val CAP_WARNING_TITLE = "Height cap off"
    const val CAP_WARNING_BODY = "The FAA limit is 400 ft (120 m) unless you hold the proper licence."
    const val DISMISS = "Dismiss"
    const val NEVER_SHOW = "Never show this again"

    fun floorDialogTitle(pct: Int) = "Return at $pct %?"

    fun floorLowest(pct: Int) = "Lowest is $pct %"

    fun floorValue(pct: Int) = "$pct %"

    fun droneName(number: Int) = "Drone $number"

    fun battery(pct: Int?) = if (pct == null) "--" else "$pct %"

    fun coverage(pct: Int?) = if (pct == null) "Coverage --" else "Coverage $pct %"

    fun duration(seconds: Long): String = "%d:%02d".format(seconds / 60, seconds % 60)

    fun doneCoverage(pct: Int?) = if (pct == null) "Flown --" else "Flown $pct %"

    fun doneDuration(seconds: Long) = "Time ${duration(seconds)}"

    fun landResult(name: String, status: LandStatus?): String = when (status) {
        LandStatus.SENT -> "$name: land sent"
        LandStatus.ACKNOWLEDGED -> "$name: landing"
        LandStatus.NO_ANSWER -> "$name: no answer"
        null -> "$name: not sent"
    }

    /** The short label of a drone state on a chip. */
    fun stateText(state: DroneState): String = when (state) {
        is DroneState.Linked -> "Linked"
        is DroneState.CheckFailed -> "Not ready"
        is DroneState.Ready -> "Ready"
        is DroneState.TakingOff -> "Taking off"
        is DroneState.Climbing -> "Climbing"
        is DroneState.Lane -> "Lane ${state.index + 1}"
        is DroneState.Holding -> "Holding"
        is DroneState.Returning -> "Returning"
        is DroneState.Landing -> "Landing"
        is DroneState.Landed -> "Landed"
        is DroneState.Lost -> "Link lost"
        is DroneState.External -> "Other control"
    }

    /**
     * The one-line reason of a preflight problem. [number] is the drone's number on screen. Numbers come from the
     * problem itself; nothing is hard-coded to a drone type.
     */
    fun problemText(problem: CheckProblem, number: Int): String {
        val value = problem.value
        return when (problem.code) {
            ProblemCodes.BATTERY_UNKNOWN -> "Battery unknown"
            ProblemCodes.BATTERY_BELOW_TAKEOFF ->
                "Battery ${value.whole()} %, need ${problem.numbers["need"].whole()}"
            ProblemCodes.BATTERY_NOT_ABOVE_FLOOR ->
                "Battery ${value.whole()} %, return at ${problem.numbers["floor"].whole()}"
            ProblemCodes.GPS_FIX -> "No GPS fix yet"
            ProblemCodes.GPS_SATELLITES ->
                "GPS ${value.whole()} sats, need ${problem.numbers["need"].whole()}"
            ProblemCodes.HOME_UNSET -> "Home point not set"
            ProblemCodes.HOME_OFFSET -> moveText(problem, number)
            ProblemCodes.TEMPERATURE_HIGH -> "Drone too hot"
            ProblemCodes.TEMPERATURE_UNKNOWN -> "Temperature unknown"
            ProblemCodes.CEILING_ABOVE_LIMIT ->
                "Plan is higher than the cap (${(problem.numbers["limit_cm"] ?: 0.0).div(100).roundToInt()} m)"
            ProblemCodes.ALTITUDE_LIMIT_UNKNOWN -> "Height limit unknown"
            ProblemCodes.VIDEO_NONE -> "No video yet"
            ProblemCodes.FAILSAFE, ProblemCodes.GCS_ACTION_NOT_RETURN, ProblemCodes.GCS_TIMEOUT_UNSET,
            ProblemCodes.GCS_CONTINUES_MISSION, ProblemCodes.GCS_SYSID_MISMATCH -> "Fix the lost-link setting"
            ProblemCodes.UNREADABLE, ProblemCodes.AUTOPILOT_UNKNOWN -> "Could not read the drone"
            "not_planned" -> "Not in the plan"
            else -> "Drone not ready"
        }
    }

    private fun Double?.whole(): String = if (this == null) "--" else roundToInt().toString()

    /** "Move drone 2 about 12 m right": the drone moves opposite to its measured offset from the plan point. */
    private fun moveText(problem: CheckProblem, number: Int): String {
        val dx = problem.numbers["dx_cm"]
        val dy = problem.numbers["dy_cm"] ?: return "Move drone $number to its start"
        if (dx == null) return "Move drone $number to its start"
        val horizontal = abs(dx) >= abs(dy)
        val meters = (if (horizontal) abs(dx) else abs(dy)) / 100.0
        val way = if (horizontal) (if (dx > 0) "left" else "right") else (if (dy > 0) "back" else "forward")
        return "Move drone $number about ${meters.roundToInt()} m $way"
    }

    /** Every string the screens can show, for the scan test. */
    fun allStaticStrings(): List<String> = listOf(
        TITLE_DRONES, TITLE_PLAN, TITLE_CHECK, TITLE_FLY, TITLE_DONE, HINT_DRONES, HINT_PLAN, HINT_CHECK, HINT_FLY,
        MODE_PHONE, MODE_GROUND, ADD, ADD_TELLO, ADD_MAVLINK, HOST_LABEL, CONNECT, CONNECTED, NEXT, BACK,
        CHECK_BUTTON, FLY_BUTTON, END, LAND_ALL, NO_DRONES, WIDTH, DEPTH, HEIGHT, SET_DIRECTION, DIRECTION_SET,
        ALL_GOOD, FLOOR_LABEL, CAP_LABEL, ALERT_TITLE, NOT_THEM, FOUND, EXPORT_LOG, NEW_MISSION, NO_FINDS,
        FLOOR_DIALOG_BODY_SUFFIX, CANCEL, LOWER, CAP_WARNING_TITLE, CAP_WARNING_BODY, DISMISS, NEVER_SHOW,
    ) + NETWORK_HINTS
}
