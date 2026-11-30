package com.flightrisk.mission.checks

import java.time.Instant
import java.time.OffsetDateTime
import java.time.format.DateTimeParseException
import java.time.temporal.ChronoUnit

/** A resolved-values set the altitude limit cannot be computed from; the message is Python's text. */
class AltitudeLimitException(message: String) : IllegalArgumentException(message)

/**
 * The altitude limit and the cap-off acknowledgement (`S-ALTITUDE`, spec section 6.3): a port of
 * `flightrisk/params/altitude.py`, pinned by `altitude_vectors.json`.
 *
 * The regulatory cap is on by default. With it on, the limit is the cap, or the airframe maximum when that is known
 * and lower. With it off, the limit is the airframe maximum, which must be known. The cap goes off only with an
 * acknowledgement record made for one mission. Nothing here reads a clock: the caller passes `now`.
 */
object AltitudeLimit {
    const val CAP_ID = "regulatory.altitude_cap_cm"
    const val CAP_ON_ID = "regulatory.altitude_cap_on"
    const val AIRFRAME_MAX_ID = "envelope.max_altitude_cm"

    /** The registry's marker for a value that is not set (`flightrisk/params/table.py` `UNSET`). */
    const val UNSET = "unset"

    /** The id of the acknowledgement that the flight is outside FAA jurisdiction. */
    const val ACK_ID = "outside_faa_jurisdiction"

    /** The `by` the phone writes into its acknowledgement records. */
    const val ACK_BY_PHONE = "phone"

    /** How far the acknowledgement's `at` may be ahead of `now`, for clock skew. */
    const val ACK_MAX_FUTURE_MS: Long = 5L * 60L * 1000L

    /** How old the acknowledgement's `at` may be, so it is never carried over from an old mission. */
    const val ACK_MAX_AGE_MS: Long = 24L * 60L * 60L * 1000L

    private val RECORD_KEYS = setOf("value", "ack")
    private val ACK_KEYS = setOf("id", "text_version", "at", "by")
    private val AT_FORM = Regex("[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(\\.[0-9]{1,6})?(Z|\\+00:00)")
    private const val AT_NOT_UTC =
        "the acknowledgement `at` is not an ISO 8601 time in UTC (YYYY-MM-DDTHH:MM:SS with Z or +00:00)"

    private fun valueOf(values: Map<String, Any?>, id: String): Any? {
        if (!values.containsKey(id)) throw AltitudeLimitException("$id is missing from the resolved values")
        return values[id]
    }

    private fun isNumber(value: Any?): Boolean = value is Number

    /** Python `int(value)` for a finite number: truncation toward zero. */
    private fun toInt(id: String, value: Number): Int {
        val d = value.toDouble()
        if (!d.isFinite()) throw AltitudeLimitException("$id is ${PyText.repr(value)}, not a number")
        return if (value is Double || value is Float) d.toInt() else value.toLong().toInt()
    }

    /** The known airframe maximum in centimetres, or null when it is unknown (null or `unset`). */
    fun airframeMaxCm(values: Map<String, Any?>): Int? {
        val value = valueOf(values, AIRFRAME_MAX_ID)
        if (value == null || value == UNSET) return null
        if (!isNumber(value)) throw AltitudeLimitException("$AIRFRAME_MAX_ID is ${PyText.repr(value)}, not a number")
        return toInt(AIRFRAME_MAX_ID, value as Number)
    }

    /**
     * The highest altitude in centimetres the unit may fly, from resolved values keyed by parameter id
     * ([CAP_ON_ID], [CAP_ID], [AIRFRAME_MAX_ID]). Throws [AltitudeLimitException] for a missing row, a value of
     * the wrong type, and when the cap is off and the airframe maximum is unknown.
     */
    fun limitCm(values: Map<String, Any?>): Int {
        val capOn = valueOf(values, CAP_ON_ID)
        if (capOn !is Boolean) throw AltitudeLimitException("$CAP_ON_ID is ${PyText.repr(capOn)}, not true or false")
        val cap = valueOf(values, CAP_ID)
        if (!isNumber(cap)) throw AltitudeLimitException("$CAP_ID is ${PyText.repr(cap)}, not a number")
        val capCm = toInt(CAP_ID, cap as Number)
        val known = airframeMaxCm(values)
        if (capOn) return if (known == null) capCm else minOf(capCm, known)
        return known
            ?: throw AltitudeLimitException(
                "the altitude cap cannot be turned off: this unit has no known airframe maximum",
            )
    }

