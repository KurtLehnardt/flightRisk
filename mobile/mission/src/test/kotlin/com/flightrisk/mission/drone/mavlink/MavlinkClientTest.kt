package com.flightrisk.mission.drone.mavlink

import com.flightrisk.mission.diag.Diag
import com.flightrisk.mission.diag.DiagConfig
import com.flightrisk.mission.diag.DiagEvent
import com.flightrisk.mission.diag.DiagLevel
import com.flightrisk.mission.diag.InMemoryDiagPipeline
import com.flightrisk.mission.net.DroneNetwork
import com.flightrisk.mission.net.NoOpDroneNetwork
import java.net.DatagramSocket
import java.util.concurrent.CopyOnWriteArrayList
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.async
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** The client end to end over real loopback sockets against [LoopbackVehicle]. */
class MavlinkClientTest {
    private val scope = CoroutineScope(Dispatchers.IO + Job())
    private val closeables = CopyOnWriteArrayList<AutoCloseable>()

    @After
    fun tearDown() {
        Diag.uninstall()
        closeables.reversed().forEach { runCatching { it.close() } }
        scope.cancel()
    }

    private fun <T : AutoCloseable> own(c: T): T = c.also { closeables.add(it) }

    private val items = listOf(
        MissionItem.Takeoff(406894000, -1117310000, 1000),
        MissionItem.Speed(300),
        MissionItem.Waypoint(406894450, -1117310000, 1000),
        MissionItem.Waypoint(406894450, -1117306000, 1000),
        MissionItem.Return,
    )
    private val home = HomePoint(406894000, -1117310000)

    private fun <T> await(block: suspend () -> T): T = runBlocking { withTimeout(20_000) { block() } }

    private fun <T> MavOutcome<T>.ok(): T {
        assertTrue("expected ok but was $this", this is MavOutcome.Ok<*>)
        @Suppress("UNCHECKED_CAST")
        return (this as MavOutcome.Ok<T>).value
    }

    private fun vehicle(autopilot: Autopilot) = LoopbackVehicle(autopilot).also {
        if (autopilot == Autopilot.ARDUPILOT) {
            it.params["FS_GCS_ENABLE"] = 1.0 to 2
            it.params["FS_GCS_TIMEOUT"] = 5.0 to 9
        } else {
            it.params["NAV_DLL_ACT"] = 2.0 to 6
            it.params["COM_DL_LOSS_T"] = 10.0 to 6
        }
    }

    private suspend fun fullFlow(client: MavlinkClient, v: LoopbackVehicle, push: () -> Unit) {
        val info = client.connect(5000).ok()
        assertEquals(v.autopilot, info.autopilot)
        assertEquals(setOf(33, 1, 147, 24, 245, 42), client.requestStreams().ok().accepted.toSet())
        assertEquals(HomePosition(406894000, -1117310000, 1_600_000), client.requestHome().ok())
        assertEquals("4.6.3".takeIf { v.autopilot == Autopilot.ARDUPILOT } ?: "1.17.0", client.readVersion().ok().version)
        val param = if (v.autopilot == Autopilot.ARDUPILOT) "FS_GCS_ENABLE" else "NAV_DLL_ACT"
        assertEquals(if (v.autopilot == Autopilot.ARDUPILOT) 1.0 else 2.0, client.readParam(param).ok().value, 0.0)
        client.uploadMission(items, home).ok()
        assertEquals(if (v.autopilot == Autopilot.ARDUPILOT) 6 else 5, v.receivedItems.size)
        client.start().ok()
        assertTrue(v.armed)
        // Hold mode first, then arm, then MISSION_START.
        assertEquals(
            listOf(MavIds.CMD_SET_MESSAGE_INTERVAL, MavIds.CMD_SET_MESSAGE_INTERVAL, MavIds.CMD_SET_MESSAGE_INTERVAL, MavIds.CMD_SET_MESSAGE_INTERVAL, MavIds.CMD_SET_MESSAGE_INTERVAL, MavIds.CMD_SET_MESSAGE_INTERVAL, MavIds.CMD_REQUEST_MESSAGE, MavIds.CMD_REQUEST_MESSAGE, MavIds.CMD_DO_SET_MODE, MavIds.CMD_COMPONENT_ARM_DISARM, MavIds.CMD_MISSION_START),
            v.receivedCommands.toList().take(11),
        )
        push()
        delay(200)
        var snap = client.snapshot()
        assertTrue(snap.linkUp)
        assertEquals(ModeRole.MISSION, snap.role)
        assertEquals(true, snap.commanded)
        assertEquals(true, snap.armed)
        assertEquals(406894000, snap.latE7)
        assertEquals(80, snap.batteryPct)
        client.hold().ok()
        push()
        delay(200)
        snap = client.snapshot()
        assertEquals(ModeRole.HOLD, snap.role)
        assertEquals(true, snap.commanded)
        client.resume().ok()
        client.returnHome().ok()
        push()
        delay(200)
        assertEquals(ModeRole.RETURN, client.snapshot().role)
        client.land().ok()
        push()
        delay(200)
        snap = client.snapshot()
        assertEquals(ModeRole.LAND, snap.role)
        assertEquals(true, snap.commanded)
    }

