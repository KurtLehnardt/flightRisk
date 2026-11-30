package com.flightrisk.mission.checks

import com.flightrisk.mission.params.ParamValue
import com.flightrisk.mission.params.PhoneParams
import kotlin.math.roundToLong
import kotlin.math.sqrt

/**
 * What one drone's preflight checks against: its plan values and its latest readings.
 *
 * Which checks apply follows the profile the adapter declares, through the registry rows that profile has: GPS and
 * home checks where `gps.min_satellites` applies, the home offset where `home.max_offset_cm` applies, the board
 * temperature where `tello.temp_refuse_c` applies, and the autopilot failsafe and GCS checks on every GPS unit.
 * A reading that is null is unknown and fails closed where a check needs it; an unknown board temperature never
 * refuses (`flightrisk/drone/temp_preflight.py`).
 */
data class PreflightInput(
    val profile: String,
    /** This drone's return floor after any change (section 6.4). */
    val floorPct: Int,
    val slotCm: Int,
    val ceilingCm: Int,
    val geofenceCm: Int,
    /** The drone's altitude limit ([AltitudeLimit.limitCm]), or null when it cannot be computed. */
    val altitudeLimitCm: Int?,
    val capOn: Boolean = true,
    /** Drones in the plan; the home offset is checked for 2 or more. */
    val fleetSize: Int = 1,
    val batteryPct: Int? = null,
    /** The GPS fix type as MAVLink reports it (3 is a 3D fix). */
    val gpsFixType: Int? = null,
    val satellites: Int? = null,
    val homeSet: Boolean = false,
    /** The drone's takeoff point minus its autopilot home, in the plan frame: how far to move the drone. */
    val homeOffsetXCm: Int? = null,
    val homeOffsetYCm: Int? = null,
    /** The highest board temperature of a fresh reading, in degrees Celsius. Never shown to a user. */
    val boardTempHighC: Int? = null,
    /** The autopilot name the adapter declared ([Autopilots]). */
    val autopilot: String? = null,
    /** The vehicle's own system id, which its system id parameter must match. */
    val sysid: Int? = null,
    /** Reads the vehicle's parameters, fetched beforehand ([Preflight.paramNames]); null reads nothing. */
    val readParam: ParamReader? = null,
)

/** The preflight a `RunPreflight(id)` command runs (spec section 6). Pure: no I/O, no clock. */
object Preflight {
    /** A 3D GPS fix in MAVLink's `GPS_FIX_TYPE`. */
    const val GPS_FIX_3D = 3

    private const val GPS_SATELLITES_ID = "gps.min_satellites"
    private const val HOME_MAX_OFFSET_ID = "home.max_offset_cm"
    private const val TEMP_REFUSE_ID = "tello.temp_refuse_c"

    private fun profileInt(id: String, profile: String): Int? =
        (PhoneParams.rowsById[id]?.defaults?.get(profile) as? ParamValue.Num)?.value?.toInt()

    /** Every autopilot parameter the checks read, so the adapter can fetch them before the preflight. */
    fun paramNames(autopilot: String?): List<String> =
        (FailsafeChecks.params(autopilot) + GcsFailsafe.params(autopilot)).distinct()

    /** Every problem of one drone, in check order; empty when it may take off. */
    fun problems(input: PreflightInput): List<CheckProblem> {
        val out = mutableListOf<CheckProblem>()
        batteryProblems(input, out)
        val minSatellites = profileInt(GPS_SATELLITES_ID, input.profile)
        if (minSatellites != null) gpsProblems(input, minSatellites, out)
        val maxOffset = profileInt(HOME_MAX_OFFSET_ID, input.profile)
        if (maxOffset != null && input.fleetSize >= 2) homeOffsetProblem(input, maxOffset)?.let { out += it }
        val refuseC = profileInt(TEMP_REFUSE_ID, input.profile)
        if (refuseC != null && input.boardTempHighC != null && input.boardTempHighC >= refuseC) {
            // The threshold is a development-drone fact: the problem carries no number to show.
            out += CheckProblem(ProblemCodes.TEMPERATURE_HIGH)
        }
        altitudeProblems(input, out)
        if (minSatellites != null) autopilotProblems(input, out)
        return out.toList()
    }

