package com.flightrisk.mission.diag

import java.security.SecureRandom
import java.util.concurrent.CancellationException
import java.util.concurrent.atomic.AtomicLong
import kotlin.coroutines.AbstractCoroutineContextElement
import kotlin.coroutines.CoroutineContext
import kotlinx.coroutines.ThreadContextElement
import kotlinx.coroutines.withContext
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive

// The diagnostics facade of the phone mission core (docs/design/phone-mission/diagnostics.md).
//
// Core and app code log only through [Diag]. A call costs one level check when its level is off:
// the fields lambda is inline and runs only when the record will be built. The facade stamps the
// record envelope and hands it to the installed [DiagPipeline]; the pipeline (task L3) scrubs,
// rate-limits, keeps the local ring and feeds the uploader. Nothing here blocks or throws.

/** Log levels, in increasing severity. A threshold lets a record through when its level is at least the threshold. */
enum class DiagLevel(val code: String) {
    DEBUG("d"),
    INFO("i"),
    ERROR("e"),
    ;

    /** True when a record at [level] passes this threshold. */
    fun allows(level: DiagLevel): Boolean = level.ordinal >= ordinal

    companion object {
        fun fromCode(code: String): DiagLevel? = entries.firstOrNull { it.code == code }
    }
}

/** The user's "Log detail" setting and the threshold each choice means. */
enum class DiagDetail(val wire: String, val threshold: DiagLevel) {
    ERRORS("errors", DiagLevel.ERROR),
    NORMAL("normal", DiagLevel.INFO),
    DETAILED("detailed", DiagLevel.DEBUG),
    ;

    companion object {
        fun fromWire(wire: String): DiagDetail? = entries.firstOrNull { it.wire == wire }
    }
}

/**
 * One diagnostics record before scrubbing. [f] holds the raw fields: strings, numbers, booleans,
 * nulls, lists, string-keyed maps and byte arrays (which the scrubber always redacts).
 */
data class DiagRecord(
    val ts: Long,
    val lvl: DiagLevel,
    val ev: String,
    val cid: String?,
    val seq: Long,
    val sess: String,
    val app: String,
    val plat: String,
    val f: Map<String, Any?>,
    val v: Int = 1,
) {
    /** The record as compact JSON with sorted keys, the shape of the local ring and the uploads. */
    fun toJson(): String = toJsonElement().toString()

    fun toJsonElement(): JsonObject = JsonObject(
        sortedMapOf(
            "app" to JsonPrimitive(app),
            "cid" to (cid?.let { JsonPrimitive(it) } ?: JsonNull),
            "ev" to JsonPrimitive(ev),
            "f" to DiagJson.element(f),
            "lvl" to JsonPrimitive(lvl.code),
            "plat" to JsonPrimitive(plat),
            "seq" to JsonPrimitive(seq),
            "sess" to JsonPrimitive(sess),
            "ts" to JsonPrimitive(ts),
            "v" to JsonPrimitive(v),
        ),
    )
}

/** Converts raw field values to JSON. Unknown types and byte arrays never pass through as data. */
object DiagJson {
    const val BINARY = "[redacted:binary]"

    fun element(value: Any?): JsonElement = when (value) {
        null -> JsonNull
        is String -> JsonPrimitive(value)
        is Boolean -> JsonPrimitive(value)
        is Double -> if (value.isFinite()) JsonPrimitive(value) else JsonNull
        is Float -> if (value.isFinite()) JsonPrimitive(value.toDouble()) else JsonNull
        is Number -> JsonPrimitive(value.toLong())
        is Map<*, *> -> JsonObject(value.entries.associate { (k, v) -> k.toString() to element(v) }.toSortedMap())
        is List<*> -> JsonArray(value.map { element(it) })
        is Array<*> -> JsonArray(value.map { element(it) })
        else -> JsonPrimitive(BINARY)
    }
}

/** Where records go once the facade has built them. Implementations never block the caller. */
fun interface DiagPipeline {
    fun submit(record: DiagRecord)

    companion object {
        /** Drops everything. Installed until the app installs a real pipeline. */
        val NONE: DiagPipeline = DiagPipeline { }
    }
}

/** A pipeline that keeps every record in memory, for tests on any module. */
class InMemoryDiagPipeline : DiagPipeline {
    private val lock = Any()
    private val list = ArrayList<DiagRecord>()

    override fun submit(record: DiagRecord) {
        synchronized(lock) { list.add(record) }
    }

    val records: List<DiagRecord> get() = synchronized(lock) { list.toList() }

    fun events(): List<String> = records.map { it.ev }

    fun clear() = synchronized(lock) { list.clear() }
}

/** Wall and monotonic time. Tests inject a fake. */
interface DiagClock {
    fun nowMs(): Long

