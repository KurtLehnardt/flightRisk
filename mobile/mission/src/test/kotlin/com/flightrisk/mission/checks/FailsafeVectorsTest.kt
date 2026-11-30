package com.flightrisk.mission.checks

import com.flightrisk.mission.checks.JsonValues.list
import com.flightrisk.mission.checks.JsonValues.num
import com.flightrisk.mission.checks.JsonValues.obj
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/** Every case of failsafe_vectors.json: the port gives Python's exact problem list. */
class FailsafeVectorsTest {
    private val cases = JsonValues.fixture("failsafe_vectors.json")["cases"].list()

    @Test
    fun everyCaseMatchesPython() {
        assertTrue("no cases", cases.size >= 90)
        val failures = mutableListOf<String>()
        for (c in cases) {
            val case = c.obj()
            val input = case["input"].obj()
            val expected = case["expect"].obj()["problems"].list()
            val actual = FailsafeChecks.problems(
                input["autopilot"] as String?,
                JsonValues.reader(input["params"].obj()),
                geofenceCm = input["geofence_cm"].num(),
                ceilingCm = input["ceiling_cm"].num(),
                slotCm = input["slot_cm"].num(),
                sysid = input["sysid"].num()?.toInt(),
            )
            if (actual != expected) failures += "${case["id"]}:\n  expected $expected\n  actual   $actual"
        }
        assertEquals(failures.joinToString("\n"), 0, failures.size)
    }

    @Test
    fun capOffRaisesTheAltitudeFenceBound() {
        val params = mapOf(
            "GF_ACTION" to 3.0, "GF_MAX_HOR_DIST" to 60.0, "GF_MAX_VER_DIST" to 150.0, "COM_LOW_BAT_ACT" to 3.0,
            "NAV_RCL_ACT" to 2.0, "NAV_DLL_ACT" to 2.0, "RTL_RETURN_ALT" to 10.0, "MAV_SYS_ID" to 1.0,
        )
        val read: ParamReader = { params[it] }
        val capOn = FailsafeChecks.problems(Autopilots.PX4, read, 3000.0, 3000.0, 1500.0, 1)
        assertEquals(listOf("GF_MAX_VER_DIST=150 m; need above the 30 m ceiling and at most 120 m"), capOn)
        val capOff = FailsafeChecks.problems(
            Autopilots.PX4, read, 3000.0, 3000.0, 1500.0, 1,
            maxFenceAltM = AltitudeLimit.fenceBoundM(capOn = false, limitCm = 20000),
        )
        assertEquals(emptyList<String>(), capOff)
    }

    @Test
    fun paramListsCoverEveryReadName() {
        assertTrue(FailsafeChecks.params(Autopilots.ARDUPILOT).containsAll(listOf("FENCE_ALT_MAX_TP", "RTL_ALT_M", "MAV_SYSID")))
        assertTrue(FailsafeChecks.params(Autopilots.PX4).contains("RTL_RETURN_ALT"))
        assertTrue(FailsafeChecks.params("betaflight").isEmpty())
        assertTrue(FailsafeChecks.params(null).isEmpty())
    }
}
