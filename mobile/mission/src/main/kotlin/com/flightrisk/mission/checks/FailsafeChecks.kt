package com.flightrisk.mission.checks

import kotlin.math.sqrt

/**
 * Port of `failsafe_problems` (`flightrisk/drone/autopilot.py:301-414`), pinned by `failsafe_vectors.json`.
 *
 * The autopilot's own failsafes are the backstop when the phone is gone: its fence must contain the drone's
 * geofence, its altitude fence must be above the ceiling and at most the altitude bound, its battery and RC-loss
 * actions must land or return, its return altitude must be at or below the drone's slot, and its system id must
 * match. Every problem is operator text equal to Python's. Unreadable parameters fail closed.
 *
 * The per-autopilot checks are a table keyed by the autopilot name the adapter declares, as in Python.
 */
object FailsafeChecks {
    /** The autopilot's horizontal fence must contain the square geofence's corners plus this margin. */
    const val FENCE_MARGIN_M = 5.0

    /** The regulatory ceiling no altitude fence may exceed while the cap is on. */
    const val MAX_FENCE_ALT_M = 120.0

    /** The system id every factory autopilot uses. */
    const val DEFAULT_SYSID = 1

    /** ArduCopter FENCE_TYPE bits: 1 max altitude, 2 circle. */
    private const val AP_FENCE_ALT_MAX_BIT = 1L
    private const val AP_FENCE_CIRCLE_BIT = 2L

    /** ArduCopter 4.7 FENCE_ALT_MAX_TP: 1 is "above home", the only frame the check accepts. */
    private const val AP_FENCE_ALT_FRAME_ABOVE_HOME = 1.0

    private val AP_FENCE_ACTIONS = setOf(1, 2, 3, 4, 5)
    private val AP_BATT_ACTIONS = setOf(1, 2, 3, 4, 6, 7)
    private val AP_RC_LOSS_ACTIONS = setOf(1, 3, 4, 5, 6, 7)
    private val PX4_FENCE_ACTIONS = setOf(2, 3, 5)
    private val PX4_BATT_ACTIONS = setOf(2, 3)
    private val PX4_LOSS_ACTIONS = setOf(2, 3)

    /** A parameter name and the factor that converts its unit to the unit the checks use (centimetres). */
    private data class Name(val name: String, val factor: Double)

    /** ArduCopter renames: the new name is read first, the 4.6 name only when the new one cannot be read. */
    private val AP_RETURN_ALTITUDE = listOf(Name("RTL_ALT_M", 100.0), Name("RTL_ALT", 1.0))
    private val AP_SYSTEM_ID = listOf(Name("MAV_SYSID", 1.0), Name("SYSID_THISMAV", 1.0))

    private class Context(
        val read: ParamReader,
        val fenceNeededM: Double?,
        val ceilingM: Double?,
        val boundM: Double,
    ) {
        val problems = mutableListOf<String>()

        fun value(name: String): Double? = read.finite(name)

        fun need(name: String, allowed: Set<Int>, what: String) {
            val v = value(name)
            if (v == null) {
                problems += "cannot read $name; need $what"
            } else if (!intIn(v, allowed)) {
                problems += "$name=${PyText.g(v)}; need one of ${PyText.sortedList(allowed)} ($what)"
            }
        }

        fun lowText(): String = if (ceilingM == null) "" else "above the ${PyText.g(ceilingM)} m ceiling and "
    }

    private class Dialect(
        val params: List<String>,
        val returnAltitude: List<Name>,
        val systemId: List<Name>,
        val check: (Context) -> Unit,
    )

    private val DIALECTS: Map<String, Dialect> = mapOf(
        Autopilots.ARDUPILOT to Dialect(
            params = listOf(
                "FENCE_ENABLE", "FENCE_TYPE", "FENCE_ACTION", "FENCE_RADIUS", "FENCE_ALT_MAX", "FENCE_ALT_MAX_TP",
                "BATT_FS_LOW_ACT", "BATT_FS_CRT_ACT", "BATT_LOW_VOLT", "BATT_LOW_MAH", "BATT_ARM_VOLT",
                "FS_THR_ENABLE", "RTL_ALT_M", "RTL_ALT", "MAV_SYSID", "SYSID_THISMAV",
            ),
            returnAltitude = AP_RETURN_ALTITUDE,
            systemId = AP_SYSTEM_ID,
            check = ::ardupilotChecks,
        ),
        Autopilots.PX4 to Dialect(
            params = listOf(
                "GF_ACTION", "GF_MAX_HOR_DIST", "GF_MAX_VER_DIST", "COM_LOW_BAT_ACT", "NAV_RCL_ACT", "NAV_DLL_ACT",
                "RTL_RETURN_ALT", "MAV_SYS_ID",
            ),
            returnAltitude = listOf(Name("RTL_RETURN_ALT", 100.0)),
            systemId = listOf(Name("MAV_SYS_ID", 1.0)),
            check = ::px4Checks,
        ),
    )