    fun monoNanos(): Long

    companion object {
        val SYSTEM: DiagClock = object : DiagClock {
            override fun nowMs(): Long = System.currentTimeMillis()

            override fun monoNanos(): Long = System.nanoTime()
        }
    }
}

/** What the facade stamps on every record. */
data class DiagConfig(
    val app: String,
    val plat: String = "android",
    /** Random per launch. */
    val session: String = DiagIds.newId(),
    /** Class-name prefixes of app frames kept in error stacks. */
    val appPackages: List<String> = listOf("com.flightrisk."),
)

/** Random ids: 64 bits as 16 lowercase hex characters. */
object DiagIds {
    private val random = SecureRandom()

    fun newId(next: () -> Long = { random.nextLong() }): String = "%016x".format(next())

    fun isValid(id: String): Boolean = id.length == 16 && id.all { it in '0'..'9' || it in 'a'..'f' }
}

/**
 * The correlation id of the enclosing [Diag.action], carried through coroutines. It also sets a
 * thread local on every resumption, so plain functions called inside the action see it.
 */
class DiagCorrelation(val cid: String) :
    AbstractCoroutineContextElement(Key),
    ThreadContextElement<String?> {
    companion object Key : CoroutineContext.Key<DiagCorrelation>

    override fun updateThreadContext(context: CoroutineContext): String? {
        val old = Diag.currentCidLocal.get()
        Diag.currentCidLocal.set(cid)
        return old
    }

    override fun restoreThreadContext(context: CoroutineContext, oldState: String?) {
        Diag.currentCidLocal.set(oldState)
    }
}

/** Event names from tests/fixtures/diag/events.json. A test keeps the two lists equal. */
object DiagEvent {
    const val UI_ACTION = "ui.action"
    const val FN_ENTER = "fn.enter"
    const val FN_EXIT = "fn.exit"
    const val MACHINE_TRANSITION = "machine.transition"
    const val MISSION_STATE = "mission.state"
    const val MISSION_START = "mission.start"
    const val MISSION_END = "mission.end"
    const val MISSION_LAND_ALL = "mission.land_all"
    const val PREFLIGHT_RESULT = "preflight.result"
    const val ALERT = "alert"
    const val DRONE_TX = "drone.tx"
    const val DRONE_RX = "drone.rx"
    const val LINK_LOST = "link.lost"
    const val LINK_RESTORED = "link.restored"
    const val TIMER_START = "timer.start"
    const val TIMER_FIRE = "timer.fire"
    const val TIMER_CANCEL = "timer.cancel"
    const val RETRY = "retry"
    const val NET_CHANGE = "net.change"
    const val ERROR = "error"
    const val REFUSAL = "refusal"
    const val FAILSAFE = "failsafe"
    const val DIAG_DROPPED = "diag.dropped"
    const val DIAG_UPLOAD = "diag.upload"
    const val DIAG_CONSENT = "diag.consent"
    const val DIAG_LEVEL = "diag.level"

    val ALL: Set<String> = setOf(
        UI_ACTION, FN_ENTER, FN_EXIT, MACHINE_TRANSITION, MISSION_STATE, MISSION_START, MISSION_END,
        MISSION_LAND_ALL, PREFLIGHT_RESULT, ALERT, DRONE_TX, DRONE_RX, LINK_LOST, LINK_RESTORED,
        TIMER_START, TIMER_FIRE, TIMER_CANCEL, RETRY, NET_CHANGE, ERROR, REFUSAL, FAILSAFE,
        DIAG_DROPPED, DIAG_UPLOAD, DIAG_CONSENT, DIAG_LEVEL,
    )
}

/** The logging facade. Install a pipeline once at startup; until then every call is a no-op. */
object Diag {
    /** The threshold, or null when diagnostics are not installed (every call then costs one read). */
    @Volatile
    @PublishedApi
    internal var gate: DiagLevel? = null

    @Volatile
    private var pipeline: DiagPipeline = DiagPipeline.NONE

    @Volatile
    private var config: DiagConfig = DiagConfig(app = "unknown", session = "0000000000000000")

    @Volatile
    private var clock: DiagClock = DiagClock.SYSTEM

    @Volatile
    private var nextId: () -> Long = { SecureRandom().nextLong() }

    private val seq = AtomicLong(0)
    private val fieldErrorCount = AtomicLong(0)

    internal val currentCidLocal = ThreadLocal<String?>()

    /** Number of fields lambdas that threw; their records were logged with no fields. */
    val fieldErrors: Long get() = fieldErrorCount.get()