    @Test
    fun flowOverUdpAgainstArduCopter() {
        val v = vehicle(Autopilot.ARDUPILOT)
        val server = own(UdpLoopbackServer(v))
        val transport = own(UdpMavTransport.host("127.0.0.1", server.port, NoOpDroneNetwork))
        val client = own(MavlinkClient("d1", transport, scope))
        await { fullFlow(client, v) { server.pushTelemetry() } }
    }

    @Test
    fun flowOverUdpAgainstPx4() {
        val v = vehicle(Autopilot.PX4)
        val server = own(UdpLoopbackServer(v))
        val transport = own(UdpMavTransport.host("127.0.0.1", server.port, NoOpDroneNetwork))
        val client = own(MavlinkClient("d1", transport, scope))
        await { fullFlow(client, v) { server.pushTelemetry() } }
    }

    @Test
    fun flowOverTcp() {
        val v = vehicle(Autopilot.ARDUPILOT)
        val server = own(TcpLoopbackServer(v))
        val client = own(MavlinkClient("d1", own(TcpMavTransport("127.0.0.1", server.port)), scope))
        await { fullFlow(client, v) { server.pushTelemetry() } }
    }

    @Test
    fun listenModeStaysSilentUntilTheVehicleSpeaksThenAnswersItsSource() {
        val v = vehicle(Autopilot.PX4)
        val server = own(UdpLoopbackServer(v))
        val transport = own(UdpMavTransport.listen(0, NoOpDroneNetwork))
        assertTrue(transport.isListening)
        val client = own(MavlinkClient("d1", transport, scope))
        await {
            val connecting = scope.async { client.connect(5000) }
            delay(1500)
            assertEquals("the phone sends nothing before the vehicle speaks", 0, v.heartbeatsReceived)
            server.speakTo(transport.localPort)
            assertEquals(Autopilot.PX4, connecting.await().ok().autopilot)
            delay(300)
            assertTrue("the phone answers with its heartbeat", v.heartbeatsReceived >= 1)
        }
    }

    @Test
    fun hostModeSendsItsHeartbeatFirstAndStopsOnClose() {
        val v = vehicle(Autopilot.ARDUPILOT)
        val server = own(UdpLoopbackServer(v))
        val client = MavlinkClient("d1", own(UdpMavTransport.host("127.0.0.1", server.port, NoOpDroneNetwork)), scope)
        await { client.connect(5000).ok() }
        assertTrue(v.heartbeatsReceived >= 1)
        client.close()
        val after = v.heartbeatsReceived
        runBlocking { delay(1500) }
        assertEquals("no heartbeat after close", after, v.heartbeatsReceived)
    }

