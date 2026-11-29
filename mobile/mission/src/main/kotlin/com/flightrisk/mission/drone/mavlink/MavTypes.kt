package com.flightrisk.mission.drone.mavlink

import com.flightrisk.mission.machine.Outcome

// Types of the MAVLink client (spec section 5.3, tests/fixtures/mission_core/mavlink_transcripts.json).

/** The autopilots the client flies. Any other autopilot is refused at connect. */
enum class Autopilot(val wire: String, val id: Int) {
    ARDUPILOT("ardupilot", 3),
    PX4("px4", 12),
    ;

    companion object {
        fun fromId(id: Int): Autopilot? = entries.firstOrNull { it.id == id }
    }
}

/** What a flight mode means to the mission: the roles of the transcripts' `modes` table. */
enum class ModeRole(val wire: String) {
    MISSION("mission"),
    TAKEOFF("takeoff"),
    HOLD("hold"),
    RETURN("return"),
    LAND("land"),
    OTHER("other"),
}

data class ModeInfo(val name: String, val role: ModeRole)

/** The flight mode tables of ArduCopter and PX4 and the `MAV_CMD_DO_SET_MODE` parameters of each role. */
object MavModes {
    private val ardupilot: Map<Long, ModeInfo> = mapOf(
        0L to ModeInfo("STABILIZE", ModeRole.OTHER),
        1L to ModeInfo("ACRO", ModeRole.OTHER),
        2L to ModeInfo("ALT_HOLD", ModeRole.OTHER),
        3L to ModeInfo("AUTO", ModeRole.MISSION),
        4L to ModeInfo("GUIDED", ModeRole.HOLD),
        5L to ModeInfo("LOITER", ModeRole.OTHER),
        6L to ModeInfo("RTL", ModeRole.RETURN),
        7L to ModeInfo("CIRCLE", ModeRole.OTHER),
        9L to ModeInfo("LAND", ModeRole.LAND),
        16L to ModeInfo("POSHOLD", ModeRole.OTHER),
        17L to ModeInfo("BRAKE", ModeRole.OTHER),
        20L to ModeInfo("GUIDED_NOGPS", ModeRole.OTHER),
        21L to ModeInfo("SMART_RTL", ModeRole.RETURN),
        27L to ModeInfo("AUTO_RTL", ModeRole.RETURN),
    )

    private val px4: Map<Long, ModeInfo> = mapOf(
        65536L to ModeInfo("MANUAL", ModeRole.OTHER),
        131072L to ModeInfo("ALTCTL", ModeRole.OTHER),
        196608L to ModeInfo("POSCTL", ModeRole.OTHER),
        17039360L to ModeInfo("AUTO.READY", ModeRole.OTHER),
        33816576L to ModeInfo("AUTO.TAKEOFF", ModeRole.TAKEOFF),
        50593792L to ModeInfo("AUTO.LOITER", ModeRole.HOLD),
        67371008L to ModeInfo("AUTO.MISSION", ModeRole.MISSION),
        84148224L to ModeInfo("AUTO.RTL", ModeRole.RETURN),
        100925440L to ModeInfo("AUTO.LAND", ModeRole.LAND),
        151257088L to ModeInfo("AUTO.PRECLAND", ModeRole.LAND),
        327680L to ModeInfo("ACRO", ModeRole.OTHER),
        393216L to ModeInfo("OFFBOARD", ModeRole.OTHER),
        458752L to ModeInfo("STABILIZED", ModeRole.OTHER),
    )

    /** The mode for [customMode] (an unsigned 32-bit value); an unknown one is `MODE_<n>` with role other. */
    fun lookup(autopilot: Autopilot, customMode: Long): ModeInfo {
        val table = if (autopilot == Autopilot.ARDUPILOT) ardupilot else px4
        return table[customMode] ?: ModeInfo("MODE_$customMode", ModeRole.OTHER)
    }

    /** All known modes of [autopilot], keyed by custom mode. */
    fun table(autopilot: Autopilot): Map<Long, ModeInfo> = if (autopilot == Autopilot.ARDUPILOT) ardupilot else px4

