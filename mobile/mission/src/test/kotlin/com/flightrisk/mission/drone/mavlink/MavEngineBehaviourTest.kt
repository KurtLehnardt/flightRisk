package com.flightrisk.mission.drone.mavlink

import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** Behaviour the transcripts do not script: command ranks, link events, address parsing and the fixture tables. */
class MavEngineBehaviourTest {
    private class Rig(val autopilot: Autopilot = Autopilot.ARDUPILOT, listen: Boolean = false) {
        val sent = ArrayList<MavFrameIn>()
        val links = ArrayList<Boolean>()
        private val parser = MavCodec.Parser(streaming = false)
        val engine = MavlinkEngine("d1", listen, { b -> sent.addAll(parser.feed(b)) }, linkListener = { links.add(it) })
        var t = 0L
        private var seq = 0

        fun vehicle(name: String, vararg fields: Pair<String, Any>) {
            val o = JsonObject(
                fields.associate { (k, v) -> k to (if (v is String) JsonPrimitive(v) else JsonPrimitive(v as Number)) },
            )
            engine.onDatagram(LayoutEncoder.encode(name, o, 1, 1, seq++ and 0xFF), t)
        }

        fun connect(customMode: Long = 3) {
            engine.connect(t)
            vehicle("HEARTBEAT", "type" to 2, "autopilot" to autopilot.id, "base_mode" to 81, "custom_mode" to customMode, "system_status" to 3, "mavlink_version" to 3)
            sent.clear()
        }

        fun ack(command: Int, result: Int = 0) = vehicle("COMMAND_ACK", "command" to command, "result" to result, "target_system" to 255, "target_component" to 190)

        fun commands(): List<Int> = sent.filter { it.msgid == 76 }.map { (it.message as com.divpundir.mavlink.definitions.common.CommandLong).command.value.toInt() }

        fun at(time: Long) {
            t = time
            engine.advance(time)
        }
    }

    @Test
    fun landCancelsAStartThatIsWaitingForItsArm() {
        val rig = Rig()
        rig.connect(customMode = 0)
        val start = rig.engine.start(rig.t)
        assertEquals(listOf(MavIds.CMD_DO_SET_MODE), rig.commands())
        rig.ack(MavIds.CMD_DO_SET_MODE)
        assertEquals(listOf(MavIds.CMD_DO_SET_MODE, MavIds.CMD_COMPONENT_ARM_DISARM), rig.commands())
        val land = rig.engine.land(rig.t)
        assertEquals(MavOutcome.Refused("superseded", mapOf("step" to "arm")), start.result)
        assertEquals(MavIds.CMD_NAV_LAND, rig.commands().last())
        // The arm ACK that comes late must not start the mission.
        rig.ack(MavIds.CMD_COMPONENT_ARM_DISARM)
        rig.ack(MavIds.CMD_NAV_LAND)
        assertEquals(MavOutcome.Ok(Unit), land.result)
        assertFalse(MavIds.CMD_MISSION_START in rig.commands())
        rig.at(10_000)
        assertFalse(MavIds.CMD_MISSION_START in rig.commands())
    }

    @Test
    fun holdCancelsALaterStepOfTheStartSequence() {
        val rig = Rig(Autopilot.PX4)
        rig.connect(customMode = 196608)
        val start = rig.engine.start(rig.t)
        rig.ack(MavIds.CMD_DO_SET_MODE)
        val hold = rig.engine.hold(rig.t)
        assertEquals(MavOutcome.Refused("superseded", mapOf("step" to "arm")), start.result)
        rig.ack(MavIds.CMD_COMPONENT_ARM_DISARM)
        rig.ack(MavIds.CMD_DO_SET_MODE)
        assertEquals(MavOutcome.Ok(Unit), hold.result)
        assertFalse(MavIds.CMD_MISSION_START in rig.commands())
    }

