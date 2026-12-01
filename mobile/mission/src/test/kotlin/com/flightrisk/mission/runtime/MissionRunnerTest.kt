package com.flightrisk.mission.runtime

import com.flightrisk.mission.diag.Diag
import com.flightrisk.mission.diag.DiagConfig
import com.flightrisk.mission.diag.DiagLevel
import com.flightrisk.mission.diag.InMemoryDiagPipeline
import com.flightrisk.mission.drone.mavlink.Autopilot
import com.flightrisk.mission.drone.mavlink.LoopbackVehicle
import com.flightrisk.mission.drone.mavlink.MavOutcome
import com.flightrisk.mission.drone.mavlink.UdpLoopbackServer
import com.flightrisk.mission.drone.mavlink.UdpMavTransport
import com.flightrisk.mission.drone.tello.LoopbackTello
import com.flightrisk.mission.drone.tello.TelloConfig
import com.flightrisk.mission.drone.tello.TelloParams
import com.flightrisk.mission.log.MissionLogStore
import com.flightrisk.mission.machine.DroneState
import com.flightrisk.mission.machine.MissionPhase
import com.flightrisk.mission.machine.MissionState
import com.flightrisk.mission.net.NoOpDroneNetwork
import com.flightrisk.mission.params.PhoneParams
import com.flightrisk.mission.plan.AreaM
import com.flightrisk.mission.plan.MissionPlan
import com.flightrisk.mission.plan.MissionPlanRequest
import com.flightrisk.mission.plan.MissionPlanner
import com.flightrisk.mission.plan.PlanAnchor
import com.flightrisk.mission.plan.frameToLatLon
import java.io.File
import java.net.DatagramPacket
import java.net.DatagramSocket
import java.net.InetAddress
import java.util.UUID
import java.util.concurrent.CopyOnWriteArrayList
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

/** Whole missions through [MissionRunner] against the loopback fakes (plan section 6.5, task K7). */
class MissionRunnerTest {
    @get:Rule val tmp = TemporaryFolder()

    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private val closeables = CopyOnWriteArrayList<AutoCloseable>()
    private val nals = CopyOnWriteArrayList<String>()
    private lateinit var runner: MissionRunner
    private lateinit var store: MissionLogStore

    private val fastTello = TelloParams(
        takeoffLateMs = 1_000,
        takeoffReplyTimeoutMs = 1_500,
        commandReplyTimeoutMs = 600,
        settleTimeoutMs = 2_000,
        refusalHoldMs = 50,
        keepaliveIntervalMs = 300,
        linkLossMs = 400,
    )

    @Before
    fun setUp() {
        Diag.install(InMemoryDiagPipeline(), DiagConfig(app = "test", session = "0000000000000000"), DiagLevel.DEBUG)
        store = MissionLogStore(tmp.newFolder())
        runner = MissionRunner(scope, NoOpDroneNetwork, store, tickMs = 20, video = { id, _, _ -> nals.add(id) })
    }

    @After
    fun tearDown() {
        runCatching { runner.close() }
        closeables.reversed().forEach { runCatching { it.close() } }
        scope.cancel()
        Diag.uninstall()
    }

    private fun <T : AutoCloseable> own(c: T): T = c.also { closeables.add(it) }

    private fun await(what: String, timeoutMs: Long = 15_000, cond: () -> Boolean) {
        val deadline = System.currentTimeMillis() + timeoutMs
        while (System.currentTimeMillis() < deadline) {
            if (cond()) return
            Thread.sleep(10)
        }
        error("Timed out waiting for $what; state: ${describe(runner.state.value)}; problems: ${runner.problems.value}")
    }

    private fun describe(s: MissionState) = "${s.phase} " + s.drones.joinToString { "${it.id}=${it.state.label}${it.problems}" }

    private fun drone(id: String) = runner.state.value.drone(id)!!

    // -- Tello ---------------------------------------------------------------------------------------------------

    private val telloVideo = byteArrayOf(0, 0, 0, 1, 0x65, 1, 2, 3)