    /** Every parameter the checks read for [autopilot], so an adapter can fetch them once; empty when unknown. */
    fun params(autopilot: String?): List<String> = autopilot?.let { DIALECTS[it] }?.params.orEmpty()

    /**
     * The failsafe problems of a vehicle, as Python's operator text; empty when it passes.
     *
     * [geofenceCm], [ceilingCm] and [slotCm] are this drone's plan values (null skips the comparison), and [sysid]
     * the system id the vehicle must have (null skips it). [maxFenceAltM] is the altitude fence's upper bound:
     * [MAX_FENCE_ALT_M] while the altitude cap is on, which makes the result equal Python's, and the altitude limit
     * in metres when the cap is off (spec section 6.1).
     */
    fun problems(
        autopilot: String?,
        read: ParamReader,
        geofenceCm: Double? = null,
        ceilingCm: Double? = null,
        slotCm: Double? = null,
        sysid: Int? = DEFAULT_SYSID,
        maxFenceAltM: Double = MAX_FENCE_ALT_M,
    ): List<String> {
        val dialect = autopilot?.let { DIALECTS[it] }
            ?: return listOf("autopilot type unknown (${PyText.repr(autopilot)}); cannot check its failsafes")
        val fenceNeededM = geofenceCm?.let { sqrt(2.0) * it / 100.0 + FENCE_MARGIN_M }
        val ctx = Context(read, fenceNeededM, ceilingCm?.let { it / 100.0 }, maxFenceAltM)
        dialect.check(ctx)

        val (rtlCm, rtlName) = readFirst(ctx, dialect.returnAltitude)
        if (rtlCm == null) {
            ctx.problems += "cannot read $rtlName (return altitude)"
        } else if (slotCm != null && rtlCm > slotCm + 1e-6) {
            ctx.problems += "$rtlName return altitude ${PyText.g(rtlCm / 100)} m is above this drone's slot " +
                "${PyText.g(slotCm / 100)} m; the autopilot's own RC-loss or battery return would climb through " +
                "other slots (set it at or below the slot; 0 returns at the current height)"
        }
        if (sysid != null) {
            val (found, sysidName) = readFirst(ctx, dialect.systemId)
            if (found == null) {
                ctx.problems += "cannot read $sysidName (system id)"
            } else if (found.toLong() != sysid.toLong()) {
                ctx.problems += "autopilot system id is ${PyText.g(found)}, expected $sysid (--mavlink-sysid)"
            }
        }
        return ctx.problems.toList()
    }

    /** The first readable value among [names] times its factor, and its name; null and every name joined if none. */
    private fun readFirst(ctx: Context, names: List<Name>): Pair<Double?, String> {
        for (n in names) {
            val v = ctx.value(n.name)
            if (v != null) return Pair(v * n.factor, n.name)
        }
        return Pair(null, names.joinToString(" / ") { it.name })
    }

