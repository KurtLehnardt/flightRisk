package com.flightrisk.mission.drone.mavlink

import java.math.BigInteger
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/** Decodes and encodes every golden frame of tests/fixtures/mission_core/mavlink_frames.json. */
class MavFramesTest {
    private val frames = MavFixtures.frames.getValue("frames").jsonArray.map { it.jsonObject }

    private fun str(o: JsonObject, key: String) = o.getValue(key).jsonPrimitive.content

    private fun decodeOne(hex: String): MavFrameIn {
        val decoded = MavCodec.Parser(streaming = false).feed(MavFixtures.hex(hex))
        assertEquals("one frame in $hex", 1, decoded.size)
        return decoded[0]
    }

    @Test
    fun layoutsMatchTheLibraryDefinitions() {
        assertEquals(MavFixtures.layouts.keys, MavSubset.names.toSet())
        for ((name, layout) in MavFixtures.layouts) {
            assertTrue("$name is in the subset", MavSubset.isKnown(layout.id))
            assertEquals("$name name", name, MavSubset.name(layout.id))
            assertEquals("$name crc_extra", layout.crcExtra, MavSubset.crcExtra(layout.id))
        }
    }

    @Test
    fun everyGoldenFrameDecodesToItsFields() {
        assertTrue(frames.size >= 40)
        for (spec in frames) {
            val name = str(spec, "name")
            val frame = decodeOne(str(spec, "hex"))
            assertEquals("$name sysid", spec.getValue("sysid").jsonPrimitive.content.toInt(), frame.sysid)
            assertEquals("$name compid", spec.getValue("compid").jsonPrimitive.content.toInt(), frame.compid)
            assertEquals("$name seq", spec.getValue("seq").jsonPrimitive.content.toInt(), frame.seq)
            assertEquals("$name msgid", spec.getValue("msgid").jsonPrimitive.content.toInt(), frame.msgid)
            assertFields(name, str(spec, "msg"), frame, spec.getValue("fields").jsonObject, spec.getValue("float_bits").jsonObject)
        }
    }

    @Test
    fun extendedFramesDecodeAndIgnoreTheExtraBytes() {
        for (e in MavFixtures.frames.getValue("extended_frames").jsonArray.map { it.jsonObject }) {
            val frame = decodeOne(str(e, "hex"))
            assertFields(str(e, "name").ifEmpty { str(e, "msg") }, str(e, "msg"), frame, e.getValue("fields").jsonObject, JsonObject(emptyMap()))
        }
    }

    private fun assertFields(label: String, msg: String, frame: MavFrameIn, fields: JsonObject, floatBits: JsonObject) {
        assertEquals("$label message", msg, MavSubset.name(frame.msgid))
        val layout = MavFixtures.layouts.getValue(msg)
        for (f in layout.fields) {
            val actual = MsgFields.normalized(frame.message, f)
            val given = fields[f.name]
            if (given == null) {
                assertTrue("$label.${f.name} should be zero but is $actual", MsgFields.isZero(actual))
            } else {
                val expected = MsgFields.expected(given, f, floatBits[f.name])
                assertTrue("$label.${f.name}: expected $expected, got $actual", MsgFields.same(expected, actual))
            }
        }
    }

    @Test
    fun theClientEncodesTheFramesItSendsByteForByte() {
        val sent = frames.filter { it.getValue("sysid").jsonPrimitive.content.toInt() == 255 }
        assertTrue(sent.size >= 14)
        for (spec in sent) {
            val name = str(spec, "name")
            val frame = decodeOne(str(spec, "hex"))
            val again = MavCodec.encode(frame.message, frame.sysid, frame.compid, frame.seq)
            assertEquals("$name re-encoded", str(spec, "hex"), MavFixtures.toHex(again))
        }
    }

    @Test
    fun theTestEncoderReproducesTheGoldenFrames() {
        for (spec in frames) {
            val bytes = LayoutEncoder.encode(
                str(spec, "msg"),
                spec.getValue("fields").jsonObject,
                spec.getValue("sysid").jsonPrimitive.content.toInt(),
                spec.getValue("compid").jsonPrimitive.content.toInt(),
                spec.getValue("seq").jsonPrimitive.content.toInt(),
                spec.getValue("float_bits").jsonObject,
            )
            assertEquals(str(spec, "name"), str(spec, "hex"), MavFixtures.toHex(bytes))
        }
    }

    @Test
    fun badFramesProduceNothing() {
        for (bad in MavFixtures.frames.getValue("bad_frames").jsonArray.map { it.jsonObject }) {
            val out = MavCodec.Parser(streaming = false).feed(MavFixtures.hex(str(bad, "hex")))
            assertTrue("${str(bad, "name")} produced ${out.size} frames", out.isEmpty())
        }
    }

    @Test
    fun theStreamDecodesItsGoodFramesInOrder() {
        val stream = MavFixtures.frames.getValue("stream").jsonObject
        val expected = stream.getValue("decodes").jsonArray.map { it.jsonPrimitive.content }
        val byName = frames.associateBy { str(it, "name") }
        val hex = str(stream, "hex")
        for (streaming in listOf(false, true)) {
            val out = MavCodec.Parser(streaming).feed(MavFixtures.hex(hex))
            assertEquals("streaming=$streaming", expected.size, out.size)
            for ((i, name) in expected.withIndex()) {
                assertEquals(name, byName.getValue(name).getValue("msgid").jsonPrimitive.content.toInt(), out[i].msgid)
            }
        }
    }

    @Test
    fun aStreamParserJoinsFramesSplitAcrossChunks() {
        val stream = MavFixtures.hex(str(MavFixtures.frames.getValue("stream").jsonObject, "hex"))
        val whole = MavCodec.Parser(streaming = true).feed(stream).map { it.msgid }
        for (chunk in listOf(1, 3, 7, 20)) {
            val parser = MavCodec.Parser(streaming = true)
            val got = ArrayList<Int>()
            var i = 0
            while (i < stream.size) {
                val end = minOf(stream.size, i + chunk)
                got += parser.feed(stream.copyOfRange(i, end)).map { it.msgid }
                i = end
            }
            assertEquals("chunk $chunk", whole, got)
        }
    }

    @Test
    fun parameterValuesDecodeByAutopilot() {
        for (spec in frames.filter { "value" in it }) {
            val name = str(spec, "name")
            val frame = decodeOne(str(spec, "hex"))
            val m = frame.message as com.divpundir.mavlink.definitions.common.ParamValue
            val type = m.paramType.value.toInt()
            val value = spec.getValue("value").jsonObject
            val autopilot = if (str(value, "encoding") == "bytewise") Autopilot.PX4 else Autopilot.ARDUPILOT
            val expected = if (autopilot == Autopilot.PX4 && type != 9) {
                BigInteger(str(value, "int")).toDouble()
            } else {
                str(value, "number").toDouble()
            }
            assertEquals(name, expected, MavlinkEngine.decodeParam(autopilot, type, m.paramValue), 0.0)
        }
    }
}
