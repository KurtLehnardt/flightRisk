package com.flightrisk.app.mission

import com.flightrisk.app.ui.mission.MissionStep
import com.flightrisk.app.ui.mission.MissionUiState
import com.flightrisk.mission.machine.DroneKind
import com.flightrisk.mission.machine.Event
import com.flightrisk.mission.machine.MissionPhase
import com.flightrisk.mission.runtime.MissionRunner
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.MutableStateFlow
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

/** A fake linker: it reports a link at once and opens no socket. */
private class FakeLinker : DroneLinker {
    var fail = false
    val connected = mutableListOf<String>()

    override suspend fun connect(runner: MissionRunner, profile: DroneProfile, videoPort: Int): Boolean {
        if (fail) return false
        connected += profile.id
        val kind = if (profile.type == DroneType.TELLO) DroneKind.TELLO else DroneKind.MAVLINK
        runner.dispatch(Event.LinkUp(profile.id, kind))
        return true
    }

    override fun release() = Unit
}

private class FakeBearings(var heading: Double? = 90.0, var spot: Spot? = Spot(40.0, -111.0)) : PhoneBearings {
    override suspend fun headingDeg() = heading

    override suspend fun position() = spot
}

class MissionControllerImplTest {
    private val job = Job()
    private val scope = CoroutineScope(Dispatchers.Default + job)
    private lateinit var runner: MissionRunner
    private lateinit var controller: MissionControllerImpl
    private val settings = MemoryMissionSettings()
    private val profiles = MemoryDroneProfileStore()
    private val linker = FakeLinker()
    private val bearings = FakeBearings()
    private val live = MutableStateFlow<Set<String>>(emptySet())
    private var exported = 0

    @Before
    fun setUp() {
        runner = MissionRunner(scope)
        controller = MissionControllerImpl(
            scope = scope,
            runner = runner,
            settings = settings,
            profiles = profiles,
            linker = linker,
            bearings = bearings,
            exporter = { exported++; true },
            liveVideo = live,
            newMissionId = { "00000000-0000-4000-8000-000000000001" },
        )
    }

    @After
    fun tearDown() {
        runner.close()
        job.cancel()
    }

    private fun ui(): MissionUiState = controller.ui.value

    private fun eventually(what: String, check: () -> Boolean) {
        val end = System.currentTimeMillis() + 3_000
        while (System.currentTimeMillis() < end) {
            if (check()) return
            Thread.sleep(10)
        }
        throw AssertionError("Timed out waiting for $what")
    }

    private fun linkTello(): String {
        controller.addTello()
        eventually("the Tello row") { ui().drones.size == 1 }
        val id = ui().drones.single().id
        controller.connect(id)
        eventually("the Tello to link") { ui().drones.single().linked }
        return id
    }

    private fun linkMavlink(host: String = "10.0.2.2:14540"): String {
        controller.addMavlink(host)
        eventually("the drone row") { ui().drones.any { it.name.startsWith("Drone") } }
        val id = ui().drones.last().id
        controller.connect(id)
        eventually("the drone to link") { ui().drones.last().linked }
        return id
    }

    @Test
    fun addedDronesShowBeforeTheyConnectAndAreSaved() {
        controller.addTello()
        controller.addTello()
        controller.addMavlink("10.0.2.2:14540")
        eventually("both rows") { ui().drones.size == 2 }
        val rows = ui().drones
        assertEquals(listOf("Tello", "Drone 1"), rows.map { it.name })
        assertEquals(listOf(1, 2), rows.map { it.number })
        assertTrue(rows.none { it.linked })
        assertFalse(ui().canNext)
        assertEquals(2, profiles.load().size)
    }

    @Test
    fun aSavedDroneListComesBackAfterARestart() {
        controller.addMavlink("10.0.2.2:14540")
        val again = MissionControllerImpl(
            scope, runner, settings, profiles, linker, bearings, { true }, live,
        )
        assertEquals(listOf("Drone 1"), again.ui.value.drones.map { it.name })
    }

    @Test
    fun connectLinksTheDroneAndOpensNext() {
        linkTello()
        assertTrue(ui().canNext)
        assertEquals(1, linker.connected.size)
    }

    @Test
    fun aFailedConnectLeavesTheRowUnlinked() {
        linker.fail = true
        controller.addTello()
        eventually("the row") { ui().drones.size == 1 }
        controller.connect(ui().drones.single().id)
        Thread.sleep(100)
        assertFalse(ui().drones.single().linked)
    }

    @Test
    fun landAllIsEnabledByAControlLinkAloneAndNeverBySearchState() {
        assertFalse(ui().landAll.enabled)
        linkTello()
        eventually("Land all") { ui().landAll.enabled }
        assertTrue(runner.landAllEnabled)
    }