    /** [limitCm] over typed values: the cap switch, the cap and the airframe maximum (null when unknown). */
    fun limitCm(capOn: Boolean, capCm: Int, airframeMaxCm: Int?): Int =
        limitCm(mapOf(CAP_ON_ID to capOn, CAP_ID to capCm, AIRFRAME_MAX_ID to airframeMaxCm))

    /**
     * The bound of the autopilot's altitude fence for the ported failsafe check, in metres: the 120 m of Python
     * while the cap is on, and the altitude limit when it is off (spec section 6.1).
     */
    fun fenceBoundM(capOn: Boolean, limitCm: Int): Double =
        if (capOn) FailsafeChecks.MAX_FENCE_ALT_M else limitCm / 100.0

    /**
     * The cap-off acknowledgement record the phone stores in a mission's plan:
     * `{"value": false, "ack": {"id", "text_version", "at", "by": "phone"}}`, with `at` in whole UTC seconds.
     */
    fun capOffRecord(textVersion: String, at: Instant): Map<String, Any?> = mapOf(
        "value" to false,
        "ack" to mapOf(
            "id" to ACK_ID,
            "text_version" to textVersion,
            "at" to at.truncatedTo(ChronoUnit.SECONDS).toString(),
            "by" to ACK_BY_PHONE,
        ),
    )

    /**
     * Null for a complete cap-off acknowledgement record, or what is wrong with it (Python's text).
     *
     * No key beyond those of [capOffRecord] is accepted. `at` must be no more than [ACK_MAX_FUTURE_MS] after
     * [now] and no more than [ACK_MAX_AGE_MS] before it.
     */
    fun acknowledgementProblem(record: Any?, now: Instant): String? {
        if (record !is Map<*, *>) return "the confirmation is not an acknowledgement record with `value` and `ack`"
        val extra = record.keys.map { it.toString() }.filter { it !in RECORD_KEYS }.sorted()
        if (extra.isNotEmpty()) return "the confirmation has unknown keys ${extra.joinToString(", ")}"
        if (record["value"] != false) return "the confirmation's `value` is not false"
        val ack = record["ack"] as? Map<*, *> ?: return "the confirmation has no `ack` object"
        val extraAck = ack.keys.map { it.toString() }.filter { it !in ACK_KEYS }.sorted()
        if (extraAck.isNotEmpty()) return "the acknowledgement has unknown keys ${extraAck.joinToString(", ")}"
        if (ack["id"] != ACK_ID) return "the acknowledgement `id` is not $ACK_ID"
        for (key in listOf("text_version", "by")) {
            val value = ack[key]
            if (value !is String || value.isBlank()) return "the acknowledgement has no `$key`"
        }
        return atProblem(ack["at"], now)
    }

    private fun atProblem(text: Any?, now: Instant): String? {
        if (text !is String || !AT_FORM.matches(text)) return AT_NOT_UTC
        val at = try {
            OffsetDateTime.parse(text).toInstant()
        } catch (e: DateTimeParseException) {
            return AT_NOT_UTC
        }
        if (at.isAfter(now.plusMillis(ACK_MAX_FUTURE_MS))) {
            return "the acknowledgement `at` $text is more than 5 minutes in the future"
        }
        if (at.isBefore(now.minusMillis(ACK_MAX_AGE_MS))) {
            return "the acknowledgement `at` $text is more than 24 hours old; the operator must acknowledge again"
        }
        return null
    }
}
