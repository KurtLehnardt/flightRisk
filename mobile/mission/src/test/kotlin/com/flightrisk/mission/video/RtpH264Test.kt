package com.flightrisk.mission.video

import com.flightrisk.mission.MissionFixtures
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.boolean
import kotlinx.serialization.json.int
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.long
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class RtpH264Test {
    private val cases = Json.parseToJsonElement(MissionFixtures.text("rtp_vectors.json"))
        .jsonObject["cases"]!!.jsonArray.map { it.jsonObject }

    private fun hex(s: String): ByteArray = ByteArray(s.length / 2) { s.substring(2 * it, 2 * it + 2).toInt(16).toByte() }

    private fun ByteArray.toHex(): String = joinToString("") { "%02x".format(it) }

    @Test
    fun fixtureHasCases() {
        assertTrue(cases.size >= 10)
    }

    @Test
    fun everyCaseMatchesTheVectors() {
        for (case in cases) {
            val name = case["name"]!!.jsonPrimitive.content
            val depacketizer = RtpH264()
            val out = mutableListOf<NalUnit>()
            for (p in case["packets"]!!.jsonArray) out += depacketizer.push(hex(p.jsonObject["hex"]!!.jsonPrimitive.content))
            val expected = case["nals"]!!.jsonArray.map { it.jsonObject }
            assertEquals("$name: NAL count", expected.size, out.size)
            expected.zip(out).forEachIndexed { i, (e, a) ->
                assertEquals("$name: NAL $i bytes", e["nal"]!!.jsonPrimitive.content, a.data.toHex())
                assertEquals("$name: NAL $i timestamp", e["ts"]!!.jsonPrimitive.long, a.timestamp)
                assertEquals("$name: NAL $i au_end", e["au_end"]!!.jsonPrimitive.boolean, a.auEnd)
            }
            val c = case["counters"]!!.jsonObject
            val got = depacketizer.counters
            assertEquals("$name: stap_a_dropped", c["stap_a_dropped"]!!.jsonPrimitive.int, got.stapADropped)
            assertEquals("$name: fu_a_dropped", c["fu_a_dropped"]!!.jsonPrimitive.int, got.fuADropped)
            assertEquals("$name: unsupported_dropped", c["unsupported_dropped"]!!.jsonPrimitive.int, got.unsupportedDropped)
            assertEquals("$name: invalid_dropped", c["invalid_dropped"]!!.jsonPrimitive.int, got.invalidDropped)
        }
    }

    @Test
    fun lengthArgumentLimitsTheDatagram() {
        val packet = hex("806003e800015f901234abcd673d5f82b50d5fc78f05a4416d98")
        val padded = packet + ByteArray(8)
        assertEquals(1, RtpH264().push(padded, packet.size).size)
    }
}