    @Test
    fun aLowerRankedCommandIsRefusedWhileAHigherOneIsPending() {
        val rig = Rig()
        rig.connect()
        val land = rig.engine.land(rig.t)
        val ret = rig.engine.returnHome(rig.t)
        val hold = rig.engine.hold(rig.t)
        val resume = rig.engine.resume(rig.t)
        for (op in listOf(ret, hold, resume)) assertEquals(MavOutcome.Refused("superseded"), op.result)
        assertEquals(listOf(MavIds.CMD_NAV_LAND), rig.commands())
        rig.ack(MavIds.CMD_NAV_LAND)
        assertEquals(MavOutcome.Ok(Unit), land.result)
        // Once the land has ended, commands are accepted again.
        val later = rig.engine.hold(rig.t)
        assertFalse(later.isDone)
    }

    @Test
    fun returnCancelsAQueuedResume() {
        val rig = Rig()
        rig.connect()
        val resume = rig.engine.resume(rig.t)
        val ret = rig.engine.returnHome(rig.t)
        assertEquals(MavOutcome.Refused("superseded"), resume.result)
        rig.ack(MavIds.CMD_NAV_RETURN_TO_LAUNCH)
        assertEquals(MavOutcome.Ok(Unit), ret.result)
        assertEquals(listOf(MavIds.CMD_DO_SET_MODE, MavIds.CMD_NAV_RETURN_TO_LAUNCH), rig.commands())
    }

    @Test
    fun theLinkListenerReportsLossAndRecovery() {
        val rig = Rig()
        rig.connect()
        assertEquals(listOf(true), rig.links)
        rig.at(2_999)
        assertEquals(listOf(true), rig.links)
        rig.at(3_000)
        assertEquals(listOf(true, false), rig.links)
        rig.vehicle("HEARTBEAT", "type" to 2, "autopilot" to 3, "base_mode" to 81, "custom_mode" to 3, "system_status" to 3, "mavlink_version" to 3)
        assertEquals(listOf(true, false, true), rig.links)
        assertTrue(rig.engine.snapshot(rig.t).controlLink)
    }

    @Test
    fun aVehicleThatStaysSilentNeverComesUp() {
        val rig = Rig()
        rig.engine.connect(0)
        rig.at(20_000)
        val snap = rig.engine.snapshot(20_000)
        assertFalse(snap.linkUp)
        assertFalse(snap.controlLink)
        assertNull(snap.mode)
    }

    @Test
    fun aZeroZeroPositionIsNoPosition() {
        val rig = Rig()
        rig.connect()
        rig.vehicle("GLOBAL_POSITION_INT", "lat" to 0, "lon" to 0, "relative_alt" to 0, "hdg" to 1)
        assertNull(rig.engine.snapshot(rig.t).latE7)
        rig.vehicle("GLOBAL_POSITION_INT", "lat" to 406894450, "lon" to -1117306000, "relative_alt" to 5000, "hdg" to 1)
        assertEquals(406894450, rig.engine.snapshot(rig.t).latE7)
    }

    @Test
    fun stoppedHeartbeatsStaySilent() {
        val rig = Rig()
        rig.connect()
        rig.engine.stopHeartbeats()
        rig.at(5_000)
        assertTrue(rig.sent.none { it.msgid == MavIds.MSG_HEARTBEAT })
    }

    @Test
    fun aMissionNeedsTheHomePointOnArduPilotOnly() {
        val ap = Rig(Autopilot.ARDUPILOT)
        ap.connect()
        assertEquals(MavOutcome.Refused("home_required"), ap.engine.uploadMission(listOf(MissionItem.Return), null, ap.t).result)
        val px4 = Rig(Autopilot.PX4)
        px4.connect()
        assertFalse(px4.engine.uploadMission(listOf(MissionItem.Return), null, px4.t).isDone)
    }

    @Test
    fun parameterNamesAreLimitedToSixteenCharacters() {
        val rig = Rig()
        rig.connect()
        assertEquals(MavOutcome.Refused("bad_param_name"), rig.engine.readParam(listOf("A_NAME_THAT_IS_FAR_TOO_LONG"), rig.t).result)
        assertTrue(rig.sent.isEmpty())
    }

