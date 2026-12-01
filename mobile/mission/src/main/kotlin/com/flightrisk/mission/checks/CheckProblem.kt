package com.flightrisk.mission.checks

/**
 * One preflight problem: a stable code plus the numbers the UI needs to word it (spec section 6).
 *
 * `param` names the autopilot parameter a problem is about, and `value` is the value as read (null when it could
 * not be read). `numbers` carries any other figures, such as `need` or an offset. `text` is only set by the ported
 * Python failsafe check, whose operator text is pinned by `failsafe_vectors.json`, and by an altitude limit that
 * cannot be computed.
 */
data class CheckProblem(
    val code: String,
    val param: String? = null,
    val value: Double? = null,
    val numbers: Map<String, Double> = emptyMap(),
    val text: String? = null,
)

/** The problem codes the checks return. */
object ProblemCodes {
    const val UNREADABLE = "unreadable"
    const val AUTOPILOT_UNKNOWN = "autopilot_unknown"
    const val GCS_ACTION_NOT_RETURN = "gcs_action_not_return"
    const val GCS_TIMEOUT_UNSET = "gcs_timeout_unset"
    const val GCS_CONTINUES_MISSION = "gcs_continues_mission"
    const val GCS_SYSID_MISMATCH = "gcs_sysid_mismatch"
    const val FAILSAFE = "failsafe"
    const val BATTERY_UNKNOWN = "battery_unknown"
    const val BATTERY_BELOW_TAKEOFF = "battery_below_takeoff"
    const val BATTERY_NOT_ABOVE_FLOOR = "battery_not_above_floor"
    const val GPS_FIX = "gps_fix"
    const val GPS_SATELLITES = "gps_satellites"
    const val HOME_UNSET = "home_unset"
    const val HOME_OFFSET = "home_offset"
    const val TEMPERATURE_HIGH = "temperature_high"
    const val TEMPERATURE_UNKNOWN = "temperature_unknown"
    const val CEILING_ABOVE_LIMIT = "ceiling_above_limit"
    const val ALTITUDE_LIMIT_UNKNOWN = "altitude_limit_unknown"
    const val VIDEO_NONE = "video_none"
}

/** The autopilot names the MAVLink adapter declares from the vehicle's HEARTBEAT (`MAV_AUTOPILOT` 3 and 12). */
object Autopilots {
    const val ARDUPILOT = "ardupilot"
    const val PX4 = "px4"
}

/** A parameter reader: the value of a parameter by name, or null when it does not exist or cannot be read. */
typealias ParamReader = (String) -> Double?

/** The value when it is a finite number, else null: a non-finite value counts as unreadable, as in Python. */
internal fun ParamReader.finite(name: String): Double? = this(name)?.takeIf { it.isFinite() }

/** True when [value] is a whole number in [allowed] (Python `_int_in`). */
internal fun intIn(value: Double?, allowed: Set<Int>): Boolean =
    value != null && value.isFinite() && value == Math.floor(value) &&
        value >= Int.MIN_VALUE && value <= Int.MAX_VALUE && value.toInt() in allowed

/** True when [value] is a finite whole number. */
internal fun isWhole(value: Double): Boolean = value.isFinite() && value == Math.floor(value)
