package com.flightrisk.mission.drone.tello

import com.flightrisk.mission.LoopbackGuard
import com.flightrisk.mission.diag.Diag
import com.flightrisk.mission.diag.DiagConfig
import com.flightrisk.mission.diag.DiagEvent
import com.flightrisk.mission.diag.DiagLevel
import com.flightrisk.mission.diag.InMemoryDiagPipeline
import com.flightrisk.mission.machine.DroneCommand
import com.flightrisk.mission.machine.DroneKind
import com.flightrisk.mission.machine.Event
import com.flightrisk.mission.machine.LandCause
import com.flightrisk.mission.machine.Outcome
import com.flightrisk.mission.machine.ResultCommand
import com.flightrisk.mission.machine.ReturnCause
import com.flightrisk.mission.net.DroneNetwork
import com.flightrisk.mission.net.NoOpDroneNetwork
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.runBlocking
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import java.net.DatagramSocket
import java.util.concurrent.ConcurrentLinkedQueue
import java.util.concurrent.CopyOnWriteArrayList

class TelloAdapterTest {
    private val tello = LoopbackTello()
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private val events = ConcurrentLinkedQueue<Event>()
    private val pipeline = InMemoryDiagPipeline()
    private val opened = CopyOnWriteArrayList<DatagramSocket>()
    private val network = object : DroneNetwork by NoOpDroneNetwork {
        override fun openDatagramSocket(): DatagramSocket = NoOpDroneNetwork.openDatagramSocket().also { opened.add(it) }
    }

    private val fast = TelloParams(
        takeoffLateMs = 1_000,
        takeoffReplyTimeoutMs = 1_500,
        commandReplyTimeoutMs = 600,
        settleTimeoutMs = 2_000,
        refusalHoldMs = 50,
        keepaliveIntervalMs = 300,
        linkLossMs = 400,
    )

    private lateinit var sut: TelloAdapter

    @Before
    fun setUp() {
        Diag.install(pipeline, DiagConfig(app = "test", session = "0000000000000000"), DiagLevel.DEBUG)
    }

    @After
    fun tearDown() {
        if (this::sut.isInitialized) sut.close()
        scope.cancel()
        tello.close()
        Diag.uninstall()
    }

    private fun adapter(params: TelloParams = fast): TelloAdapter {
        LoopbackGuard.require(tello.host)
        sut = TelloAdapter(
            id = "t1",
            config = TelloConfig(host = tello.host, commandPort = tello.commandPort, statePort = 0, videoPort = 0),
            scope = scope,
            emit = { events.add(it) },
            params = params,
            network = network,
            tickMs = 25,
            settlePollMs = 10,
        )
        return sut
    }

    private fun connected(params: TelloParams = fast): TelloAdapter {
        val a = adapter(params)
        assertTrue(runBlocking { a.connect() })
        tello.streamStateTo(a.localStatePort)
        return a
    }

    private fun awaitResult(cmd: ResultCommand, timeoutMs: Long = 6_000): Outcome {
        val deadline = System.currentTimeMillis() + timeoutMs
        while (System.currentTimeMillis() < deadline) {
            events.filterIsInstance<Event.CommandResult>().firstOrNull { it.cmd == cmd }?.let { return it.outcome }
            Thread.sleep(10)
        }
        error("No $cmd result in $timeoutMs ms; events: $events; received: ${tello.received}")
    }

    private fun await(what: String, timeoutMs: Long = 4_000, cond: () -> Boolean) {
        val deadline = System.currentTimeMillis() + timeoutMs
        while (System.currentTimeMillis() < deadline) {
            if (cond()) return
            Thread.sleep(10)
        }
        error("Timed out waiting for $what; received: ${tello.received}")
    }

    private fun route(vararg moves: Pair<String, Int>, ceiling: Int = 200) =
        TelloMoves(moves.map { TelloMove(it.first, it.second) }, ceilingCm = ceiling)

    @Test
    fun connectEntersSdkModeAndReportsTheLink() {
        connected()
        assertEquals("command", tello.received.first())
        await("link up") { events.any { it is Event.LinkUp && it.kind == DroneKind.TELLO } }
    }

    @Test
    fun everySocketIsOpenedThroughTheNetworkSeam() {
        connected()
        assertEquals(2, opened.size)
        sut.startVideo { }
        assertEquals(3, opened.size)
    }