    /**
     * The `MAV_CMD_DO_SET_MODE` parameters 1 to 3 that select [role], or null for a role the phone never
     * commands by mode. ArduCopter: base mode flag, custom mode, 0. PX4: base mode flag, main mode AUTO (4),
     * sub mode.
     */
    fun setModeParams(autopilot: Autopilot, role: ModeRole): Triple<Float, Float, Float>? = when (autopilot) {
        Autopilot.ARDUPILOT -> when (role) {
            ModeRole.HOLD -> Triple(1f, 4f, 0f)
            ModeRole.MISSION -> Triple(1f, 3f, 0f)
            ModeRole.LAND -> Triple(1f, 9f, 0f)
            else -> null
        }
        Autopilot.PX4 -> when (role) {
            ModeRole.HOLD -> Triple(1f, 4f, 3f)
            ModeRole.MISSION -> Triple(1f, 4f, 4f)
            ModeRole.LAND -> Triple(1f, 4f, 6f)
            else -> null
        }
    }
}

/** `MAV_TYPE` values of multirotors, the only vehicles the client flies. */
internal val MULTIROTOR_TYPES: Set<Int> = setOf(2, 3, 13, 14, 15, 29, 35)

/** How an operation ended (plan section 2.2). */
sealed interface MavOutcome<out T> {
    data class Ok<out T>(val value: T) : MavOutcome<T>

    /**
     * The vehicle or the client said no. [reason] is a short code; [details] carries the numbers that explain
     * it (`mav_result`, `step`, `param_error`, `mission_result`, `autopilot`, `mav_type`).
     */
    data class Refused(val reason: String, val details: Map<String, Any> = emptyMap()) : MavOutcome<Nothing>

    data object Timeout : MavOutcome<Nothing>

    /** The reducer's [Outcome] of this result. */
    val outcome: Outcome
        get() = when (this) {
            is Ok -> Outcome.OK
            is Refused -> Outcome.REFUSED
            Timeout -> Outcome.TIMEOUT
        }
}

data class ConnectInfo(val sysid: Int, val compid: Int, val autopilot: Autopilot, val mavType: Int)

data class StreamsResult(val accepted: List<Int>, val refused: List<Int>)

data class HomePosition(val latE7: Int, val lonE7: Int, val altMm: Int)

data class AutopilotVersionInfo(val version: String, val releaseType: Int, val capabilities: Long)

/** A parameter reading: [value] is decoded for the autopilot (byte-wise on PX4, a C cast on ArduPilot). */
data class ParamReading(val name: String, val value: Double, val type: Int)

data class StatusText(val severity: Int, val text: String)

/** One item of a mission upload. Altitudes are metres above home times 100; speeds are cm/s. */
sealed interface MissionItem {
    data class Takeoff(val latE7: Int, val lonE7: Int, val altCm: Int) : MissionItem

    data class Speed(val cmPerS: Int) : MissionItem

    data class Waypoint(val latE7: Int, val lonE7: Int, val altCm: Int) : MissionItem

    data object Return : MissionItem
}

data class HomePoint(val latE7: Int, val lonE7: Int)

/** The raw telemetry the client holds, each reading with the time it arrived (milliseconds on the client clock). */
data class MavSnapshot(
    val linkUp: Boolean,
    val controlLink: Boolean,
    val sysid: Int?,
    val compid: Int?,
    val autopilot: Autopilot?,
    val armed: Boolean?,
    val mode: String?,
    val role: ModeRole?,
    val commanded: Boolean?,
    val latE7: Int?,
    val lonE7: Int?,
    val relAltMm: Int?,
    val headingCdeg: Int?,
    val positionAtMs: Long?,
    val batteryPct: Int?,
    val batteryAtMs: Long?,
    val voltageMv: Int?,
    val gpsFix: Int?,
    val satellites: Int?,
    val gpsAtMs: Long?,
    /** `on_ground`, `in_air`, `takeoff`, `landing` or null. */
    val landed: String?,
    val landedAtMs: Long?,
    /** The plan's item index of the current mission item (the ArduPilot home placeholder is not counted). */
    val missionItem: Int?,
    val home: HomePosition?,
)

/** Timing of the client, from the `timing` block of the transcripts. */
data class MavConfig(
    val tries: Int = 3,
    val retryMs: Long = 1000,
    val heartbeatMs: Long = 1000,
    val linkLossMs: Long = 3000,
    val missionIdleMs: Long = 3000,
    /** Largest number of status texts kept. */
    val statusTextCap: Int = 100,
)