    /** Starts logging into [pipeline] at [threshold]. Calling it again replaces everything and restarts [DiagRecord.seq]. */
    fun install(
        pipeline: DiagPipeline,
        config: DiagConfig,
        threshold: DiagLevel = DiagLevel.INFO,
        clock: DiagClock = DiagClock.SYSTEM,
        random: () -> Long = SecureRandom()::nextLong,
    ) {
        gate = null
        this.pipeline = pipeline
        this.config = config
        this.clock = clock
        this.nextId = random
        seq.set(0)
        fieldErrorCount.set(0)
        gate = threshold
    }

    /** Stops logging. Used by tests and by "delete local data" before the pipeline is rebuilt. */
    fun uninstall() {
        gate = null
        pipeline = DiagPipeline.NONE
    }

    /** The current threshold, or null when not installed. */
    val threshold: DiagLevel? get() = gate

    /** Changes the threshold, for the detail setting. Ignored when not installed. */
    fun setThreshold(level: DiagLevel) {
        if (gate != null) gate = level
    }

    fun isOn(level: DiagLevel): Boolean = gate?.allows(level) == true

    /** The correlation id of the enclosing action on this thread or coroutine, or null. */
    fun currentCid(): String? = currentCidLocal.get()

    inline fun d(event: String, fields: () -> Map<String, Any?> = { emptyMap() }) {
        if (isOn(DiagLevel.DEBUG)) emit(DiagLevel.DEBUG, event, safeFields(fields))
    }

    inline fun i(event: String, fields: () -> Map<String, Any?> = { emptyMap() }) {
        if (isOn(DiagLevel.INFO)) emit(DiagLevel.INFO, event, safeFields(fields))
    }

    inline fun e(event: String, fields: () -> Map<String, Any?> = { emptyMap() }) {
        if (isOn(DiagLevel.ERROR)) emit(DiagLevel.ERROR, event, safeFields(fields))
    }

    /** Logs [error] as an `error` record (type, message and app frames) plus [fields]. */
    inline fun e(error: Throwable, fields: () -> Map<String, Any?> = { emptyMap() }) {
        if (isOn(DiagLevel.ERROR)) emit(DiagLevel.ERROR, DiagEvent.ERROR, errorFields(error) + safeFields(fields))
    }

    /** Logs `fn.enter` and `fn.exit` around [block] when debug is on; otherwise only runs it. */
    inline fun <T> trace(fn: String, block: () -> T): T {
        if (!isOn(DiagLevel.DEBUG)) return block()
        emit(DiagLevel.DEBUG, DiagEvent.FN_ENTER, mapOf("fn" to fn))
        val start = monoNanos()
        try {
            val result = block()
            emit(DiagLevel.DEBUG, DiagEvent.FN_EXIT, exitFields(fn, start, "ok", null))
            return result
        } catch (t: Throwable) {
            val outcome = if (t is CancellationException) "cancelled" else "error"
            emit(DiagLevel.DEBUG, DiagEvent.FN_EXIT, exitFields(fn, start, outcome, t))
            throw t
        }
    }

    /**
     * Runs [block] as the user action [name]: a new correlation id stamps every record inside it,
     * child coroutines included, and `ui.action` start and end records carry the duration and the
     * outcome (ok, error or cancelled). The block's result or exception passes through unchanged.
     */
    suspend fun <T> action(name: String, block: suspend () -> T): T {
        if (gate == null) return block()
        val parent = currentCid()
        val cid = DiagIds.newId(nextId)
        return withContext(DiagCorrelation(cid)) { runAction(name, parent) { block() } }
    }

    /** [action] for code that is not suspending, such as a click handler. */
    fun <T> actionBlocking(name: String, block: () -> T): T {
        if (gate == null) return block()
        val parent = currentCid()
        val cid = DiagIds.newId(nextId)
        val old = currentCidLocal.get()
        currentCidLocal.set(cid)
        try {
            return runAction(name, parent, block)
        } finally {
            currentCidLocal.set(old)
        }
    }

    private inline fun <T> runAction(name: String, parent: String?, block: () -> T): T {
        val start = monoNanos()
        val startFields = LinkedHashMap<String, Any?>()
        startFields["name"] = name
        startFields["phase"] = "start"
        if (parent != null) startFields["parent_cid"] = parent
        i(DiagEvent.UI_ACTION) { startFields }
        try {
            val result = block()
            i(DiagEvent.UI_ACTION) { endFields(name, start, "ok", null) }
            return result
        } catch (t: Throwable) {
            val outcome = if (t is CancellationException) "cancelled" else "error"
            i(DiagEvent.UI_ACTION) { endFields(name, start, outcome, t) }
            throw t
        }
    }

    private fun endFields(name: String, start: Long, outcome: String, error: Throwable?): Map<String, Any?> {
        val f = LinkedHashMap<String, Any?>()
        f["name"] = name
        f["phase"] = "end"
        f["dur_ms"] = (monoNanos() - start) / 1_000_000
        f["outcome"] = outcome
        if (error != null && outcome == "error") f["error_type"] = error.javaClass.name
        return f
    }

