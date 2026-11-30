package com.flightrisk.mission.drone.mavlink

import java.util.concurrent.atomic.AtomicBoolean
import kotlin.coroutines.resume
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.launch
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withTimeoutOrNull

/** Milliseconds on a monotonic clock. Tests inject their own. */
fun interface MavClock {
    fun nowMs(): Long

    companion object {
        val SYSTEM: MavClock = MavClock { System.nanoTime() / 1_000_000 }
    }
}

/**
 * The MAVLink client of one drone: [MavlinkEngine] driven by a [MavTransport] and a clock. The operations
 * suspend until the vehicle answers or the tries run out. An operation keeps running when its caller is
 * cancelled, so a Land that was sent is not abandoned half way.
 *
 * Call [close] when done; it stops the heartbeats, so the vehicle's GCS failsafe takes over.
 */
class MavlinkClient(
    droneId: String,
    private val transport: MavTransport,
    private val scope: CoroutineScope,
    private val clock: MavClock = MavClock.SYSTEM,
    config: MavConfig = MavConfig(),
    linkListener: ((Boolean) -> Unit)? = null,
) : AutoCloseable {
    private val lock = Any()
    private val wake = Channel<Unit>(Channel.CONFLATED)
    private val closed = AtomicBoolean(false)
    private val engine = MavlinkEngine(
        droneId = droneId,
        listenMode = transport.isListening,
        transmit = { frame -> transport.send(frame) },
        config = config,
        linkListener = linkListener,
    )
    private val parser = MavCodec.Parser(streaming = transport.isStream)
    private val jobs: List<Job>

    init {
        val reader = scope.launch {
            while (!closed.get()) {
                val bytes = transport.receive() ?: break
                val frames = parser.feed(bytes)
                if (frames.isEmpty()) continue
                synchronized(lock) {
                    val now = clock.nowMs()
                    for (frame in frames) engine.onFrame(frame, now)
                }
                wake.trySend(Unit)
            }
        }
        val ticker = scope.launch {
            while (!closed.get()) {
                val wait = synchronized(lock) {
                    val now = clock.nowMs()
                    engine.advance(now)
                    val next = engine.nextDeadline()
                    if (next == null) IDLE_WAIT_MS else (next - now).coerceIn(1, IDLE_WAIT_MS)
                }
                withTimeoutOrNull(wait) { wake.receive() }
            }
        }
        jobs = listOf(reader, ticker)
    }

    private suspend fun <T> run(start: (Long) -> MavOp<T>): MavOutcome<T> {
        if (closed.get()) return MavOutcome.Refused("closed")
        return suspendCancellableCoroutine { cont ->
            synchronized(lock) {
                val op = start(clock.nowMs())
                op.onComplete { result -> if (cont.isActive) cont.resume(result) }
            }
            wake.trySend(Unit)
        }
    }

    /** Waits for the vehicle's autopilot heartbeat; times out after [timeoutMs]. */
    suspend fun connect(timeoutMs: Long = DEFAULT_CONNECT_TIMEOUT_MS): MavOutcome<ConnectInfo> =
        run { now -> engine.connect(now, timeoutMs) }

    suspend fun requestStreams(): MavOutcome<StreamsResult> = run { engine.requestStreams(it) }

    suspend fun requestHome(): MavOutcome<HomePosition> = run { engine.requestHome(it) }

    suspend fun readVersion(): MavOutcome<AutopilotVersionInfo> = run { engine.readVersion(it) }

    suspend fun readParam(vararg names: String): MavOutcome<ParamReading> = run { engine.readParam(names.toList(), it) }

    suspend fun uploadMission(items: List<MissionItem>, home: HomePoint?): MavOutcome<Unit> =
        run { engine.uploadMission(items, home, it) }

    /** Hold mode, arm, MISSION_START: the uploaded mission takes off. */
    suspend fun start(): MavOutcome<Unit> = run { engine.start(it) }

    suspend fun hold(): MavOutcome<Unit> = run { engine.hold(it) }

    suspend fun resume(): MavOutcome<Unit> = run { engine.resume(it) }

    suspend fun returnHome(): MavOutcome<Unit> = run { engine.returnHome(it) }

    suspend fun land(): MavOutcome<Unit> = run { engine.land(it) }

    /** The raw telemetry now. */
    fun snapshot(): MavSnapshot = synchronized(lock) { engine.snapshot(clock.nowMs()) }

    /** The status texts received so far. */
    fun statusTexts(): List<StatusText> = synchronized(lock) { engine.statusTexts }

    override fun close() {
        if (!closed.compareAndSet(false, true)) return
        synchronized(lock) { engine.stopHeartbeats() }
        transport.close()
        wake.trySend(Unit)
        jobs.forEach { it.cancel() }
    }

    private companion object {
        const val IDLE_WAIT_MS = 100L
        const val DEFAULT_CONNECT_TIMEOUT_MS = 10_000L
    }
}