    /** The problem when no drone of the mission has live video (Fly needs at least one); null otherwise. */
    fun videoProblem(liveVideoDrones: Int): CheckProblem? =
        if (liveVideoDrones > 0) null else CheckProblem(ProblemCodes.VIDEO_NONE)

    private fun batteryProblems(input: PreflightInput, out: MutableList<CheckProblem>) {
        val minTakeoff = BatteryRules.minTakeoffPct(input.profile)
        for (code in BatteryRules.takeoffProblems(input.batteryPct, input.floorPct, minTakeoff)) {
            val need = when (code) {
                ProblemCodes.BATTERY_BELOW_TAKEOFF -> mapOf("need" to minTakeoff.toDouble())
                ProblemCodes.BATTERY_NOT_ABOVE_FLOOR -> mapOf("floor" to input.floorPct.toDouble())
                else -> emptyMap()
            }
            out += CheckProblem(code, value = input.batteryPct?.toDouble(), numbers = need)
        }
    }

    private fun gpsProblems(input: PreflightInput, minSatellites: Int, out: MutableList<CheckProblem>) {
        if (input.gpsFixType == null || input.gpsFixType < GPS_FIX_3D) {
            out += CheckProblem(
                ProblemCodes.GPS_FIX, value = input.gpsFixType?.toDouble(),
                numbers = mapOf("need" to GPS_FIX_3D.toDouble()),
            )
        }
        if (input.satellites == null || input.satellites < minSatellites) {
            out += CheckProblem(
                ProblemCodes.GPS_SATELLITES, value = input.satellites?.toDouble(),
                numbers = mapOf("need" to minSatellites.toDouble()),
            )
        }
        if (!input.homeSet) out += CheckProblem(ProblemCodes.HOME_UNSET)
    }

    private fun homeOffsetProblem(input: PreflightInput, maxOffsetCm: Int): CheckProblem? {
        if (!input.homeSet) return null // Reported as home_unset.
        val dx = input.homeOffsetXCm
        val dy = input.homeOffsetYCm
        if (dx == null || dy == null) {
            return CheckProblem(ProblemCodes.HOME_OFFSET, numbers = mapOf("max_cm" to maxOffsetCm.toDouble()))
        }
        val offset = sqrt(dx.toDouble() * dx + dy.toDouble() * dy)
        if (offset <= maxOffsetCm) return null
        return CheckProblem(
            ProblemCodes.HOME_OFFSET,
            value = offset.roundToLong().toDouble(),
            numbers = mapOf("max_cm" to maxOffsetCm.toDouble(), "dx_cm" to dx.toDouble(), "dy_cm" to dy.toDouble()),
        )
    }

    private fun altitudeProblems(input: PreflightInput, out: MutableList<CheckProblem>) {
        val limit = input.altitudeLimitCm
        if (limit == null) {
            out += CheckProblem(ProblemCodes.ALTITUDE_LIMIT_UNKNOWN)
        } else if (input.ceilingCm > limit) {
            out += CheckProblem(
                ProblemCodes.CEILING_ABOVE_LIMIT, value = input.ceilingCm.toDouble(),
                numbers = mapOf("limit_cm" to limit.toDouble()),
            )
        }
    }

    private fun autopilotProblems(input: PreflightInput, out: MutableList<CheckProblem>) {
        if (FailsafeChecks.params(input.autopilot).isEmpty()) {
            out += CheckProblem(ProblemCodes.AUTOPILOT_UNKNOWN)
            return
        }
        val read: ParamReader = input.readParam ?: { null }
        val bound = input.altitudeLimitCm?.let { AltitudeLimit.fenceBoundM(input.capOn, it) }
            ?: FailsafeChecks.MAX_FENCE_ALT_M
        val failsafe = FailsafeChecks.problems(
            input.autopilot, read,
            geofenceCm = input.geofenceCm.toDouble(),
            ceilingCm = input.ceilingCm.toDouble(),
            slotCm = input.slotCm.toDouble(),
            sysid = input.sysid ?: FailsafeChecks.DEFAULT_SYSID,
            maxFenceAltM = bound,
        )
        for (text in failsafe) out += CheckProblem(ProblemCodes.FAILSAFE, text = text)
        out += GcsFailsafe.problems(input.autopilot, read)
    }
}
