package com.flightrisk.mission.log

/**
 * One mission log entry before the writer stamps it: the kind, the drone id (null for a
 * mission-wide entry) and the data fields. The reducer emits these in its `Log` commands; the
 * app writes `nondefault`, `cap_ack` and `floor_change` from the Check screen.
 *
 * Data values are integers ([Int] or [Long]), booleans, strings, lists of strings and null.
 * Anything else, and any field that the kind does not list, is dropped by the writer.
 */
data class LogEntry(val kind: String, val drone: String?, val data: Map<String, Any?>)

/** The kinds of spec section 7 (`L-KINDS`), as constants so that a typo cannot reach the log. */
object LogKind {
    const val PLAN = "plan"
    const val PREFLIGHT = "preflight"
    const val NONDEFAULT = "nondefault"
    const val CAP_ACK = "cap_ack"
    const val FLOOR_CHANGE = "floor_change"
    const val TAKEOFF = "takeoff"
    const val LANE = "lane"
    const val HOLD = "hold"
    const val RESUME = "resume"
    const val ALERT = "alert"
    const val FOUND = "found"
    const val RETURN = "return"
    const val LAND = "land"
    const val LAND_ALL = "land_all"
    const val LINK = "link"
    const val EXTERNAL = "external"
    const val BATTERY = "battery"
    const val FENCE = "fence"
    const val DONE = "done"
}

/** The type a data field must have to be written. The wire names are those of `log_vectors.json`. */
enum class LogFieldType(val wire: String) {
    INT("int"),
    INT_OR_NULL("int?"),
    BOOL("bool"),
    STRING("str"),
    STRING_OR_NULL("str?"),
    STRING_LIST("str[]"),
    SCALAR("scalar"),
}

/**
 * The mission log line format of spec section 7 (`L-FORMAT`, `L-KINDS`, `L-PRIVACY`).
 *
 * The line is built by hand, not by a JSON library, because the format is exact: fixed key order,
 * no spaces, data keys sorted by code point, and a fixed escaping rule.
 */
object MissionLogFormat {
    /** Strings are cut to this many code points (`L-PRIVACY`). */
    const val MAX_STRING = 64

    /** Lists are cut to this many items (`L-PRIVACY`). */
    const val MAX_LIST = 16

    /** The format version written in every line. */
    const val VERSION = 1

    /**
     * Every kind and the fields it may carry. Alerts and finds carry the score and the place
     * only, never an image, an embedding, a target photo or a key (`L-PRIVACY`).
     */
    val kinds: Map<String, Map<String, LogFieldType>> = mapOf(
        LogKind.PLAN to mapOf("drones" to LogFieldType.INT, "cap_ack" to LogFieldType.BOOL),
        LogKind.PREFLIGHT to mapOf("ok" to LogFieldType.BOOL, "problems" to LogFieldType.STRING_LIST),
        LogKind.NONDEFAULT to mapOf("param" to LogFieldType.STRING, "value" to LogFieldType.SCALAR),
        LogKind.CAP_ACK to mapOf("text_version" to LogFieldType.STRING, "airframe_max_cm" to LogFieldType.INT),
        LogKind.FLOOR_CHANGE to mapOf("from_pct" to LogFieldType.INT, "to_pct" to LogFieldType.INT),
        LogKind.TAKEOFF to mapOf("slot_cm" to LogFieldType.INT),
        LogKind.LANE to mapOf("lane" to LogFieldType.INT),
        LogKind.HOLD to mapOf("cause" to LogFieldType.STRING),
        LogKind.RESUME to emptyMap(),
        LogKind.ALERT to mapOf(
            "score_pm" to LogFieldType.INT,
            "lat_e7" to LogFieldType.INT_OR_NULL,
            "lon_e7" to LogFieldType.INT_OR_NULL,
        ),
        LogKind.FOUND to mapOf("lat_e7" to LogFieldType.INT_OR_NULL, "lon_e7" to LogFieldType.INT_OR_NULL),
        LogKind.RETURN to mapOf("cause" to LogFieldType.STRING),
        LogKind.LAND to mapOf("cause" to LogFieldType.STRING, "landed" to LogFieldType.BOOL),
        LogKind.LAND_ALL to mapOf("drones" to LogFieldType.INT),
        LogKind.LINK to mapOf("up" to LogFieldType.BOOL),
        LogKind.EXTERNAL to mapOf("mode" to LogFieldType.STRING_OR_NULL),
        LogKind.BATTERY to mapOf("pct" to LogFieldType.INT_OR_NULL),
        LogKind.FENCE to mapOf("x_cm" to LogFieldType.INT_OR_NULL, "y_cm" to LogFieldType.INT_OR_NULL),
        LogKind.DONE to mapOf("landed" to LogFieldType.INT),
    )

