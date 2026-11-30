package com.flightrisk.mission.checks

import com.flightrisk.mission.checks.JsonValues.list
import com.flightrisk.mission.checks.JsonValues.obj
import java.time.Instant
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** Every case of altitude_vectors.json: the limit and the acknowledgement problem equal Python's. */
class AltitudeVectorsTest {
    private val doc = JsonValues.fixture("altitude_vectors.json")
    private val now = Instant.parse(doc["now"] as String)

    @Test
    fun everyLimitCaseMatchesPython() {
        val cases = doc["limit_cases"].list()
        assertTrue("no cases", cases.size >= 20)
        val failures = mutableListOf<String>()
        for (c in cases) {
            val case = c.obj()
            val values = case["input"].obj()["values"].obj()
            val expect = case["expect"].obj()
            val actual: Any? = try {
                AltitudeLimit.limitCm(values).toLong()
            } catch (e: AltitudeLimitException) {
                "error: ${e.message}"
            }
            val expected: Any? = if (expect.containsKey("error")) "error: ${expect["error"]}" else expect["limit_cm"]
            if (actual != expected) failures += "${case["id"]}: expected $expected, actual $actual"
        }
        assertEquals(failures.joinToString("\n"), 0, failures.size)
    }

    @Test
    fun everyAcknowledgementCaseMatchesPython() {
        val cases = doc["ack_cases"].list()
        assertTrue("no cases", cases.size >= 30)
        val failures = mutableListOf<String>()
        for (c in cases) {
            val case = c.obj()
            val input = case["input"].obj()
            val actual = AltitudeLimit.acknowledgementProblem(input["record"], Instant.parse(input["now"] as String))
            val expected = case["expect"].obj()["problem"]
            if (actual != expected) failures += "${case["id"]}: expected $expected, actual $actual"
        }
        assertEquals(failures.joinToString("\n"), 0, failures.size)
    }

    @Test
    fun thePhoneRecordIsAccepted() {
        val record = AltitudeLimit.capOffRecord("v1", now.minusSeconds(60).plusMillis(250))
        assertNull(AltitudeLimit.acknowledgementProblem(record, now))
        assertEquals("phone", record["ack"].obj()["by"])
        assertEquals("2026-11-04T11:59:00Z", record["ack"].obj()["at"])
    }

    @Test
    fun typedLimitMatchesTheResolvedValuesForm() {
        assertEquals(600, AltitudeLimit.limitCm(capOn = true, capCm = 12000, airframeMaxCm = 600))
        assertEquals(12000, AltitudeLimit.limitCm(capOn = true, capCm = 12000, airframeMaxCm = null))
        assertEquals(15000, AltitudeLimit.limitCm(capOn = false, capCm = 12000, airframeMaxCm = 15000))
        val e = runCatching { AltitudeLimit.limitCm(capOn = false, capCm = 12000, airframeMaxCm = null) }
        assertTrue(e.exceptionOrNull() is AltitudeLimitException)
        assertEquals(120.0, AltitudeLimit.fenceBoundM(capOn = true, limitCm = 600), 0.0)
        assertEquals(150.0, AltitudeLimit.fenceBoundM(capOn = false, limitCm = 15000), 0.0)
    }
}