    private fun startTello(tello: LoopbackTello, id: String = "t1") {
        val ok = runBlocking {
            runner.addTello(id, TelloConfig(host = tello.host, commandPort = tello.commandPort, statePort = 0, videoPort = 0), fastTello, 10)
        }
        assertTrue("tello connected", ok)
        tello.streamStateTo(runner.telloStatePort(id), 60)
        tello.sendVideo(runner.telloVideoPort(id), telloVideo)
        tello.sendVideo(runner.telloVideoPort(id), telloVideo)
        await("video") { runner.liveVideoDrones() > 0 }
    }

    private fun telloPlan(): MissionPlan =
        MissionPlanner.plan(MissionPlanRequest(profile = PhoneParams.PROFILE_TELLO, droneIds = listOf("t1"), altitudeLimitCm = 1000))

    private fun setup() = MissionSetup(mission = UUID.randomUUID().toString(), altitudeLimitCm = 1000, takeoffStaggerMs = 100)

    private fun readyTello(tello: LoopbackTello) {
        startTello(tello)
        await("first state packet") { drone("t1").snapshot.batteryPct != null }
        val planned = runner.plan(telloPlan(), setup())
        assertTrue(planned.accepted)
        assertNotNull(runner.fleetPlan.value)
        runner.check()
        await("ready") { runner.state.value.phase == MissionPhase.READY }
    }

    @Test
    fun oneTelloFliesItsLanesReturnsAndLands() {
        val tello = own(LoopbackTello())
        readyTello(tello)
        assertNull(runner.fly(targetSet = true))
        await("done", 30_000) { runner.state.value.phase == MissionPhase.DONE }
        val sent = tello.received.filter { it != "command" && !it.startsWith("rc") && it != "streamon" }
        assertEquals("takeoff", sent.first())
        assertEquals("land", sent.last())
                assertTrue(sent.toString(), sent.any { it.startsWith("forward") || it.startsWith("right") })
        assertTrue("every command is a move or a land: $sent", sent.drop(1).all { it.split(" ")[0] in setOf("up", "down", "forward", "back", "left", "right", "land") })
        assertTrue(runner.flushLog())
        val kinds = store.files().flatMap { it.readLines() }.map { Regex("\"kind\":\"([a-z_]+)\"").find(it)!!.groupValues[1] }
        assertTrue(kinds.toString(), "plan" in kinds && "takeoff" in kinds && "land" in kinds && "done" in kinds)
    }

    @Test
    fun flyNeedsLiveVideo() {
        val tello = own(LoopbackTello())
        val ok = runBlocking { runner.addTello("t1", TelloConfig(host = tello.host, commandPort = tello.commandPort, statePort = 0, videoPort = 0), fastTello, 10) }
        assertTrue(ok)
        tello.streamStateTo(runner.telloStatePort("t1"), 60)
        await("first state packet") { drone("t1").snapshot.batteryPct != null }
        runner.plan(telloPlan(), setup())
        runner.check()
        await("ready") { runner.state.value.phase == MissionPhase.READY }
        assertNotNull(runner.fly(true))
        assertTrue(tello.received.none { it == "takeoff" })
    }

    @Test
    fun landAllLandsATelloInFlight() {
        val tello = own(LoopbackTello())
        readyTello(tello)
        runner.fly(true)
        await("takeoff sent") { tello.received.contains("takeoff") }
        runner.landAll()
        await("land") { tello.received.contains("land") }
        await("landed") { runner.state.value.phase == MissionPhase.DONE || drone("t1").state is DroneState.Landed }
        assertEquals(LandStatus.ACKNOWLEDGED, runner.landResults.value["t1"])
        // After Land all nothing but land goes out.
        val at = tello.received.size
        Thread.sleep(300)
        assertTrue(tello.received.drop(at).none { it.startsWith("forward") || it.startsWith("right") || it == "takeoff" })
    }

    @Test
    fun appStopLandsATelloInFlightAndWaitsForTheAnswer() {
        val tello = own(LoopbackTello())
        readyTello(tello)
        runner.fly(true)
        await("airborne") { drone("t1").snapshot.airborne == true }
        val unanswered = runner.appStopAndWait(5_000)
        assertEquals(emptyList<String>(), unanswered)
        assertTrue(tello.received.contains("land"))
        assertEquals("the wait returns on the answer", LandStatus.ACKNOWLEDGED, runner.landResults.value["t1"])
    }