    @Test
    fun connectTimesOutWhenNobodyAnswers() {
        val v = vehicle(Autopilot.ARDUPILOT)
        val server = own(UdpLoopbackServer(v))
        val port = server.port
        server.close()
        val client = own(MavlinkClient("d1", own(UdpMavTransport.host("127.0.0.1", port, NoOpDroneNetwork)), scope))
        assertEquals(MavOutcome.Timeout, await { client.connect(500) })
    }

    @Test
    fun operationsBeforeConnectAreRefused() {
        val v = vehicle(Autopilot.ARDUPILOT)
        val server = own(UdpLoopbackServer(v))
        val client = own(MavlinkClient("d1", own(UdpMavTransport.host("127.0.0.1", server.port, NoOpDroneNetwork)), scope))
        for (result in await { listOf(client.land(), client.returnHome(), client.start(), client.hold(), client.resume()) }) {
            assertEquals(MavOutcome.Refused("not_connected"), result)
        }
        assertEquals(0, v.receivedCommands.size)
    }

    @Test
    fun aRefusedArmStopsTheStartBeforeMissionStart() {
        val v = vehicle(Autopilot.ARDUPILOT)
        v.refuse[MavIds.CMD_COMPONENT_ARM_DISARM] = 4
        val server = own(UdpLoopbackServer(v))
        val client = own(MavlinkClient("d1", own(UdpMavTransport.host("127.0.0.1", server.port, NoOpDroneNetwork)), scope))
        await { client.connect(5000).ok() }
        val result = await { client.start() }
        assertEquals(MavOutcome.Refused("denied", mapOf("step" to "arm", "mav_result" to 4)), result)
        assertFalse(MavIds.CMD_MISSION_START in v.receivedCommands)
    }

    @Test
    fun parameterAliasesAndArduCopter47ParamError() {
        val v = vehicle(Autopilot.ARDUPILOT)
        v.paramErrors = true
        v.params["MAV_GCS_SYSID"] = 255.0 to 4
        val server = own(UdpLoopbackServer(v))
        val client = own(MavlinkClient("d1", own(UdpMavTransport.host("127.0.0.1", server.port, NoOpDroneNetwork)), scope))
        await { client.connect(5000).ok() }
        assertEquals(ParamReading("MAV_GCS_SYSID", 255.0, 4), await { client.readParam("SYSID_MYGCS", "MAV_GCS_SYSID") }.ok())
        assertEquals(MavOutcome.Refused("param_error", mapOf("param_error" to 1)), await { client.readParam("NOPE") })
    }

    @Test
    fun missionRefusedByTheVehicle() {
        val v = vehicle(Autopilot.PX4)
        v.missionAckResult = 4
        val server = own(UdpLoopbackServer(v))
        val client = own(MavlinkClient("d1", own(UdpMavTransport.host("127.0.0.1", server.port, NoOpDroneNetwork)), scope))
        await { client.connect(5000).ok() }
        assertEquals(MavOutcome.Refused("mission_refused", mapOf("mission_result" to 4)), await { client.uploadMission(items, home) })
    }

    @Test
    fun uploadedItemsCarryTheFramesAndTheNaNYaw() {
        val v = vehicle(Autopilot.ARDUPILOT)
        val server = own(UdpLoopbackServer(v))
        val client = own(MavlinkClient("d1", own(UdpMavTransport.host("127.0.0.1", server.port, NoOpDroneNetwork)), scope))
        await { client.connect(5000).ok() }
        await { client.uploadMission(items, home) }.ok()
        // seq, frame, command, x, y, z, param4
        val byCommand = v.receivedItems.groupBy { it[2] as Int }
        assertEquals(listOf(0), byCommand.getValue(16).first().let { listOf(it[1]) })
        assertEquals(listOf(3), byCommand.getValue(22).map { it[1] })
        assertEquals(listOf(2), byCommand.getValue(178).map { it[1] })
        assertEquals(listOf(2), byCommand.getValue(20).map { it[1] })
        assertEquals(listOf(3, 3), byCommand.getValue(16).drop(1).map { it[1] })
        assertTrue((byCommand.getValue(22).first()[6] as Float).isNaN())
        assertTrue((byCommand.getValue(16)[1][6] as Float).isNaN())
    }