    /**
     * The line for one entry, ending in a newline, or null when the kind is unknown (nothing is
     * written and no sequence number is used).
     */
    fun line(mission: String, seq: Long, t: Long, kind: String, drone: String?, data: Map<String, Any?>): String? {
        val allowed = kinds[kind] ?: return null
        val out = StringBuilder(160)
        out.append("{\"v\":").append(VERSION)
        out.append(",\"t\":").append(t)
        out.append(",\"mission\":").appendString(mission)
        out.append(",\"seq\":").append(seq)
        out.append(",\"kind\":").appendString(kind)
        out.append(",\"drone\":")
        if (drone == null) out.append("null") else out.appendString(cut(drone))
        out.append(",\"data\":{")
        var first = true
        // Data keys are sorted by code point. Every allowed key is ASCII, where UTF-16 order is
        // code point order.
        for (key in data.keys.filter { it in allowed }.sorted()) {
            val value = kept(data[key], allowed.getValue(key))
            if (value === Dropped) continue
            if (!first) out.append(',')
            first = false
            out.appendString(key).append(':').appendValue(value)
        }
        out.append("}}\n")
        return out.toString()
    }

    /** The string cut to at most [MAX_STRING] code points. */
    fun cut(text: String): String {
        if (text.codePointCount(0, text.length) <= MAX_STRING) return text
        return text.substring(0, text.offsetByCodePoints(0, MAX_STRING))
    }

    private object Dropped

    private fun isWhole(value: Any?): Boolean = value is Int || value is Long || value is Short || value is Byte

    /** The value as written, or [Dropped] when it has the wrong type for the field. */
    private fun kept(value: Any?, type: LogFieldType): Any? = when (type) {
        LogFieldType.INT -> if (isWhole(value)) value else Dropped
        LogFieldType.INT_OR_NULL -> if (value == null || isWhole(value)) value else Dropped
        LogFieldType.BOOL -> if (value is Boolean) value else Dropped
        LogFieldType.STRING -> if (value is String) cut(value) else Dropped
        LogFieldType.STRING_OR_NULL -> when (value) {
            null -> null
            is String -> cut(value)
            else -> Dropped
        }
        LogFieldType.STRING_LIST ->
            if (value is List<*> && value.all { it is String }) {
                value.take(MAX_LIST).map { cut(it as String) }
            } else {
                Dropped
            }
        LogFieldType.SCALAR -> when {
            value is String -> cut(value)
            value == null || value is Boolean || isWhole(value) -> value
            else -> Dropped
        }
    }

    private fun StringBuilder.appendValue(value: Any?): StringBuilder = when (value) {
        null -> append("null")
        is Boolean -> append(if (value) "true" else "false")
        is String -> appendString(value)
        is List<*> -> {
            append('[')
            value.forEachIndexed { index, item ->
                if (index > 0) append(',')
                appendValue(item)
            }
            append(']')
        }
        else -> append(value.toString())
    }

    /**
     * Appends a JSON string: `"` and `\` escaped with a backslash, newline, carriage return and
     * tab as `\n`, `\r` and `\t`, other code points below U+0020 as `\u00xx` in lowercase hex,
     * and everything else raw (the file is UTF-8).
     */
    private fun StringBuilder.appendString(text: String): StringBuilder {
        append('"')
        for (ch in text) {
            when {
                ch == '"' -> append("\\\"")
                ch == '\\' -> append("\\\\")
                ch == '\n' -> append("\\n")
                ch == '\r' -> append("\\r")
                ch == '\t' -> append("\\t")
                ch.code < 0x20 -> append("\\u").append(ch.code.toString(16).padStart(4, '0'))
                else -> append(ch)
            }
        }
        append('"')
        return this
    }
}

/**
 * Formats the lines of one mission's log and counts them: `seq` starts at [firstSeq] (0 for a new
 * file) and goes up by one for every line written. Not thread safe; the store serializes access.
 */
class MissionLogWriter(val mission: String, firstSeq: Long = 0) {
    var seq: Long = firstSeq
        private set

    /** The next line for this entry stamped with [t], or null when nothing is written. */
    fun line(t: Long, kind: String, drone: String?, data: Map<String, Any?>): String? {
        val text = MissionLogFormat.line(mission, seq, t, kind, drone, data) ?: return null
        seq += 1
        return text
    }

    fun line(t: Long, entry: LogEntry): String? = line(t, entry.kind, entry.drone, entry.data)
}