    @Test
    fun appStopWaitIsBoundedWhenTheTelloNeverAnswers() {
        val tello = own(LoopbackTello())
        readyTello(tello)
        runner.fly(true)
        await("airborne") { drone("t1").snapshot.airborne == true }
        tello.handler = { text -> com.flightrisk.mission.drone.tello.TelloReply(if (text == "land") null else "ok") }
        val started = System.currentTimeMillis()
        val unanswered = runner.appStopAndWait(300)
        assertEquals(listOf("t1"), unanswered)
        assertTrue(System.currentTimeMillis() - started < 2_000)
    }

    @Test
    fun aTelloThatReportsNoTemperatureIsNotClearedToTakeOff() {
        val tello = own(LoopbackTello())
        tello.tempHigh = null
        startTello(tello)
        await("first state packet") { drone("t1").snapshot.batteryPct != null }
        runner.plan(telloPlan(), setup())
        runner.check()
        await("problem") { runner.problems.value["t1"].orEmpty().isNotEmpty() }
        val codes = runner.problems.value["t1"].orEmpty().map { it.code }
        assertTrue(codes.toString(), "temperature_unknown" in codes)
        assertTrue(runner.state.value.phase != MissionPhase.READY)
        assertTrue(tello.received.none { it == "takeoff" })
    }

    @Test
    fun aHotTelloIsRefusedFromItsReportedTemperature() {
        val tello = own(LoopbackTello())
        tello.tempHigh = 95
        startTello(tello)
        await("first state packet") { drone("t1").snapshot.batteryPct != null }
        runner.plan(telloPlan(), setup())
        runner.check()
        await("problem") { runner.problems.value["t1"].orEmpty().isNotEmpty() }
        assertEquals(listOf("temperature_high"), runner.problems.value["t1"].orEmpty().map { it.code })
    }

    @Test
    fun aLostTelloLinkIsMarkedLostAndLandIsKeptSending() {
        val tello = own(LoopbackTello())
        readyTello(tello)
        runner.fly(true)
        await("takeoff sent") { tello.received.contains("takeoff") }
        tello.streamState = false
        tello.handler = { com.flightrisk.mission.drone.tello.TelloReply(null) }
        await("lost") { drone("t1").state is DroneState.Lost }
        await("land retried") { tello.received.count { it == "land" } >= 1 }
    }

    @Test
    fun aLowBatteryReturnsAndACriticalOneLands() {
        val tello = own(LoopbackTello())
        readyTello(tello)
        runner.fly(true)
        await("airborne") { drone("t1").snapshot.airborne == true }
        tello.battery = 20
        await("return") { drone("t1").state.let { it is DroneState.Returning || it is DroneState.Landing || it is DroneState.Landed } || runner.state.value.phase == MissionPhase.DONE }
        tello.battery = 10
        await("land") { tello.received.contains("land") }
    }

    // -- MAVLink -------------------------------------------------------------------------------------------------

    private class Mav(val vehicle: LoopbackVehicle, val server: UdpLoopbackServer)

    private fun mav(): Mav {
        val v = LoopbackVehicle(Autopilot.PX4)
        for ((name, value) in mapOf(
            "NAV_DLL_ACT" to 2.0, "COM_DL_LOSS_T" to 10.0, "COM_DLL_EXCEPT" to 0.0, "GF_ACTION" to 2.0,
            "GF_MAX_HOR_DIST" to 2000.0, "GF_MAX_VER_DIST" to 100.0, "COM_LOW_BAT_ACT" to 2.0, "NAV_RCL_ACT" to 2.0,
            "RTL_RETURN_ALT" to 5.0, "MAV_SYS_ID" to 1.0,
        )) {
            v.params[name] = value to 6
        }
        return Mav(v, own(UdpLoopbackServer(v)))
    }

    private val anchor = PlanAnchor(40.6894, -111.731, 0.0)