    private fun ardupilotChecks(ctx: Context) {
        val p = ctx.problems
        val enable = ctx.value("FENCE_ENABLE")
        if (enable != 1.0) {
            p += "FENCE_ENABLE=${enable?.let { PyText.g(it) } ?: "unreadable"}; need 1 (autopilot fence on)"
        }
        val ftype = ctx.value("FENCE_TYPE")
        if (ftype == null || !isWhole(ftype)) {
            p += "cannot read FENCE_TYPE; need the circle (2) and max-altitude (1) fences"
        } else {
            val bits = ftype.toLong()
            if (bits and AP_FENCE_CIRCLE_BIT == 0L) {
                p += "FENCE_TYPE=$bits; need the circle fence (bit 2) so its radius can be checked"
            }
            if (bits and AP_FENCE_ALT_MAX_BIT == 0L) {
                p += "FENCE_TYPE=$bits; need the max-altitude fence (bit 1)"
            }
        }
        ctx.need("FENCE_ACTION", AP_FENCE_ACTIONS, "a fence breach must land or return")
        val radius = ctx.value("FENCE_RADIUS")
        if (radius == null) {
            p += "cannot read FENCE_RADIUS"
        } else if (ctx.fenceNeededM != null && radius < ctx.fenceNeededM) {
            p += "FENCE_RADIUS=${PyText.g(radius)} m is inside the edge geofence; " +
                "need at least ${PyText.fixed0(ctx.fenceNeededM)} m"
        }
        val altMax = ctx.value("FENCE_ALT_MAX")
        if (altMax == null) {
            p += "cannot read FENCE_ALT_MAX"
        } else if (altMax > ctx.boundM || (ctx.ceilingM != null && altMax <= ctx.ceilingM)) {
            p += "FENCE_ALT_MAX=${PyText.g(altMax)} m; need ${ctx.lowText()}at most ${PyText.g(ctx.boundM)} m"
        }
        // Copter 4.7 can make FENCE_ALT_MAX relative to sea level, the EKF origin or terrain. A missing
        // FENCE_ALT_MAX_TP is accepted only when the vehicle answers to the 4.6 return-altitude name and not to
        // the 4.7 one, so a 4.7 vehicle whose FENCE_ALT_MAX_TP cannot be read is refused.
        val altFrame = ctx.read("FENCE_ALT_MAX_TP")
        val absentOn46 = altFrame == null && ctx.value("RTL_ALT_M") == null && ctx.value("RTL_ALT") != null
        val frameFinite = altFrame != null && altFrame.isFinite()
        if (!absentOn46 && (!frameFinite || altFrame != AP_FENCE_ALT_FRAME_ABOVE_HOME)) {
            val shown = if (!frameFinite) "unreadable" else PyText.g(altFrame!!)
            p += "FENCE_ALT_MAX_TP=$shown; FENCE_ALT_MAX_TP must be 1 (altitude above home), " +
                "because FENCE_ALT_MAX is checked as metres above home"
        }
        ctx.need("BATT_FS_LOW_ACT", AP_BATT_ACTIONS, "low battery must land or return; 5 terminates")
        ctx.need("BATT_FS_CRT_ACT", AP_BATT_ACTIONS, "critical battery must land or return; 5 terminates")
        val thresholds = listOfNotNull(ctx.value("BATT_LOW_VOLT"), ctx.value("BATT_LOW_MAH"))
        if (thresholds.none { it > 0 }) {
            p += "need BATT_LOW_VOLT or BATT_LOW_MAH above 0 (low-battery threshold)"
        }
        val armVolt = ctx.value("BATT_ARM_VOLT")
        if (armVolt == null || armVolt <= 0) {
            // ArduPilot's remaining percentage counts mAh since boot, so a half-empty pack reads 100 %: arming
            // must check the voltage.
            p += "need BATT_ARM_VOLT above 0 (a partly used pack reads 100% after boot)"
        }
        ctx.need("FS_THR_ENABLE", AP_RC_LOSS_ACTIONS, "RC loss must land or return")
    }

    private fun px4Checks(ctx: Context) {
        val p = ctx.problems
        ctx.need("GF_ACTION", PX4_FENCE_ACTIONS, "a fence breach must hold, return or land")
        val hor = ctx.value("GF_MAX_HOR_DIST")
        if (hor == null || hor <= 0) {
            p += "need GF_MAX_HOR_DIST above 0 (horizontal autopilot fence)"
        } else if (ctx.fenceNeededM != null && hor < ctx.fenceNeededM) {
            p += "GF_MAX_HOR_DIST=${PyText.g(hor)} m is inside the edge geofence; " +
                "need at least ${PyText.fixed0(ctx.fenceNeededM)} m"
        }
        val ver = ctx.value("GF_MAX_VER_DIST")
        if (ver == null || ver <= 0 || ver > ctx.boundM || (ctx.ceilingM != null && ver <= ctx.ceilingM)) {
            val shown = if (ver == null) "unreadable" else "${PyText.g(ver)} m"
            p += "GF_MAX_VER_DIST=$shown; need ${ctx.lowText()}at most ${PyText.g(ctx.boundM)} m"
        }
        ctx.need("COM_LOW_BAT_ACT", PX4_BATT_ACTIONS, "low battery must land or return")
        ctx.need("NAV_RCL_ACT", PX4_LOSS_ACTIONS, "RC loss must return or land; 1 hovers, 5 and 6 stop the motors")
        ctx.need(
            "NAV_DLL_ACT", PX4_LOSS_ACTIONS,
            "data-link loss must return or land; 1 hovers, 5 and 6 stop the motors",
        )
    }
}