    @Test
    fun takeoffSettlesThenMovesToTheSlot() {
        tello.height = 70
        tello.tof = 75
        val a = connected()
        a.submit(DroneCommand.Lanes("t1", route()))
        awaitResult(ResultCommand.LANES)
        a.submit(DroneCommand.Takeoff("t1", 100))
        assertEquals(Outcome.OK, awaitResult(ResultCommand.TAKEOFF))
        assertEquals(listOf("takeoff", "up 30"), tello.received.filter { it != "command" && !it.startsWith("rc") })
        assertTrue(events.any { it is Event.Telemetry })
    }

    @Test
    fun aLateTakeoffAcknowledgementLandsInsteadOfClimbing() {
        tello.handler = { if (it == "takeoff") TelloReply("ok", delayMs = 1_200) else TelloReply("ok") }
        val a = connected()
        a.submit(DroneCommand.Lanes("t1", route()))
        awaitResult(ResultCommand.LANES)
        a.submit(DroneCommand.Takeoff("t1", 100))
        assertEquals(Outcome.REFUSED, awaitResult(ResultCommand.TAKEOFF))
        assertTrue(tello.received.contains("land"))
        assertTrue(tello.received.none { it.startsWith("up") || it.startsWith("down") })
    }

    @Test
    fun aTransientRefusalOfTheSlotMoveIsRetriedOnce() {
        tello.height = 70
        tello.tof = 75
        var refused = false
        tello.handler = {
            if (it == "up 30" && !refused) {
                refused = true
                TelloReply("error No valid imu")
            } else {
                TelloReply("ok")
            }
        }
        val a = connected()
        a.submit(DroneCommand.Lanes("t1", route()))
        awaitResult(ResultCommand.LANES)
        a.submit(DroneCommand.Takeoff("t1", 100))
        assertEquals(Outcome.OK, awaitResult(ResultCommand.TAKEOFF))
        assertEquals(tello.received.toString(), 2, tello.commandsStartingWith("up").size)
        assertFalse(tello.received.contains("land"))
    }

    @Test
    fun anyOtherRefusalLandsAndEndsTheOperationRefused() {
        tello.height = 70
        tello.tof = 75
        tello.handler = { if (it.startsWith("up")) TelloReply("error Motor stop") else TelloReply("ok") }
        val a = connected()
        a.submit(DroneCommand.Lanes("t1", route()))
        awaitResult(ResultCommand.LANES)
        a.submit(DroneCommand.Takeoff("t1", 100))
        assertEquals(tello.received.toString(), Outcome.REFUSED, awaitResult(ResultCommand.TAKEOFF))
        assertEquals(1, tello.commandsStartingWith("land").size)
    }

    @Test
    fun lanesAreFlownAndTheWayBackEndsWithALand() {
        val a = connected()
        a.submit(DroneCommand.Lanes("t1", route("right" to 100, "forward" to 200)))
        awaitResult(ResultCommand.LANES)
        a.submit(DroneCommand.Takeoff("t1", 80))
        assertEquals(Outcome.OK, awaitResult(ResultCommand.TAKEOFF))
        a.submit(DroneCommand.StartLanes("t1"))
        assertEquals(Outcome.OK, awaitResult(ResultCommand.START_LANES))
        a.submit(DroneCommand.ReturnHome("t1", ReturnCause.LANES_DONE))
        assertEquals(Outcome.OK, awaitResult(ResultCommand.RETURN_HOME))
        val flown = tello.received.filter { it != "command" && !it.startsWith("rc") }
        assertEquals(listOf("takeoff", "right 100", "forward 200", "left 100", "back 200", "land"), flown)
    }

    @Test
    fun holdPausesAfterTheCurrentMoveAndResumeContinues() {
        tello.handler = { if (it.startsWith("forward")) TelloReply("ok", delayMs = 150) else TelloReply("ok") }
        val a = connected()
        a.submit(DroneCommand.Lanes("t1", route("forward" to 100, "forward" to 100, "forward" to 100)))
        awaitResult(ResultCommand.LANES)
        a.submit(DroneCommand.StartLanes("t1"))
        await("first move") { tello.commandsStartingWith("forward").isNotEmpty() }
        a.submit(DroneCommand.Hold("t1"))
        Thread.sleep(600)
        assertEquals(1, tello.commandsStartingWith("forward").size)
        a.submit(DroneCommand.Resume("t1"))
        assertEquals(Outcome.OK, awaitResult(ResultCommand.START_LANES))
        assertEquals(3, tello.commandsStartingWith("forward").size)
    }

