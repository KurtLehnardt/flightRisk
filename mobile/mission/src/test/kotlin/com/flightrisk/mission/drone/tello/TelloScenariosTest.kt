package com.flightrisk.mission.drone.tello

import com.flightrisk.mission.MissionFixtures
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.int
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.long
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.junit.runners.Parameterized

/** Replays every case of `tello_scenarios.json` (spec section 5.2) on the pure guards. */
@RunWith(Parameterized::class)
class TelloScenariosTest(private val caseId: String, private val case: JsonObject) {
    @Test
    fun guardReturnsTheExpectedAnswer() {
        val input = case.getValue("input")
        val expect = case.getValue("expect")
        val actual: JsonElement = when (val guard = case.getValue("guard").jsonPrimitive.content) {
            "takeoff_reply" -> takeoffReply(input.jsonObject)
            "settle" -> settle(input.jsonObject)
            "slot_move" -> slotMove(input.jsonObject)
            "refusal" -> refusal(input.jsonObject)
            "return_moves" -> returnMoves(input.jsonObject)
            "keepalive" -> keepalive(input.jsonObject)
            "land" -> land(input.jsonObject)
            else -> error("Unknown guard $guard in $caseId")
        }
        assertEquals(caseId, expect, actual)
    }

    private fun obj(vararg pairs: Pair<String, Any?>): JsonObject =
        Json.parseToJsonElement(
            pairs.joinToString(prefix = "{", postfix = "}") { (k, v) ->
                "\"$k\":" + when (v) {
                    null -> "null"
                    is String -> "\"$v\""
                    else -> v.toString()
                }
            },
        ).jsonObject

    private fun JsonObject.str(key: String): String? = this[key]?.takeUnless { it is JsonNull }?.jsonPrimitive?.content
    private fun JsonObject.int(key: String): Int = getValue(key).jsonPrimitive.int
    private fun JsonObject.long(key: String): Long = getValue(key).jsonPrimitive.long

    private fun takeoffReply(i: JsonObject): JsonElement =
        when (val d = TelloGuards.takeoffReply(i.str("reply"), i.long("reply_after_ms"), i.long("late_ms"))) {
            TakeoffReplyDecision.Settle -> obj("action" to "settle")
            is TakeoffReplyDecision.Land -> obj("action" to "land", "reason" to d.reason)
        }

    private fun settle(i: JsonObject): JsonElement {
        val p = i.getValue("params").jsonObject
        val params = SettleParams(
            samples = p.int("samples"),
            toleranceCm = p.int("tolerance_cm"),
            timeoutMs = p.long("timeout_ms"),
            freshMs = p.long("fresh_ms"),
            minGapMs = p.long("min_gap_ms"),
            burstGapMs = p.long("burst_gap_ms"),
            groundHeightCm = p.int("ground_height_cm"),
            groundTofCm = p.int("ground_tof_cm"),
            tofOutOfRangeCm = p.int("tof_out_of_range_cm"),
        )
        val packets = i.getValue("packets").jsonArray.map {
            val o = it.jsonObject
            StateReading(o.long("at_ms"), o["h"]?.takeUnless { v -> v is JsonNull }?.jsonPrimitive?.intOrNull, o["tof"]?.takeUnless { v -> v is JsonNull }?.jsonPrimitive?.intOrNull)
        }
        return when (val d = TelloGuards.settle(params, i.long("since_ms"), i.long("now_ms"), packets)) {
            is SettleDecision.Settled -> obj("result" to "settled", "h" to d.h, "tof" to d.tof)
            is SettleDecision.Wait -> obj("result" to "wait", "reason" to d.reason)
            is SettleDecision.Land -> obj("result" to "land", "reason" to d.reason)
        }
    }

    private fun slotMove(i: JsonObject): JsonElement {
        val tof = i["tof"]?.takeUnless { it is JsonNull }?.jsonPrimitive?.intOrNull
        return when (
            val d = TelloGuards.slotMove(
                h = i.int("h"), tof = tof, slotCm = i.int("slot_cm"), ceilingCm = i.int("ceiling_cm"),
                minMoveCm = i.int("min_move_cm"), maxMoveCm = i.int("max_move_cm"), clearanceCm = i.int("clearance_cm"),
            )
        ) {
            SlotDecision.None -> obj("action" to "none")
            is SlotDecision.Move -> Json.parseToJsonElement("""{"action":"move","move":["${d.direction}",${d.distanceCm}]}""")
            is SlotDecision.Land -> obj("action" to "land", "reason" to d.reason)
        }
    }

    private fun refusal(i: JsonObject): JsonElement {
        val step = RefusalStep.entries.first { it.wire == i.str("step") }
        return when (
            val d = TelloGuards.refusal(
                reply = i.str("reply")!!, step = step, retriesDone = i.int("retries_done"),
                flightRefusalsBefore = i.int("flight_refusals_before"), refusalRetries = i.int("refusal_retries"),
                refusalsPerFlight = i.int("refusals_per_flight"), refusalHoldMs = i.long("refusal_hold_ms"),
            )
        ) {
            is RefusalDecision.Retry -> obj("action" to "retry", "hold_ms" to d.holdMs, "flight_refusals" to d.flightRefusals)
            is RefusalDecision.Land -> obj("action" to "land", "reason" to d.reason, "flight_refusals" to d.flightRefusals)
        }
    }

    private fun returnMoves(i: JsonObject): JsonElement {
        val steps = TelloGuards.returnMoves(
            xCm = i.int("x_cm"), yCm = i.int("y_cm"), homeXCm = i.int("home_x_cm"), homeYCm = i.int("home_y_cm"),
            minMoveCm = i.int("min_move_cm"), maxMoveCm = i.int("max_move_cm"),
        )
        return Json.parseToJsonElement(
            steps.joinToString(prefix = "[", postfix = "]") {
                when (it) {
                    ReturnStep.Land -> "[\"land\"]"
                    is ReturnStep.Move -> "[\"${it.direction}\",${it.distanceCm}]"
                }
            },
        )
    }

    private fun keepalive(i: JsonObject): JsonElement {
        val due = TelloGuards.keepaliveDue(i.long("now_ms"), i.long("last_sent_ms"), i.long("interval_ms"), i.getValue("busy").jsonPrimitive.content.toBoolean())
        return obj("send" to if (due) "rc 0 0 0 0" else null)
    }

    private fun land(i: JsonObject): JsonElement {
        val replies = i.getValue("replies").jsonArray.map { it.takeUnless { e -> e is JsonNull }?.jsonPrimitive?.content }
        val (sends, outcome) = TelloGuards.landOutcome(i.int("attempts"), replies)
        return obj("sends" to sends, "outcome" to outcome.name.lowercase())
    }

    @Test
    fun theCaseCitesRules() {
        assertTrue("$caseId cites no rule", case.getValue("rules").jsonArray.isNotEmpty())
    }

    companion object {
        private val doc: JsonObject = Json.parseToJsonElement(MissionFixtures.text("tello_scenarios.json")).jsonObject

        @JvmStatic
        @Parameterized.Parameters(name = "{0}")
        fun cases(): List<Array<Any>> =
            (doc.getValue("cases") as JsonArray).map { arrayOf<Any>(it.jsonObject.getValue("id").jsonPrimitive.content, it.jsonObject) }
    }
}
