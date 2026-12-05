package com.flightrisk.mission.drone.mavlink

import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.junit.runners.Parameterized

/**
 * Runs every case of tests/fixtures/mission_core/mavlink_transcripts.json against the engine on a virtual clock:
 * the scripted vehicle's frames go in at their times, every frame the engine sends must match the next scripted
 * phone step, and the operation must end as the transcript says.
 */
@RunWith(Parameterized::class)
class MavTranscriptTest(private val id: String, private val spec: JsonObject) {
    companion object {
        @JvmStatic
        @Parameterized.Parameters(name = "{0}")
        fun cases(): List<Array<Any>> =
            MavFixtures.transcripts.getValue("transcripts").jsonArray.map { arrayOf(it.jsonObject.getValue("id").jsonPrimitive.content, it.jsonObject) }
    }

    private class Sent(val t: Long, val frame: MavFrameIn)

    private val tolerance = MavFixtures.transcripts.getValue("timing").jsonObject.getValue("tolerance_ms").jsonPrimitive.content.toLong()
    private val timing = MavFixtures.transcripts.getValue("timing").jsonObject
    private val steps = spec.getValue("steps").jsonArray.map { it.jsonObject }
    private val sent = ArrayList<Sent>()
    private val parser = MavCodec.Parser(streaming = false)
    private var clock = 0L
    private val ignoreHeartbeats = spec["heartbeats"]?.jsonPrimitive?.content != "match"

    private fun long(o: JsonObject, key: String) = o.getValue(key).jsonPrimitive.content.toLong()

    private fun autopilotOf(): Autopilot = if (spec.getValue("autopilot").jsonPrimitive.content == "px4") Autopilot.PX4 else Autopilot.ARDUPILOT

    private fun engineFor(listen: Boolean) = MavlinkEngine(
        droneId = "d1",
        listenMode = listen,
        transmit = { bytes -> for (f in parser.feed(bytes)) sent.add(Sent(clock, f)) },
        config = MavConfig(
            tries = timing.getValue("tries").jsonPrimitive.content.toInt(),
            retryMs = long(timing, "retry_ms"),
            heartbeatMs = long(timing, "heartbeat_ms"),
            linkLossMs = long(timing, "link_loss_ms"),
            missionIdleMs = long(timing, "mission_idle_ms"),
        ),
    )

    private fun vehicleBytes(step: JsonObject, seq: Int): ByteArray {
        val src = step["src"]?.jsonObject
        val vehicle = spec.getValue("vehicle").jsonObject
        val sys = (src?.get("sysid") ?: vehicle.getValue("sysid")).jsonPrimitive.content.toInt()
        val comp = (src?.get("compid") ?: vehicle.getValue("compid")).jsonPrimitive.content.toInt()
        return LayoutEncoder.encode(step.getValue("msg").jsonPrimitive.content, step.getValue("fields").jsonObject, sys, comp, seq)
    }

    private fun items(args: JsonObject): List<MissionItem> = args.getValue("items").jsonArray.map { e ->
        val o = e.jsonObject
        fun i(k: String) = o.getValue(k).jsonPrimitive.content.toInt()
        when (val kind = o.getValue("kind").jsonPrimitive.content) {
            "takeoff" -> MissionItem.Takeoff(i("lat_e7"), i("lon_e7"), i("alt_cm"))
            "waypoint" -> MissionItem.Waypoint(i("lat_e7"), i("lon_e7"), i("alt_cm"))
            "speed" -> MissionItem.Speed(i("cm_s"))
            "return" -> MissionItem.Return
            else -> error("unknown item kind $kind")
        }
    }

    private fun startOp(engine: MavlinkEngine): MavOp<*>? {
        val op = spec.getValue("op").jsonObject
        val args = op.getValue("args").jsonObject
        return when (val name = op.getValue("name").jsonPrimitive.content) {
            "connect" -> engine.connect(0)
            "request_streams" -> engine.requestStreams(0)
            "request_home" -> engine.requestHome(0)
            "read_version" -> engine.readVersion(0)
            "return_home" -> engine.returnHome(0)
            "hold" -> engine.hold(0)
            "resume" -> engine.resume(0)
            "land" -> engine.land(0)
            "start" -> engine.start(0)
            "read_param" -> engine.readParam(args.getValue("names").jsonArray.map { it.jsonPrimitive.content }, 0)
            "upload_mission" -> {
                val home = args.getValue("home").jsonObject
                engine.uploadMission(
                    items(args),
                    HomePoint(home.getValue("lat_e7").jsonPrimitive.content.toInt(), home.getValue("lon_e7").jsonPrimitive.content.toInt()),
                    0,
                )
            }
            "observe" -> null
            else -> error("unknown op $name")
        }
    }

