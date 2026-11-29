package com.flightrisk.mission.checks

import com.flightrisk.mission.MissionFixtures
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive

/** Reads a fixture into plain values: maps, lists, strings, booleans, Long or Double numbers, and null. */
object JsonValues {
    fun fixture(name: String): Map<String, Any?> {
        @Suppress("UNCHECKED_CAST")
        return plain(Json.parseToJsonElement(MissionFixtures.text(name))) as Map<String, Any?>
    }

    /** A JSON value as a plain value; a number with a fraction or exponent is a Double, any other a Long. */
    fun plain(e: JsonElement): Any? = when (e) {
        is JsonNull -> null
        is JsonObject -> e.mapValues { plain(it.value) }
        is JsonArray -> e.map { plain(it) }
        is JsonPrimitive -> when {
            e.isString -> e.content
            e.content == "true" -> true
            e.content == "false" -> false
            e.content.any { it == '.' || it == 'e' || it == 'E' } -> e.content.toDouble()
            else -> e.content.toLong()
        }
    }

    @Suppress("UNCHECKED_CAST")
    fun Any?.obj(): Map<String, Any?> = this as Map<String, Any?>

    @Suppress("UNCHECKED_CAST")
    fun Any?.list(): List<Any?> = this as List<Any?>

    fun Any?.num(): Double? = (this as Number?)?.toDouble()

    /** A parameter reader over a fixture's `params`: a name that is not listed is unreadable. */
    fun reader(params: Map<String, Any?>): ParamReader = { name -> params[name].num() }
}