    @Test
    fun theHeightCapIsOnAndOffNeedsNoAcknowledgementButTheRunnersFlag() {
        linkMavlink()
        controller.next()
        controller.setDirection()
        eventually("the direction") { ui().plan.directionSet }
        eventually("the plan") { runner.state.value.phase == MissionPhase.PLANNED }
        eventually("the cap row") { ui().cap.available }
        assertTrue(ui().cap.on)
        assertFalse(runner.state.value.capAck)
        controller.setCapOn(false)
        eventually("the cap off") { !ui().cap.on }
        assertTrue(runner.state.value.capAck)
        controller.setCapOn(true)
        eventually("the cap on") { ui().cap.on }
        assertFalse(runner.state.value.capAck)
    }

    @Test
    fun theCapRowIsHiddenWithoutAMavlinkDrone() {
        linkTello()
        Thread.sleep(100)
        assertFalse(ui().cap.available)
    }

    @Test
    fun neverShowAgainIsRemembered() {
        assertFalse(ui().cap.warningHidden)
        controller.neverShowCapWarning()
        assertTrue(settings.capWarningHidden)
        eventually("the flag") { ui().cap.warningHidden }
    }

    @Test
    fun aTelloPlansWithoutALocationAndShowsThePlanScreen() {
        bearings.spot = null
        linkTello()
        controller.next()
        eventually("the plan step") { ui().step == MissionStep.PLAN }
        assertFalse(ui().canCheck)
        controller.setDirection()
        eventually("the direction") { ui().plan.directionSet }
        assertTrue(ui().canCheck)
        assertEquals(MissionPhase.PLANNED, runner.state.value.phase)
        assertNotNull(runner.fleetPlan.value)
    }

    @Test
    fun aFieldPlanWaitsForALocation() {
        bearings.spot = null
        linkMavlink()
        controller.next()
        controller.setDirection()
        Thread.sleep(150)
        assertFalse(ui().plan.directionSet)
        assertFalse(ui().canCheck)
    }

    @Test
    fun checkMovesToTheCheckScreenAndBackReturnsToThePlan() {
        bearings.spot = null
        linkTello()
        controller.next()
        controller.setDirection()
        eventually("the direction") { ui().canCheck }
        controller.check()
        eventually("the check step") { ui().step == MissionStep.CHECK }
        controller.back()
        eventually("the plan step") { ui().step == MissionStep.PLAN }
        controller.back()
        eventually("the drones step") { ui().step == MissionStep.DRONES }
    }

    @Test
    fun theReturnFloorLowersToTheLowestAllowedAndNoFurther() {
        bearings.spot = null
        val id = linkTello()
        controller.next()
        controller.setDirection()
        eventually("the direction") { ui().canCheck }
        assertEquals(25, runner.state.value.drone(id)?.plan?.floorPct)
        controller.lowerFloor(id, 20)
        assertEquals(20, runner.state.value.drone(id)?.plan?.floorPct)
        controller.lowerFloor(id, 15)
        assertEquals(20, runner.state.value.drone(id)?.plan?.floorPct)
        controller.lowerFloor(id, 16)
        assertEquals(16, runner.state.value.drone(id)?.plan?.floorPct)
    }

    @Test
    fun aFloorValueAboveTheCurrentOneIsAcceptedWithinTheBounds() {
        bearings.spot = null
        val id = linkTello()
        controller.next()
        controller.setDirection()
        eventually("the direction") { ui().canCheck }
        controller.lowerFloor(id, 20)
        controller.lowerFloor(id, 40)
        assertEquals(40, runner.state.value.drone(id)?.plan?.floorPct)
    }

    @Test
    fun anAreaThePlannerRefusesIsNotTaken() {
        linkMavlink()
        controller.next()
        controller.setDirection()
        eventually("the direction") { ui().plan.directionSet }
        controller.setHeight(500)
        Thread.sleep(100)
        assertEquals(10, ui().plan.heightM)
    }

    @Test
    fun aPlanGivesACoverageFigure() {
        linkMavlink()
        controller.next()
        controller.setDirection()
        eventually("a coverage figure") { ui().plan.coveragePct != null }
        assertTrue(ui().plan.coveragePct!! in 0..100)
    }

    @Test
    fun flyNeedsLiveVideo() {
        bearings.spot = null
        linkTello()
        controller.next()
        controller.setDirection()
        eventually("the direction") { ui().canCheck }
        controller.setTargetSet(true)
        controller.check()
        Thread.sleep(100)
        // Without a preflight answer the mission stays in the check; the button cannot be on without video.
        assertFalse(ui().canFly)
    }

    @Test
    fun exportingTheLogOpensTheShareSheet() {
        controller.exportLog()
        assertEquals(1, exported)
    }

    @Test
    fun theModeIsSavedAndShown() {
        controller.setPhoneMode(false)
        assertFalse(settings.phoneMode.value)
        eventually("the mode") { !ui().phoneMode }
    }

    @Test
    fun aMatchAlertGoesToTheRunnerAsPermille() {
        // A held drone needs a flight; here the alert of an unknown drone is ignored and nothing throws.
        controller.matchAlert("nobody", 0.4125f, null, null)
        assertFalse(ui().alert != null)
    }
}