    @Test
    fun transcript() {
        val op = spec.getValue("op").jsonObject
        val connectOp = op.getValue("name").jsonPrimitive.content == "connect"
        val setup = spec.getValue("setup").jsonObject
        val listen = connectOp && op.getValue("args").jsonObject.getValue("transport").jsonPrimitive.content == "listen"
        val engine = engineFor(listen)
        var seq = 0

        if (setup.getValue("connected").jsonPrimitive.booleanOrNull == true) {
            clock = -500
            engine.connect(clock)
            clock = -499
            val hb = JsonObject(mapOf("msg" to JsonPrimitive("HEARTBEAT"), "fields" to setup.getValue("heartbeat")))
            engine.onDatagram(vehicleBytes(hb, seq++), clock)
            setup["commanded_role"]?.let { role -> engine.forceCommandedRole(ModeRole.entries.first { it.wire == role.jsonPrimitive.content }) }
            clock = 0
            engine.advance(0)
            sent.clear()
        }

        clock = 0
        val running = startOp(engine)

        // Scripted events: vehicle frames and queries, by time and then list order.
        val events = steps.filter { it["from"]?.jsonPrimitive?.content == "vehicle" || it.containsKey("query") }
            .withIndex().sortedWith(compareBy({ long(it.value, "t") }, { it.index })).map { it.value }
        val end = long(spec, "end_ms")
        var next = 0
        var guard = 0
        while (guard++ < 100_000) {
            val scripted = events.getOrNull(next)?.let { long(it, "t") }
            val due = engine.nextDeadline()
            val t = listOfNotNull(scripted, due).minOrNull() ?: break
            if (t > end) break
            clock = maxOf(clock, t)
            engine.advance(clock)
            while (next < events.size && long(events[next], "t") == t) {
                val e = events[next++]
                if (e.containsKey("query")) {
                    query(engine, e)
                } else {
                    engine.onDatagram(vehicleBytes(e, seq++), clock)
                }
            }
        }

        checkPhoneSteps()
        val expected = spec["result"]
        if (expected == null || expected is JsonNull) {
            assertTrue("$id: observe-only transcript has an operation", running == null)
        } else {
            checkResult(running ?: error("$id: no operation"), expected.jsonObject)
        }
    }

    private fun checkPhoneSteps() {
        val expected = steps.filter { it["from"]?.jsonPrimitive?.content == "phone" }
        val actual = sent.filter { !(ignoreHeartbeats && it.frame.msgid == MavIds.MSG_HEARTBEAT) }
        for (i in 0 until maxOf(expected.size, actual.size)) {
            val want = expected.getOrNull(i)
            val got = actual.getOrNull(i)
            assertTrue(
                "$id: phone message $i: expected ${want?.get("msg")} at ${want?.get("t")} but the client sent " +
                    "${got?.let { MavSubset.name(it.frame.msgid) + " at " + it.t }}",
                want != null && got != null,
            )
            want!!
            got!!
            assertEquals("$id: phone message $i type", want.getValue("msg").jsonPrimitive.content, MavSubset.name(got.frame.msgid))
            val at = long(want, "t")
            assertTrue("$id: phone message $i at ${got.t}, expected $at", kotlin.math.abs(got.t - at) <= tolerance)
            assertEquals("$id: phone message $i sysid", 255, got.frame.sysid)
            assertEquals("$id: phone message $i compid", 190, got.frame.compid)
            val layout = MavFixtures.layouts.getValue(want.getValue("msg").jsonPrimitive.content)
            val fields = want.getValue("fields").jsonObject
            for (f in layout.fields) {
                val value = MsgFields.normalized(got.frame.message, f)
                val given = fields[f.name]
                if (given == null) {
                    assertTrue("$id: phone message $i ${f.name} should be zero but is $value", MsgFields.isZero(value))
                } else {
                    val exp = MsgFields.expected(given, f, null)
                    assertTrue("$id: phone message $i ${f.name}: expected $exp, got $value", MsgFields.same(exp, value))
                }
            }
        }
    }

