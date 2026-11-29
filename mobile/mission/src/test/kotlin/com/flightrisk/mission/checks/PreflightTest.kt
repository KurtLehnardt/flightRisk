package com.flightrisk.mission.checks

import com.flightrisk.mission.params.PhoneParams
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** The composed preflight of spec section 6 (the 6.5 checks have no fixture; these are their tests). */
class PreflightTest {
    private val px4Params = mapOf(
        "GF_ACTION" to 3.0, "GF_MAX_HOR_DIST" to 60.0, "GF_MAX_VER_DIST" to 50.0, "COM_LOW_BAT_ACT" to 3.0,
        "NAV_RCL_ACT" to 2.0, "NAV_DLL_ACT" to 2.0, "RTL_RETURN_ALT" to 10.0, "MAV_SYS_ID" to 1.0,
        "COM_DL_LOSS_T" to 10.0, "COM_DLL_EXCEPT" to 0.0,
    )

    private fun mavlink(readParam: ParamReader? = { px4Params[it] }) = PreflightInput(
        profile = PhoneParams.PROFILE_GENERIC,
        floorPct = 30,
        slotCm = 1500,
        ceilingCm = 3000,
        geofenceCm = 3000,
        altitudeLimitCm = 12000,
        batteryPct = 90,
        gpsFixType = 3,
        satellites = 12,
        homeSet = true,
        homeOffsetXCm = 0,
        homeOffsetYCm = 0,
        autopilot = Autopilots.PX4,
        sysid = 1,
        readParam = readParam,
    )

    private fun tello() = PreflightInput(
        profile = PhoneParams.PROFILE_TELLO,
        floorPct = 25,
        slotCm = 100,
        ceilingCm = 200,
        geofenceCm = 500,
        altitudeLimitCm = 1000,
        batteryPct = 80,
        boardTempHighC = 80,
    )

    private fun codes(input: PreflightInput) = Preflight.problems(input).map { it.code }

    @Test
    fun healthyDronesPass() {
        assertEquals(emptyList<CheckProblem>(), Preflight.problems(mavlink()))
        assertEquals(emptyList<CheckProblem>(), Preflight.problems(tello()))
    }

    @Test
    fun gpsAndHome() {
        val weak = Preflight.problems(mavlink().copy(gpsFixType = 2, satellites = 5, homeSet = false))
        assertEquals(listOf("gps_fix", "gps_satellites", "home_unset"), weak.map { it.code })
        assertEquals(5.0, weak[1].value)
        assertEquals(8.0, weak[1].numbers["need"])
        assertEquals(listOf("gps_fix", "gps_satellites"), codes(mavlink().copy(gpsFixType = null, satellites = null)))
    }

    @Test
    fun homeOffsetOnlyForTwoOrMoreDrones() {
        val far = mavlink().copy(homeOffsetXCm = 1200, homeOffsetYCm = 0)
        assertEquals(emptyList<String>(), codes(far))
        val problems = Preflight.problems(far.copy(fleetSize = 2))
        assertEquals(listOf("home_offset"), problems.map { it.code })
        assertEquals(1200.0, problems[0].value)
        assertEquals(mapOf("max_cm" to 500.0, "dx_cm" to 1200.0, "dy_cm" to 0.0), problems[0].numbers)
        assertEquals(emptyList<String>(), codes(far.copy(fleetSize = 2, homeOffsetXCm = 300, homeOffsetYCm = 400)))
        assertEquals(listOf("home_offset"), codes(far.copy(fleetSize = 2, homeOffsetXCm = null)))
    }

    @Test
    fun batteryUsesTheDroneFloor() {
        assertEquals(listOf("battery_unknown"), codes(mavlink().copy(batteryPct = null)))
        assertEquals(listOf("battery_not_above_floor"), codes(mavlink().copy(batteryPct = 40, floorPct = 40)))
        val low = Preflight.problems(tello().copy(batteryPct = 20))
        assertEquals(listOf("battery_below_takeoff", "battery_not_above_floor"), low.map { it.code })
        assertEquals(30.0, low[0].numbers["need"])
    }

    @Test
    fun boardTemperatureRefusesWithoutShowingTheThreshold() {
        val hot = Preflight.problems(tello().copy(boardTempHighC = 95))
        assertEquals(listOf(CheckProblem(ProblemCodes.TEMPERATURE_HIGH)), hot)
        assertEquals(emptyList<CheckProblem>(), Preflight.problems(tello().copy(boardTempHighC = 94)))
        // An unknown temperature never refuses.
        assertEquals(emptyList<CheckProblem>(), Preflight.problems(tello().copy(boardTempHighC = null)))
        // The temperature row does not apply to autopilot drones.
        assertEquals(emptyList<CheckProblem>(), Preflight.problems(mavlink().copy(boardTempHighC = 120)))
    }

    @Test
    fun altitude() {
        assertEquals(listOf("ceiling_above_limit"), codes(tello().copy(altitudeLimitCm = 150)))
        assertEquals(listOf("altitude_limit_unknown"), codes(tello().copy(altitudeLimitCm = null)))
    }

    @Test
    fun autopilotChecksFailClosed() {
        val none = Preflight.problems(mavlink(readParam = null))
        assertTrue(none.any { it.code == ProblemCodes.FAILSAFE })
        assertEquals(
            listOf("COM_DLL_EXCEPT", "COM_DL_LOSS_T", "NAV_DLL_ACT"),
            none.filter { it.code == ProblemCodes.UNREADABLE }.mapNotNull { it.param }.sorted(),
        )
        val land = Preflight.problems(mavlink(readParam = { if (it == "NAV_DLL_ACT") 3.0 else px4Params[it] }))
        assertEquals(listOf(CheckProblem(ProblemCodes.GCS_ACTION_NOT_RETURN, "NAV_DLL_ACT", 3.0)), land)
        assertEquals(listOf("autopilot_unknown"), codes(mavlink().copy(autopilot = "betaflight")))
        assertEquals(listOf("autopilot_unknown"), codes(mavlink().copy(autopilot = null)))
    }

    @Test
    fun failsafeTextIsPython() {
        val problems = Preflight.problems(mavlink(readParam = { if (it == "GF_MAX_HOR_DIST") 40.0 else px4Params[it] }))
        assertEquals(1, problems.size)
        assertEquals(ProblemCodes.FAILSAFE, problems[0].code)
        assertEquals("GF_MAX_HOR_DIST=40 m is inside the edge geofence; need at least 47 m", problems[0].text)
    }

    @Test
    fun paramNamesCoverBothChecks() {
        val names = Preflight.paramNames(Autopilots.ARDUPILOT)
        assertTrue(names.containsAll(listOf("FENCE_ENABLE", "FS_GCS_ENABLE", "MAV_GCS_SYSID_HI")))
        assertEquals(names.distinct(), names)
        assertTrue(Preflight.paramNames(Autopilots.PX4).containsAll(listOf("GF_ACTION", "COM_DLL_EXCEPT")))
    }

    @Test
    fun video() {
        assertEquals(CheckProblem(ProblemCodes.VIDEO_NONE), Preflight.videoProblem(0))
        assertNull(Preflight.videoProblem(1))
    }
}