    @Test
    fun landTriesThreeTimesAndTheNextLandIsAbsorbed() {
        var lands = 0
        tello.handler = { if (it == "land") TelloReply(if (++lands < 3) "error" else "ok") else TelloReply("ok") }
        val a = connected()
        a.submit(DroneCommand.Land("t1", LandCause.OPERATOR))
        assertEquals(Outcome.OK, awaitResult(ResultCommand.LAND))
        assertEquals(3, tello.commandsStartingWith("land").size)
        events.clear()
        a.submit(DroneCommand.Land("t1", LandCause.LAND_ALL))
        assertEquals(Outcome.OK, awaitResult(ResultCommand.LAND))
        assertEquals(3, tello.commandsStartingWith("land").size)
    }

    @Test
    fun aLandPreemptsTheMovesInFlight() {
        tello.handler = { if (it.startsWith("forward")) TelloReply("ok", delayMs = 200) else TelloReply("ok") }
        val a = connected()
        a.submit(DroneCommand.Lanes("t1", route("forward" to 100, "forward" to 100, "forward" to 100)))
        awaitResult(ResultCommand.LANES)
        a.submit(DroneCommand.StartLanes("t1"))
        await("first move") { tello.commandsStartingWith("forward").isNotEmpty() }
        a.submit(DroneCommand.Land("t1", LandCause.OPERATOR))
        assertEquals(Outcome.OK, awaitResult(ResultCommand.LAND))
        Thread.sleep(300)
        assertEquals(1, tello.commandsStartingWith("forward").size)
        assertTrue(events.none { it is Event.CommandResult && it.cmd == ResultCommand.START_LANES })
    }

    @Test
    fun anIdleLinkGetsAKeepalive() {
        connected()
        await("keepalive") { tello.received.contains("rc 0 0 0 0") }
    }

    @Test
    fun silenceReportsLinkDownAndTrafficReportsItUpAgain() {
        connected()
        await("link up") { events.any { it is Event.LinkUp } }
        tello.streamState = false
        tello.handler = { TelloReply(null) }
        await("link down") { events.any { it is Event.LinkDown } }
        events.clear()
        tello.streamState = true
        await("link up again") { events.any { it is Event.LinkUp } }
    }

    @Test
    fun rawVideoBytesAreAssembledIntoNalUnits() {
        val a = connected()
        val nals = CopyOnWriteArrayList<ByteArray>()
        a.startVideo { nals.add(it) }
        val sc = byteArrayOf(0, 0, 0, 1)
        tello.sendVideo(a.localVideoPort, sc + byteArrayOf(0x67, 1, 2))
        tello.sendVideo(a.localVideoPort, sc + byteArrayOf(0x68, 3))
        tello.sendVideo(a.localVideoPort, sc + byteArrayOf(0x65, 4))
        await("two units") { nals.size >= 2 }
        assertEquals(0x67, nals[0][4].toInt())
        assertEquals(0x68, nals[1][4].toInt())
    }

    @Test
    fun everyCommandAndReplyIsLoggedByNameOnly() {
        val a = connected()
        a.submit(DroneCommand.Lanes("t1", route("right" to 123)))
        awaitResult(ResultCommand.LANES)
        a.submit(DroneCommand.Takeoff("t1", 80))
        awaitResult(ResultCommand.TAKEOFF)
        a.submit(DroneCommand.StartLanes("t1"))
        awaitResult(ResultCommand.START_LANES)
        val tx = pipeline.records.filter { it.ev == DiagEvent.DRONE_TX }
        val rx = pipeline.records.filter { it.ev == DiagEvent.DRONE_RX }
        assertTrue(tx.isNotEmpty() && rx.isNotEmpty())
        assertTrue(tx.all { it.lvl == DiagLevel.DEBUG } && rx.all { it.lvl == DiagLevel.DEBUG })
        assertEquals(setOf("command", "takeoff", "right"), tx.map { it.f["cmd"] }.toSet() - setOf("rc"))
        assertTrue(rx.all { it.f["msg"] == "ok" })
        assertTrue(pipeline.records.none { it.f.values.any { v -> v is String && Regex("\\d{3}").containsMatchIn(v) } })
    }
}