    private class CountingNetwork : DroneNetwork {
        val opened = CopyOnWriteArrayList<DatagramSocket>()
        val bound = CopyOnWriteArrayList<DatagramSocket>()
        override val isAvailable: Boolean = true

        override fun bind(socket: DatagramSocket) {
            bound.add(socket)
        }

        override fun addAvailabilityListener(listener: (Boolean) -> Unit): AutoCloseable = AutoCloseable { }

        override fun openDatagramSocket(): DatagramSocket = super.openDatagramSocket().also { opened.add(it) }
    }

    @Test
    fun everySocketComesFromTheDroneNetwork() {
        val net = CountingNetwork()
        val v = vehicle(Autopilot.ARDUPILOT)
        val server = own(UdpLoopbackServer(v))
        own(UdpMavTransport.host("127.0.0.1", server.port, net))
        own(UdpMavTransport.listen(0, net))
        assertEquals(2, net.opened.size)
        assertEquals(net.opened.toList(), net.bound.toList())
    }

    @Test
    fun theDiagnosticsLogEveryCommandAndReplyByNameWithoutCoordinates() {
        val pipeline = InMemoryDiagPipeline()
        Diag.install(pipeline, DiagConfig(app = "test"), DiagLevel.DEBUG)
        val v = vehicle(Autopilot.ARDUPILOT)
        val server = own(UdpLoopbackServer(v))
        val client = own(MavlinkClient("d1", own(UdpMavTransport.host("127.0.0.1", server.port, NoOpDroneNetwork)), scope))
        await {
            client.connect(5000).ok()
            client.requestHome().ok()
            client.uploadMission(items, home).ok()
            client.readParam("FS_GCS_ENABLE").ok()
            client.start().ok()
            client.land().ok()
        }
        val records = pipeline.records
        val tx = records.filter { it.ev == DiagEvent.DRONE_TX }
        val rx = records.filter { it.ev == DiagEvent.DRONE_RX }
        assertTrue(tx.isNotEmpty() && rx.isNotEmpty())
        assertTrue(records.all { it.lvl == DiagLevel.DEBUG })
        val txNames = tx.map { it.f["cmd"] as String }
        for (name in listOf(
            "COMMAND_LONG:DO_SET_MODE", "COMMAND_LONG:COMPONENT_ARM_DISARM", "COMMAND_LONG:MISSION_START", "COMMAND_LONG:NAV_LAND",
            "COMMAND_LONG:REQUEST_MESSAGE", "PARAM_REQUEST_READ", "MISSION_COUNT", "MISSION_ITEM_INT",
        )) {
            assertTrue("$name logged: $txNames", name in txNames)
        }
        val rxNames = rx.map { it.f["msg"] as String }
        for (name in listOf("COMMAND_ACK:NAV_LAND", "COMMAND_ACK:MISSION_START", "PARAM_VALUE", "MISSION_REQUEST", "MISSION_ACK", "HOME_POSITION")) {
            assertTrue("$name logged: $rxNames", name in rxNames)
        }
        assertTrue(rx.filter { (it.f["msg"] as String).startsWith("COMMAND_ACK") }.all { it.f["result"] == "accepted" })
        for (r in tx + rx) {
            assertEquals("d1", r.f["drone"])
            assertEquals("mavlink", r.f["proto"])
            assertNotNull(r.f["seq"])
            assertEquals(setOf("drone", "proto", "seq", "cmd", "msg", "latency_ms", "result").containsAll(r.f.keys), true)
        }
        // No coordinates in any record, in any field.
        val everything = records.joinToString("\n") { it.toJson() }
        for (needle in listOf("406894", "1117310", "1117306", "40.68", "-111.7")) assertFalse("record leaks $needle", needle in everything)
        assertNull(records.firstOrNull { it.lvl != DiagLevel.DEBUG })
    }
}
