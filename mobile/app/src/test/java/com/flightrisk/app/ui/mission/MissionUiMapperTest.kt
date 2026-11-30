package com.flightrisk.app.ui.mission

import com.flightrisk.mission.checks.CheckProblem
import com.flightrisk.mission.checks.ProblemCodes
import com.flightrisk.mission.machine.DroneKind
import com.flightrisk.mission.machine.DroneState
import com.flightrisk.mission.machine.DroneStatus
import com.flightrisk.mission.machine.MissionPhase
import com.flightrisk.mission.machine.MissionState
import com.flightrisk.mission.machine.PlanDrone
import com.flightrisk.mission.machine.Snapshot
import com.flightrisk.mission.runtime.LandStatus
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class MissionUiMapperTest {
    private fun planDrone(id: String, floor: Int = 25) = PlanDrone(
        id, DroneKind.TELLO, 300, 1000, 0, 0, 5000, 100, floor, 15, null, listOf(0), null,
    )

    private fun drone(
        id: String, state: DroneState = DroneState.Linked, linkUp: Boolean = true, control: Boolean = true,
        planned: Boolean = false, battery: Int? = 80,
    ) = DroneStatus(
        id, DroneKind.TELLO, linkUp, control, state, null, Snapshot(batteryPct = battery),
        if (planned) planDrone(id) else null, emptyList(), false, false, false, null, false, null,
    )

    private fun state(phase: MissionPhase, vararg drones: DroneStatus) =
        MissionState(phase, null, drones.toList(), false, false, null)

    private val info = mapOf(
        "a" to DroneInfo("Tello A", "tello", "tello"),
        "b" to DroneInfo("Drone B", "mav", "generic_multirotor"),
    )

    private fun build(s: MissionState, inputs: MissionInputs = MissionInputs(info = info), landed: Map<String, LandStatus> = emptyMap(), problems: Map<String, List<CheckProblem>> = emptyMap()) =
        MissionUiMapper.build(s, problems, landed, inputs)

    @Test fun stepFollowsPhase() {
        assertEquals(MissionStep.DRONES, MissionUiMapper.stepFor(MissionPhase.IDLE, MissionStep.DRONES))
        assertEquals(MissionStep.PLAN, MissionUiMapper.stepFor(MissionPhase.PLANNED, MissionStep.PLAN))
        assertEquals(MissionStep.CHECK, MissionUiMapper.stepFor(MissionPhase.READY, MissionStep.PLAN))
        assertEquals(MissionStep.FLY, MissionUiMapper.stepFor(MissionPhase.RETURNING, MissionStep.DRONES))
        assertEquals(MissionStep.FLY, MissionUiMapper.stepFor(MissionPhase.LANDING_ALL, MissionStep.DRONES))
        assertEquals(MissionStep.DONE, MissionUiMapper.stepFor(MissionPhase.DONE, MissionStep.DRONES))
    }

    @Test fun landAllFollowsControlLinkOnly() {
        assertFalse(build(state(MissionPhase.IDLE)).landAll.enabled)
        assertTrue(build(state(MissionPhase.IDLE, drone("a", linkUp = false, control = true))).landAll.enabled)
        assertTrue(build(state(MissionPhase.DONE, drone("a"))).landAll.enabled)
        assertFalse(build(state(MissionPhase.FLYING, drone("a", control = false))).landAll.enabled)
    }

    @Test fun landResultLines() {
        val ui = build(
            state(MissionPhase.LANDING_ALL, drone("a"), drone("b")),
            landed = mapOf("a" to LandStatus.ACKNOWLEDGED, "b" to LandStatus.NO_ANSWER),
        )
        assertEquals(listOf("Tello A: landing", "Drone B: no answer"), ui.landAll.resultLines)
    }

    @Test fun checkRowsShowReasonsAndFloorBounds() {
        val s = state(MissionPhase.CHECKING, drone("a", DroneState.CheckFailed, planned = true), drone("b", DroneState.Ready, planned = true))
        val ui = build(s, problems = mapOf("a" to listOf(CheckProblem(ProblemCodes.GPS_SATELLITES, value = 5.0, numbers = mapOf("need" to 8.0)))))
        assertEquals(MissionStep.CHECK, ui.step)
        assertFalse(ui.checks[0].passed)
        assertEquals(listOf("GPS 5 sats, need 8"), ui.checks[0].reasons)
        assertTrue(ui.checks[1].passed)
        assertEquals(16, ui.checks[0].minFloorPct)
        assertFalse(ui.canFly)
    }

    @Test fun flyNeedsReadyDronesAndTarget() {
        val s = state(MissionPhase.READY, drone("a", DroneState.Ready, planned = true))
        assertFalse(build(s).canFly)
        assertTrue(build(s, MissionInputs(info = info, targetSet = true)).canFly)
    }

    @Test fun holdingDroneRaisesAlert() {
        val s = state(MissionPhase.FLYING, drone("a", DroneState.Lane(1), planned = true), drone("b", DroneState.Holding, planned = true))
        val ui = build(s)
        assertEquals(AlertUi("b", 2), ui.alert)
        assertEquals("Lane 2", ui.tiles[0].stateText)
        assertNull(build(state(MissionPhase.FLYING, drone("a", DroneState.Lane(0), planned = true))).alert)
    }

    @Test fun checkNeedsDirectionAndALinkedDrone() {
        val s = state(MissionPhase.IDLE, drone("a"))
        assertFalse(build(s).canCheck)
        assertTrue(build(s, MissionInputs(info = info, directionSet = true)).canCheck)
        assertTrue(build(s).canNext)
    }
}
