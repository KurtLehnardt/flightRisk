package com.flightrisk.mission.checks

import com.flightrisk.mission.params.PhoneParams

/**
 * The GCS failsafe check (`S-GCS`, spec section 6.2), pinned by `gcs_failsafe_cases.json` `gcs`.
 *
 * The phone is the ground control station, so losing it must return the drone home. Each autopilot's checks run
 * in a fixed order and every failed check is one problem; an unreadable parameter fails closed (`unreadable`).
 * The per-autopilot checks are a table keyed by the autopilot name the adapter declares.
 */
object GcsFailsafe {
    /** ArduPilot FS_GCS_ENABLE values that return home: 1 RTL, 3 SmartRTL or RTL, 6 DO_LAND_START or RTL. */
    private val AP_RETURN_ACTIONS = setOf(1, 3, 6)

    /** ArduPilot FS_OPTIONS bit 1 (value 2): continue the mission in Auto on a GCS failsafe. */
    private const val AP_CONTINUE_IN_AUTO_BIT = 2L

    /** PX4 NAV_DLL_ACT value 2: Return. */
    private val PX4_RETURN_ACTIONS = setOf(2)

    /** PX4 COM_DLL_EXCEPT bits 0 (Mission) and 1 (Hold): either keeps a drone flying without the phone. */
    private const val PX4_EXCEPT_REFUSED_BITS = 3L

    /** The name the problem uses when neither ArduPilot GCS sysid name can be read. */
    const val AP_SYSID_NAMES = "SYSID_MYGCS / MAV_GCS_SYSID"

    private class Dialect(val params: List<String>, val check: (ParamReader, MutableList<CheckProblem>) -> Unit)

    private val DIALECTS: Map<String, Dialect> = mapOf(
        Autopilots.ARDUPILOT to Dialect(
            listOf("FS_GCS_ENABLE", "FS_GCS_TIMEOUT", "FS_OPTIONS", "SYSID_MYGCS", "MAV_GCS_SYSID", "MAV_GCS_SYSID_HI"),
            ::ardupilotChecks,
        ),
        Autopilots.PX4 to Dialect(listOf("NAV_DLL_ACT", "COM_DL_LOSS_T", "COM_DLL_EXCEPT"), ::px4Checks),
    )

    /** Every parameter the check may read for [autopilot], so an adapter can fetch them once. */
    fun params(autopilot: String?): List<String> = autopilot?.let { DIALECTS[it] }?.params.orEmpty()

    /** The GCS failsafe problems of a vehicle; empty when losing the phone returns it home. */
    fun problems(autopilot: String?, read: ParamReader): List<CheckProblem> {
        val dialect = autopilot?.let { DIALECTS[it] } ?: return listOf(CheckProblem(ProblemCodes.AUTOPILOT_UNKNOWN))
        val problems = mutableListOf<CheckProblem>()
        dialect.check(read, problems)
        return problems.toList()
    }

    private fun unreadable(name: String) = CheckProblem(ProblemCodes.UNREADABLE, name, null)

    private fun ardupilotChecks(read: ParamReader, out: MutableList<CheckProblem>) {
        val enable = read.finite("FS_GCS_ENABLE")
        when {
            enable == null -> out += unreadable("FS_GCS_ENABLE")
            !intIn(enable, AP_RETURN_ACTIONS) ->
                out += CheckProblem(ProblemCodes.GCS_ACTION_NOT_RETURN, "FS_GCS_ENABLE", enable)
        }
        val timeout = read.finite("FS_GCS_TIMEOUT")
        when {
            timeout == null -> out += unreadable("FS_GCS_TIMEOUT")
            timeout <= 0 -> out += CheckProblem(ProblemCodes.GCS_TIMEOUT_UNSET, "FS_GCS_TIMEOUT", timeout)
        }
        val options = read.finite("FS_OPTIONS")
        when {
            options == null -> out += unreadable("FS_OPTIONS")
            // A bitmask that is not a whole number cannot be judged, so it fails closed.
            !isWhole(options) || options.toLong() and AP_CONTINUE_IN_AUTO_BIT != 0L ->
                out += CheckProblem(ProblemCodes.GCS_CONTINUES_MISSION, "FS_OPTIONS", options)
        }
        ardupilotSysid(read)?.let { out += it }
    }

    /**
     * Whether the vehicle accepts the phone's sysid. 4.6 has SYSID_MYGCS. 4.7 renamed it MAV_GCS_SYSID and added
     * MAV_GCS_SYSID_HI, read only after MAV_GCS_SYSID: when it is at least MAV_GCS_SYSID, the range is accepted.
     */
    private fun ardupilotSysid(read: ParamReader): CheckProblem? {
        val gcs = PhoneParams.GCS_SYSTEM_ID.toDouble()
        val old = read.finite("SYSID_MYGCS")
        if (old != null) {
            return if (old == gcs) null else CheckProblem(ProblemCodes.GCS_SYSID_MISMATCH, "SYSID_MYGCS", old)
        }
        val lo = read.finite("MAV_GCS_SYSID") ?: return unreadable(AP_SYSID_NAMES)
        if (lo == gcs) return null
        val hi = read.finite("MAV_GCS_SYSID_HI")
        val inRange = hi != null && hi >= lo && lo <= gcs && gcs <= hi
        return if (inRange) null else CheckProblem(ProblemCodes.GCS_SYSID_MISMATCH, "MAV_GCS_SYSID", lo)
    }

    private fun px4Checks(read: ParamReader, out: MutableList<CheckProblem>) {
        val action = read.finite("NAV_DLL_ACT")
        when {
            action == null -> out += unreadable("NAV_DLL_ACT")
            !intIn(action, PX4_RETURN_ACTIONS) ->
                out += CheckProblem(ProblemCodes.GCS_ACTION_NOT_RETURN, "NAV_DLL_ACT", action)
        }
        val timeout = read.finite("COM_DL_LOSS_T")
        when {
            timeout == null -> out += unreadable("COM_DL_LOSS_T")
            timeout <= 0 -> out += CheckProblem(ProblemCodes.GCS_TIMEOUT_UNSET, "COM_DL_LOSS_T", timeout)
        }
        val except = read.finite("COM_DLL_EXCEPT")
        when {
            except == null -> out += unreadable("COM_DLL_EXCEPT")
            !isWhole(except) || except.toLong() and PX4_EXCEPT_REFUSED_BITS != 0L ->
                out += CheckProblem(ProblemCodes.GCS_CONTINUES_MISSION, "COM_DLL_EXCEPT", except)
        }
    }
}