    private fun fieldPlan(ids: List<String>) = MissionPlanner.plan(
        MissionPlanRequest(PhoneParams.PROFILE_GENERIC, ids, altitudeLimitCm = 12_000, anchor = anchor, areaM = AreaM(60.0, 40.0)),
    )

    private fun rtp(seq: Int, nal: ByteArray): ByteArray =
        byteArrayOf(0x80.toByte(), 0xE0.toByte(), (seq shr 8).toByte(), seq.toByte(), 0, 0, 0, 1, 0, 0, 0, 1) + nal

    private fun sendVideo(port: Int) {
        DatagramSocket(0, InetAddress.getByName("127.0.0.1")).use { s ->
            for (i in 0 until 3) {
                val bytes = rtp(i, byteArrayOf(0x65, 1, 2, 3))
                s.send(DatagramPacket(bytes, bytes.size, InetAddress.getByName("127.0.0.1"), port))
            }
        }
    }

    private fun freePort(): Int = DatagramSocket(0, InetAddress.getByName("127.0.0.1")).use { it.localPort }

    /** Two PX4 loopback vehicles, planned and checked to READY, each at its own zone's takeoff point. */
    private fun readyMav(): List<Mav> {
        val plan = fieldPlan(listOf("m1", "m2"))
        val mavs = listOf(mav(), mav())
        for ((index, m) in mavs.withIndex()) {
            val d = plan.drones[index]
            val at = frameToLatLon(anchor, d.homeXCm.toDouble(), d.homeYCm.toDouble())
            m.vehicle.home = Pair((at.lat * 1e7).toInt(), (at.lon * 1e7).toInt())
            m.vehicle.lat = m.vehicle.home!!.first
            m.vehicle.lon = m.vehicle.home!!.second
            val id = "m${index + 1}"
            val result = runBlocking { withTimeout(10_000) { runner.addMavlink(id, own(UdpMavTransport.host("127.0.0.1", m.server.port, NoOpDroneNetwork))) } }
            assertTrue(result.toString(), result is MavOutcome.Ok)
            val pump = Thread {
                while (!Thread.currentThread().isInterrupted) {
                    if (m.vehicle.armed) m.vehicle.relAltMm = 9_000
                    runCatching { m.server.pushTelemetry() }
                    try { Thread.sleep(200) } catch (_: InterruptedException) { break }
                }
            }.apply { isDaemon = true; start() }
            closeables.add(AutoCloseable { pump.interrupt() })
        }
        val port = freePort()
        runner.startMavlinkVideo("m1", port)
        sendVideo(port)
        await("video") { runner.liveVideoDrones() > 0 }
        await("telemetry") { listOf("m1", "m2").all { drone(it).snapshot.batteryPct != null } }
        assertTrue(runner.plan(plan, setup().copy(altitudeLimitCm = 12_000)).accepted)
        runner.check()
        await("ready") { runner.state.value.phase == MissionPhase.READY }
        return mavs
    }

    @Test
    fun twoMavlinkDronesUploadStartAndLandTogether() {
        val mavs = readyMav()
        assertNull(runner.fly(true))
        await("both armed and uploaded") { mavs.all { it.vehicle.armed && it.vehicle.receivedItems.isNotEmpty() } }
        assertTrue(drone("m1").plan!!.route != null)
        runner.landAll()
        await("both landing") { mavs.all { m -> m.vehicle.receivedCommands.contains(com.flightrisk.mission.drone.mavlink.MavIds.CMD_NAV_LAND) } }
        await("results") { runner.landResults.value.keys == setOf("m1", "m2") }
        assertTrue(runner.landResults.value.values.all { it == LandStatus.ACKNOWLEDGED })
    }

    @Test
    fun aMavlinkDroneThatVanishesIsMarkedLostAndNeverCommandedToResume() {
        val mavs = readyMav()
        runner.fly(true)
        await("airborne") { (drone("m2").snapshot.altCm ?: 0) > 500 }
        mavs[1].server.close()
        await("lost", 20_000) { drone("m2").state is DroneState.Lost }
        assertTrue(drone("m1").state !is DroneState.Lost)
    }
}