    @PublishedApi
    internal fun exitFields(fn: String, start: Long, outcome: String, error: Throwable?): Map<String, Any?> {
        val f = LinkedHashMap<String, Any?>()
        f["fn"] = fn
        f["dur_ms"] = (monoNanos() - start) / 1_000_000
        f["outcome"] = outcome
        if (error != null && outcome == "error") f["error_type"] = error.javaClass.name
        return f
    }

    @PublishedApi
    internal fun monoNanos(): Long = clock.monoNanos()

    @PublishedApi
    internal inline fun safeFields(fields: () -> Map<String, Any?>): Map<String, Any?> =
        try {
            fields()
        } catch (t: Throwable) {
            fieldError()
            emptyMap()
        }

    @PublishedApi
    internal fun fieldError() {
        fieldErrorCount.incrementAndGet()
    }

    /** The `error` fields of [error]: type, message (with up to three causes) and app frames. */
    fun errorFields(error: Throwable): Map<String, Any?> {
        val msg = StringBuilder(error.message ?: "")
        var cause = error.cause
        var depth = 0
        while (cause != null && cause !== error && depth < 3) {
            msg.append(" | caused by ").append(cause.javaClass.name).append(": ").append(cause.message ?: "")
            cause = cause.cause
            depth++
        }
        return linkedMapOf("type" to error.javaClass.name, "msg" to msg.toString(), "stack" to appFrames(error))
    }

    /** Up to 30 frames whose class is in an app package, as `Class.method:line`; the first 3 frames when none is. */
    fun appFrames(error: Throwable): List<String> {
        val frames = error.stackTrace
        val prefixes = config.appPackages
        val app = frames.filter { f -> prefixes.any { f.className.startsWith(it) } }
        val chosen = if (app.isNotEmpty()) app.take(STACK_MAX_FRAMES) else frames.take(3)
        return chosen.map { "${it.className}.${it.methodName}:${it.lineNumber}" }
    }

    /** Builds the record and hands it to the pipeline. Never throws. */
    @PublishedApi
    internal fun emit(level: DiagLevel, event: String, fields: Map<String, Any?>) {
        try {
            val cfg = config
            pipeline.submit(
                DiagRecord(
                    ts = clock.nowMs(),
                    lvl = level,
                    ev = event,
                    cid = currentCidLocal.get(),
                    seq = seq.incrementAndGet(),
                    sess = cfg.session,
                    app = cfg.app,
                    plat = cfg.plat,
                    f = fields,
                ),
            )
        } catch (_: Throwable) {
            // Diagnostics must never break the app.
        }
    }

    const val STACK_MAX_FRAMES = 30
}

/** A batch the uploader hands to a sink: scrubbed records and the install's diagnostics id. */
class DiagBatch(
    val id: String,
    val records: List<DiagRecord>,
    val diagnosticsId: String,
) {
    /** The records as JSON Lines. */
    fun jsonLines(): String = records.joinToString(separator = "\n", postfix = "\n") { it.toJson() }
}

/** What a sink reports for one batch; the uploader turns it into the next send time. */
sealed interface SinkResult {
    /** Delivered, or handed to a vendor SDK that owns its own delivery. */
    data object Accepted : SinkResult

    /** Try again later: [status] is null for a network error; [retryAfter] is the raw header. */
    data class Retry(val status: Int?, val retryAfter: String? = null) : SinkResult

    /** Refused for good; the batch is dropped. */
    data class Rejected(val status: Int) : SinkResult
}

/** A log destination: Sentry, Firebase Crashlytics or Grafana Loki. Crash capture is installed by the sink when enabled. */
interface LogSink {
    val name: String

    suspend fun accept(batch: DiagBatch): SinkResult

    suspend fun flush()

    /** Stops the sink; with [purge], deletes whatever the sink or its SDK still holds on disk. */
    suspend fun disable(purge: Boolean)

    /** Starts the sink after consent. Sinks that start in their constructor need nothing here. */
    suspend fun enable() {}
}

/** An HTTPS request a sink wants sent, such as a Loki push. */
class DiagPostRequest(
    val url: String,
    val headers: Map<String, String>,
    val body: ByteArray,
)

class DiagPostResponse(
    val status: Int,
    val headers: Map<String, String> = emptyMap(),
) {
    /** A header value by case-insensitive name. */
    fun header(name: String): String? = headers.entries.firstOrNull { it.key.equals(name, ignoreCase = true) }?.value
}

/** Sends one request. Throws an IOException on a network error; never follows redirects to another host. */
fun interface DiagPoster {
    suspend fun post(request: DiagPostRequest): DiagPostResponse
}