    private fun checkResult(op: MavOp<*>, expected: JsonObject) {
        val result = op.result
        val outcome = expected.getValue("outcome").jsonPrimitive.content
        assertTrue("$id: operation did not finish (expected $outcome)", result != null)
        result!!
        assertEquals("$id: outcome ($result)", outcome, result.outcome.wire)
        assertTrue("$id: finished at ${op.doneAtMs}, expected ${expected["t"]}", kotlin.math.abs(op.doneAtMs - long(expected, "t")) <= tolerance)
        val want = expected.getValue("data").jsonObject
        val got: Map<String, Any?> = when (result) {
            is MavOutcome.Ok<*> -> dataOf(result.value)
            is MavOutcome.Refused -> result.details + (if ("reason" in want) mapOf("reason" to result.reason) else emptyMap())
            MavOutcome.Timeout -> emptyMap()
        }
        assertEquals("$id: result data keys", want.keys, got.keys)
        for ((k, v) in want) assertTrue("$id: result $k: expected $v, got ${got[k]}", same(v, got[k]))
    }

    private fun dataOf(value: Any?): Map<String, Any?> = when (value) {
        Unit -> emptyMap()
        is ConnectInfo -> mapOf("sysid" to value.sysid, "compid" to value.compid, "autopilot" to value.autopilot.wire, "mav_type" to value.mavType)
        is StreamsResult -> mapOf("accepted" to value.accepted, "refused" to value.refused)
        is HomePosition -> mapOf("lat_e7" to value.latE7, "lon_e7" to value.lonE7, "alt_mm" to value.altMm)
        is AutopilotVersionInfo -> mapOf("flight_sw_version" to value.version, "release_type" to value.releaseType, "capabilities" to value.capabilities)
        is ParamReading -> mapOf("name" to value.name, "value" to value.value, "type" to value.type)
        else -> error("no data mapping for $value")
    }

    private fun same(expected: JsonElement, actual: Any?): Boolean = when (expected) {
        is JsonNull -> actual == null
        is JsonArray -> actual is List<*> && actual.size == expected.size && expected.indices.all { same(expected[it], actual[it]) }
        is JsonPrimitive -> when (actual) {
            null -> false
            is Number -> expected.content.toDoubleOrNull() == actual.toDouble()
            is String -> expected.content == actual
            is Boolean -> expected.content == actual.toString()
            else -> false
        }
        else -> false
    }

    private fun query(engine: MavlinkEngine, step: JsonObject) {
        val at = long(step, "t")
        when (val kind = step.getValue("query").jsonPrimitive.content) {
            "snapshot" -> {
                val snap = engine.snapshot(at)
                for ((key, want) in step.getValue("expect").jsonObject) {
                    assertTrue("$id: snapshot at $at: $key expected $want, got ${snapshotValue(snap, key)}", same(want, snapshotValue(snap, key)))
                }
            }
            "statustext" -> {
                val got = engine.statusTexts.map { mapOf<String, Any?>("severity" to it.severity, "text" to it.text) }
                val want = step.getValue("expect").jsonArray
                assertEquals("$id: statustext at $at", want.size, got.size)
                for (i in want.indices) {
                    for ((k, v) in want[i].jsonObject) assertTrue("$id: statustext $i $k", same(v, got[i][k]))
                }
            }
            else -> error("unknown query $kind")
        }
    }

    private fun snapshotValue(s: MavSnapshot, key: String): Any? = when (key) {
        "link_up" -> s.linkUp
        "control_link" -> s.controlLink
        "sysid" -> s.sysid
        "compid" -> s.compid
        "autopilot" -> s.autopilot?.wire
        "armed" -> s.armed
        "mode" -> s.mode
        "role" -> s.role?.wire
        "commanded" -> s.commanded
        "lat_e7" -> s.latE7
        "lon_e7" -> s.lonE7
        "rel_alt_mm" -> s.relAltMm
        "heading_cdeg" -> s.headingCdeg
        "position_at_ms" -> s.positionAtMs
        "battery_pct" -> s.batteryPct
        "battery_at_ms" -> s.batteryAtMs
        "voltage_mv" -> s.voltageMv
        "gps_fix" -> s.gpsFix
        "satellites" -> s.satellites
        "gps_at_ms" -> s.gpsAtMs
        "landed" -> s.landed
        "landed_at_ms" -> s.landedAtMs
        "mission_item" -> s.missionItem
        "home" -> s.home
        else -> error("unknown snapshot key $key")
    }
}
