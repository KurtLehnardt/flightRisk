package com.flightrisk.mission.params

import com.flightrisk.mission.MissionFixtures
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.boolean
import kotlinx.serialization.json.double
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Test

class ParamsParityTest {
    private val doc = Json.parseToJsonElement(MissionFixtures.text("params.json")).jsonObject
    private val profiles = doc["profiles"]!!.jsonArray.map { it.jsonPrimitive.content }

    private fun value(e: kotlinx.serialization.json.JsonElement): ParamValue = when (e) {
        is JsonNull -> ParamValue.Absent
        is JsonArray -> ParamValue.Nums(e.map { it.jsonPrimitive.double })
        is JsonPrimitive -> when {
            e.isString -> ParamValue.Text(e.content)
            e.content == "true" || e.content == "false" -> ParamValue.Flag(e.boolean)
            else -> ParamValue.Num(e.double)
        }
        else -> error("unexpected $e")
    }

    @Test
    fun rowListMatchesFixture() {
        val ids = doc["rows"]!!.jsonArray.map { it.jsonObject["id"]!!.jsonPrimitive.content }
        assertEquals(ids, PhoneParams.rows.map { it.id })
    }

    @Test
    fun everyRowMatchesFixture() {
        for (el in doc["rows"]!!.jsonArray) {
            val row = el.jsonObject
            val id = row["id"]!!.jsonPrimitive.content
            val gen = assertNotNull(id, PhoneParams.rowsById[id]).let { PhoneParams.rowsById.getValue(id) }
            assertEquals(id, row["unit"]!!.jsonPrimitive.content, gen.unit)
            assertEquals(id, row["kind"]!!.jsonPrimitive.content, gen.kind)
            assertEquals(id, row["safer"]!!.jsonPrimitive.content, gen.safer)
            assertEquals(id, row["confirm"]!!.jsonPrimitive.content, gen.confirm)
            assertEquals(id, row["choices"]!!.jsonArray.map { it.jsonPrimitive.content }, gen.choices)
            for (p in profiles) {
                assertEquals("$id $p default", value(row["defaults"]!!.jsonObject[p]!!), gen.defaults[p])
                assertEquals("$id $p edit", row["edit"]!!.jsonObject[p]!!.jsonPrimitive.content, gen.edit[p])
                val b = row["bounds"]!!.jsonObject[p]!!
                val expected = if (b is JsonNull) null else ParamBound(b.jsonArray[0].jsonPrimitive.double, b.jsonArray[1].jsonPrimitive.double)
                assertEquals("$id $p bounds", expected, gen.bounds[p])
            }
        }
    }

    @Test
    fun phoneOnlyMatchesFixture() {
        val expected = doc["phone_only"]!!.jsonArray.map {
            val o: JsonObject = it.jsonObject
            PhoneOnlyConstant(o["id"]!!.jsonPrimitive.content, o["value"]!!.jsonPrimitive.double,
                o["unit"]!!.jsonPrimitive.content, o["source"]!!.jsonPrimitive.content)
        }
        assertEquals(expected, PhoneParams.phoneOnly)
        assertEquals(255, PhoneParams.GCS_SYSTEM_ID)
        assertEquals(1, PhoneParams.MAX_TELLO_DRONES)
        assertEquals(4, PhoneParams.MAX_MAVLINK_DRONES)
    }
}