    @Test
    fun addressesParse() {
        assertEquals(MavAddress.Host("192.168.4.1", 14550), MavAddress.parse("192.168.4.1:14550"))
        assertEquals(MavAddress.Listen(14550), MavAddress.parse("listen"))
        assertEquals(MavAddress.Listen(14540), MavAddress.parse("listen:14540"))
        assertEquals(MavAddress.Listen(14540), MavAddress.parse("udpin://0.0.0.0:14540"))
        assertEquals(MavAddress.Host("127.0.0.1", 14550), MavAddress.parse("udpout://127.0.0.1:14550"))
        assertEquals(MavAddress.TcpOut("127.0.0.1", 5760), MavAddress.parse("tcpout://127.0.0.1:5760"))
        for (bad in listOf("", "nonsense", "host:", "host:0", "host:70000", ":14550", "listen:x")) assertNull(bad, MavAddress.parse(bad))
    }

    @Test
    fun theModeTablesMatchTheFixture() {
        val t = MavFixtures.transcripts
        for ((key, autopilot) in listOf("ardupilot" to Autopilot.ARDUPILOT, "px4" to Autopilot.PX4)) {
            val rows = t.getValue("modes").jsonObject.getValue(key).jsonArray.map { it.jsonObject }
            assertEquals(key, rows.size, MavModes.table(autopilot).size)
            for (r in rows) {
                val info = MavModes.lookup(autopilot, r.getValue("custom_mode").jsonPrimitive.content.toLong())
                assertEquals(r.getValue("name").jsonPrimitive.content, info.name)
                assertEquals(r.getValue("role").jsonPrimitive.content, info.role.wire)
            }
            assertEquals(ModeInfo("MODE_12345", ModeRole.OTHER), MavModes.lookup(autopilot, 12345))
            for ((role, params) in t.getValue("set_mode").jsonObject.getValue(key).jsonObject) {
                val want = params.jsonArray.map { it.jsonPrimitive.content.toFloat() }
                val got = MavModes.setModeParams(autopilot, ModeRole.entries.first { it.wire == role })!!
                assertEquals("$key $role", want, listOf(got.first, got.second, got.third))
            }
        }
        val types = t.getValue("multirotor_types").jsonArray.map { it.jsonObject.getValue("type").jsonPrimitive.content.toInt() }
        assertEquals(types.toSet(), MULTIROTOR_TYPES)
        val streams = t.getValue("streams").jsonArray.map { it.jsonObject.getValue("msgid").jsonPrimitive.content.toInt() to it.jsonObject.getValue("interval_us").jsonPrimitive.content.toInt() }
        assertEquals(streams, MavIds.STREAMS)
        val timing = t.getValue("timing").jsonObject
        val config = MavConfig()
        assertEquals(timing.getValue("tries").jsonPrimitive.content.toInt(), config.tries)
        assertEquals(timing.getValue("retry_ms").jsonPrimitive.content.toLong(), config.retryMs)
        assertEquals(timing.getValue("heartbeat_ms").jsonPrimitive.content.toLong(), config.heartbeatMs)
        assertEquals(timing.getValue("link_loss_ms").jsonPrimitive.content.toLong(), config.linkLossMs)
        assertEquals(timing.getValue("mission_idle_ms").jsonPrimitive.content.toLong(), config.missionIdleMs)
    }

    @Test
    fun everyBehaviourOfTheFixtureHasATranscriptForBothAutopilots() {
        val list = MavFixtures.transcripts.getValue("transcripts").jsonArray.map { it.jsonObject }
        assertEquals(72, list.size)
        val byBehaviour = list.groupBy { it.getValue("behaviour").jsonPrimitive.content }
        assertEquals(31, byBehaviour.size)
        for ((b, cases) in byBehaviour) {
            val aps = cases.map { it.getValue("autopilot").jsonPrimitive.content }.toSet()
            assertTrue("$b has ardupilot and px4: $aps", "ardupilot" in aps && "px4" in aps)
        }
    }
}
