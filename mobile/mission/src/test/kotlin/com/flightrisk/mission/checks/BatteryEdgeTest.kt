package com.flightrisk.mission.checks

import org.junit.Assert.assertEquals
import org.junit.Test

/** Edge values of the battery rules: each boundary and the value on either side of it. */
class BatteryEdgeTest {
    private val profiles = listOf("tello", "generic_multirotor")

    @Test
    fun floorLowestBoundaryOnEveryProfile() {
        for (p in profiles) {
            val start = BatteryRules.defaultFloorPct(p)
            val hi = BatteryRules.highestFloorPct(p)
            assertEquals(FloorResult.REFUSED, BatteryRules.floorChange(p, start, 14, true).result)
            assertEquals(FloorResult.REFUSED, BatteryRules.floorChange(p, start, 15, true).result)
            assertEquals(FloorResult.OK, BatteryRules.floorChange(p, start, 16, true).result)
            assertEquals(FloorResult.NEEDS_CONFIRMATION, BatteryRules.floorChange(p, start, 17, false).result)
            assertEquals(FloorResult.OK, BatteryRules.floorChange(p, start, 17, true).result)
            assertEquals(FloorResult.NEEDS_CONFIRMATION, BatteryRules.floorChange(p, start, start - 1, false).result)
            assertEquals(FloorResult.OK, BatteryRules.floorChange(p, start, start, false).result)
            assertEquals(FloorResult.OK, BatteryRules.floorChange(p, start, start + 1, false).result)
            assertEquals(FloorResult.OK, BatteryRules.floorChange(p, start, hi, false).result)
            assertEquals(FloorResult.REFUSED, BatteryRules.floorChange(p, start, hi + 1, true).result)
            assertEquals(FloorResult.REFUSED, BatteryRules.floorChange(p, start, -1, true).result)
        }
    }

    @Test
    fun lowestFloorFollowsCritical() {
        assertEquals(16, BatteryRules.lowestFloorPct(15))
        assertEquals(FloorResult.REFUSED, BatteryRules.floorChange(30, 20, true, 20, 90).result)
        assertEquals(FloorResult.OK, BatteryRules.floorChange(30, 21, true, 20, 90).result)
    }

    @Test
    fun takeoffBoundaries() {
        // Minimum takeoff 30, floor 25: 29 is below, 30 is enough.
        assertEquals(listOf("battery_below_takeoff"), BatteryRules.takeoffProblems(29, 25, 30))
        assertEquals(emptyList<String>(), BatteryRules.takeoffProblems(30, 25, 30))
        assertEquals(emptyList<String>(), BatteryRules.takeoffProblems(100, 25, 30))
        // Floor 30: 30 is not above it, 31 is.
        assertEquals(listOf("battery_not_above_floor"), BatteryRules.takeoffProblems(30, 30, 30))
        assertEquals(emptyList<String>(), BatteryRules.takeoffProblems(31, 30, 30))
        // Floor above the minimum: 40 is not above a 40 floor.
        assertEquals(listOf("battery_not_above_floor"), BatteryRules.takeoffProblems(40, 40, 30))
        assertEquals(emptyList<String>(), BatteryRules.takeoffProblems(41, 40, 30))
        // Both, and the unknown reading.
        assertEquals(listOf("battery_below_takeoff", "battery_not_above_floor"), BatteryRules.takeoffProblems(0, 25, 30))
        assertEquals(listOf("battery_unknown"), BatteryRules.takeoffProblems(null, 25, 30))
    }
}
