package com.flightrisk.mission.checks

import com.flightrisk.mission.checks.JsonValues.list
import com.flightrisk.mission.checks.JsonValues.num
import com.flightrisk.mission.checks.JsonValues.obj
import com.flightrisk.mission.params.PhoneParams
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/** Every case of gcs_failsafe_cases.json: the GCS failsafe, return floor and takeoff battery checks. */
class GcsFailsafeCasesTest {
    private val doc = JsonValues.fixture("gcs_failsafe_cases.json")

    private data class Expect(val result: String, val minPct: Int, val maxPct: Int)

    /**
     * The owner's battery floor decision overrides the registry lower bound: a confirmed floor may go down to
     * `battery.critical_pct` + 1 (16 %) on every drone. These cases still carry the registry's 20 % lower bound for
     * other drones, so their expectation is replaced here; every other case runs as written.
     */
    private val ownerOverrides = mapOf(
        "floor.raise_free" to Expect("ok", 16, 90),
        "floor.raise_above_max" to Expect("refused", 16, 90),
        "floor.lower_asks" to Expect("needs_confirmation", 16, 90),
        "floor.lower_confirmed" to Expect("ok", 16, 90),
        "floor.lower_below_registry" to Expect("ok", 16, 90),
    )

    @Test
    fun everyGcsCase() {
        val cases = doc["gcs"].list()
        assertTrue("no cases", cases.size >= 20)
        val failures = mutableListOf<String>()
        for (c in cases) {
            val case = c.obj()
            val actual = GcsFailsafe.problems(case["autopilot"] as String, JsonValues.reader(case["params"].obj()))
            val expected = case["problems"].list().map {
                val p = it.obj()
                CheckProblem(p["code"] as String, p["param"] as String?, p["value"].num())
            }
            if (actual != expected) failures += "${case["id"]}:\n  expected $expected\n  actual   $actual"
        }
        assertEquals(failures.joinToString("\n"), 0, failures.size)
    }

    @Test
    fun everyFloorCase() {
        val cases = doc["floor"].list()
        assertTrue("no cases", cases.size >= 8)
        val failures = mutableListOf<String>()
        for (c in cases) {
            val case = c.obj()
            val id = case["id"] as String
            val change = BatteryRules.floorChange(
                currentPct = case["current_pct"].num()!!.toInt(),
                requestedPct = case["requested_pct"].num()!!.toInt(),
                confirmed = case["confirmed"] as Boolean,
                criticalPct = case["critical_pct"].num()!!.toInt(),
                maxPct = case["registry_hi_pct"].num()!!.toInt(),
            )
            val e = case["expect"].obj()
            val expected = ownerOverrides[id]
                ?: Expect(e["result"] as String, e["min_pct"].num()!!.toInt(), e["max_pct"].num()!!.toInt())
            val actual = Expect(change.result.wire, change.minPct, change.maxPct)
            if (actual != expected) failures += "$id: expected $expected, actual $actual"
            // The profile form gives the same answer from the generated registry constants.
            val byProfile = BatteryRules.floorChange(
                case["profile"] as String, case["current_pct"].num()!!.toInt(),
                case["requested_pct"].num()!!.toInt(), case["confirmed"] as Boolean,
            )
            if (byProfile != change) failures += "$id: profile form $byProfile differs from $change"
        }
        assertEquals(failures.joinToString("\n"), 0, failures.size)
    }

    @Test
    fun ownerFloorRule() {
        val generic = PhoneParams.PROFILE_GENERIC
        val tello = PhoneParams.PROFILE_TELLO
        assertEquals(25, BatteryRules.defaultFloorPct(tello))
        assertEquals(30, BatteryRules.defaultFloorPct(generic))
        for (profile in listOf(tello, generic)) {
            val start = BatteryRules.defaultFloorPct(profile)
            assertEquals(FloorResult.OK, BatteryRules.floorChange(profile, start, 16, confirmed = true).result)
            assertEquals(FloorResult.NEEDS_CONFIRMATION, BatteryRules.floorChange(profile, start, 16, false).result)
            assertEquals(FloorResult.REFUSED, BatteryRules.floorChange(profile, start, 15, confirmed = true).result)
            assertEquals(FloorResult.REFUSED, BatteryRules.floorChange(profile, start, 0, confirmed = true).result)
            assertEquals(FloorResult.OK, BatteryRules.floorChange(profile, 16, start, confirmed = false).result)
            assertEquals(16, BatteryRules.floorChange(profile, start, start, false).minPct)
        }
    }

    @Test
    fun everyTakeoffBatteryCase() {
        val cases = doc["takeoff_battery"].list()
        assertTrue("no cases", cases.size >= 6)
        val failures = mutableListOf<String>()
        for (c in cases) {
            val case = c.obj()
            val actual = BatteryRules.takeoffProblems(
                case["battery_pct"].num()?.toInt(),
                case["floor_pct"].num()!!.toInt(),
                case["min_takeoff_pct"].num()!!.toInt(),
            )
            if (actual != case["problems"].list()) failures += "${case["id"]}: expected ${case["problems"]}, actual $actual"
        }
        assertEquals(failures.joinToString("\n"), 0, failures.size)
    }

    @Test
    fun ardupilotSysidRangeAndOrder() {
        val reads = mutableListOf<String>()
        val params = mapOf(
            "FS_GCS_ENABLE" to 1.0, "FS_GCS_TIMEOUT" to 5.0, "FS_OPTIONS" to 16.0, "MAV_GCS_SYSID" to 255.0,
            "MAV_GCS_SYSID_HI" to 0.0,
        )
        val problems = GcsFailsafe.problems(Autopilots.ARDUPILOT) { reads += it; params[it] }
        assertEquals(emptyList<CheckProblem>(), problems)
        // MAV_GCS_SYSID 255 is accepted on its own, so MAV_GCS_SYSID_HI is never read.
        assertEquals(listOf("FS_GCS_ENABLE", "FS_GCS_TIMEOUT", "FS_OPTIONS", "SYSID_MYGCS", "MAV_GCS_SYSID"), reads)
    }

    @Test
    fun nonFiniteAndFractionalValuesFailClosed() {
        val params = mapOf("NAV_DLL_ACT" to 2.0, "COM_DL_LOSS_T" to Double.NaN, "COM_DLL_EXCEPT" to 4.5)
        val problems = GcsFailsafe.problems(Autopilots.PX4) { params[it] }
        assertEquals(
            listOf(
                CheckProblem(ProblemCodes.UNREADABLE, "COM_DL_LOSS_T", null),
                CheckProblem(ProblemCodes.GCS_CONTINUES_MISSION, "COM_DLL_EXCEPT", 4.5),
            ),
            problems,
        )
    }
}
