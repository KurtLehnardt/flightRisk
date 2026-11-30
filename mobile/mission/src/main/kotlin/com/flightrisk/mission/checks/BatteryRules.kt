package com.flightrisk.mission.checks

import com.flightrisk.mission.params.ParamValue
import com.flightrisk.mission.params.PhoneParams

/** The outcome of a return floor change. */
enum class FloorResult(val wire: String) {
    OK("ok"),
    NEEDS_CONFIRMATION("needs_confirmation"),
    REFUSED("refused"),
}

/** A return floor change decision and the range a floor may take. */
data class FloorChange(val result: FloorResult, val minPct: Int, val maxPct: Int)

/**
 * The return floor and takeoff battery rules (`S-BATTERY`, spec section 6.4), pinned by `gcs_failsafe_cases.json`
 * `floor` and `takeoff_battery`.
 *
 * Owner decision, which overrides any registry lower bound: the floor defaults to the registry's
 * `battery.return_floor_pct` (25 % on Tello, 30 % on other drones). A user may lower it per drone only after an
 * explicit confirmation, and never below `battery.critical_pct` + 1 (16 %), because at the critical level the drone
 * lands in place. Raising it needs no confirmation, up to the registry's upper bound.
 */
object BatteryRules {
    const val RETURN_FLOOR_ID = "battery.return_floor_pct"
    const val CRITICAL_ID = "battery.critical_pct"
    const val MIN_TAKEOFF_ID = "battery.min_takeoff_pct"

    private fun intDefault(id: String, profile: String): Int {
        val value = PhoneParams.rowsById[id]?.defaults?.get(profile)
        require(value is ParamValue.Num) { "$id has no default for profile $profile" }
        return value.value.toInt()
    }

    /** The return floor a drone of [profile] starts with. */
    fun defaultFloorPct(profile: String): Int = intDefault(RETURN_FLOOR_ID, profile)

    /** The battery level at which a drone of [profile] lands in place. */
    fun criticalPct(profile: String): Int = intDefault(CRITICAL_ID, profile)

    /** The lowest battery level a drone of [profile] may take off with. */
    fun minTakeoffPct(profile: String): Int = intDefault(MIN_TAKEOFF_ID, profile)

    /** The lowest floor a user may confirm: one above the critical level. */
    fun lowestFloorPct(criticalPct: Int): Int = criticalPct + 1

    /** The highest floor: the registry's upper bound for [profile]. */
    fun highestFloorPct(profile: String): Int {
        val bound = PhoneParams.rowsById[RETURN_FLOOR_ID]?.bounds?.get(profile)
        requireNotNull(bound) { "$RETURN_FLOOR_ID has no bounds for profile $profile" }
        return bound.hi.toInt()
    }

    /**
     * The decision on changing a floor from [currentPct] to [requestedPct].
     *
     * Above [maxPct] or below [criticalPct] + 1 is refused, confirmed or not. Raising or keeping the floor is `OK`.
     * Any other lowering is `NEEDS_CONFIRMATION` until [confirmed], then `OK`.
     */
    fun floorChange(currentPct: Int, requestedPct: Int, confirmed: Boolean, criticalPct: Int, maxPct: Int): FloorChange {
        val minPct = lowestFloorPct(criticalPct)
        val result = when {
            requestedPct > maxPct || requestedPct < minPct -> FloorResult.REFUSED
            requestedPct >= currentPct -> FloorResult.OK
            confirmed -> FloorResult.OK
            else -> FloorResult.NEEDS_CONFIRMATION
        }
        return FloorChange(result, minPct, maxPct)
    }

    /** [floorChange] with the critical level and the upper bound of [profile]. */
    fun floorChange(profile: String, currentPct: Int, requestedPct: Int, confirmed: Boolean): FloorChange =
        floorChange(currentPct, requestedPct, confirmed, criticalPct(profile), highestFloorPct(profile))

    /**
     * The takeoff battery problems, in the order `battery_below_takeoff`, `battery_not_above_floor`; only
     * `battery_unknown` without a reading.
     */
    fun takeoffProblems(batteryPct: Int?, floorPct: Int, minTakeoffPct: Int): List<String> {
        if (batteryPct == null) return listOf(ProblemCodes.BATTERY_UNKNOWN)
        val problems = mutableListOf<String>()
        if (batteryPct < minTakeoffPct) problems += ProblemCodes.BATTERY_BELOW_TAKEOFF
        if (batteryPct <= floorPct) problems += ProblemCodes.BATTERY_NOT_ABOVE_FLOOR
        return problems
    }
}
