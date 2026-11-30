package com.flightrisk.app.mission

import com.flightrisk.app.camera.StampedFrame
import com.flightrisk.mission.runtime.VideoSink
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicLong
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow

/** Turns the NAL units of one drone's video into pictures. The app's implementation wraps the MediaCodec decoder. */
interface NalDecoder {
    fun submit(nal: ByteArray)

    fun stop()

    companion object {
        /** A decoder that drops everything: used when the platform decoder cannot start. */
        val NONE: NalDecoder = object : NalDecoder {
            override fun submit(nal: ByteArray) = Unit

            override fun stop() = Unit
        }
    }
}

/**
 * The video of every drone the phone flies. It is the runner's [VideoSink]: each NAL unit goes to that drone's
 * decoder, and each decoded picture becomes the drone's newest frame. A search uses only these frames (never the
 * phone camera).
 *
 * [pipelineSource] hands the search pipeline the newest picture of any drone, with a sequence number that grows with
 * every picture, so the pipeline scores each one once. [lastSourceId] says which drone made the picture it was
 * handed last. A picture older than [maxAgeMs] is never handed out.
 */
class MissionFrameSource<T : Any>(
    private val clockMs: () -> Long,
    private val decoderFactory: (droneId: String, onFrame: (T) -> Unit) -> NalDecoder,
    private val maxAgeMs: Long = LIVE_MS,
) : VideoSink {
    private val decoders = ConcurrentHashMap<String, NalDecoder>()
    private val latest = ConcurrentHashMap<String, StampedFrame<T>>()
    private val flows = ConcurrentHashMap<String, MutableStateFlow<T?>>()
    private val sequence = AtomicLong(0)

    @Volatile private var newest: Pair<String, StampedFrame<T>>? = null

    @Volatile private var closed = false

    /** The drone that made the picture [pipelineSource] handed out last, or null before any. */
    @Volatile var lastSourceId: String? = null
        private set

    override fun onNal(droneId: String, nal: ByteArray, atMs: Long) {
        if (closed) return
        val decoder = decoders.getOrPut(droneId) {
            decoderFactory(droneId) { frame -> onFrame(droneId, frame) }
        }
        decoder.submit(nal)
    }

    private fun onFrame(id: String, frame: T) {
        if (closed) return
        val stamped = StampedFrame(frame, sequence.incrementAndGet(), clockMs())
        latest[id] = stamped
        newest = id to stamped
        flows.getOrPut(id) { MutableStateFlow(null) }.value = frame
    }

    /** The newest picture of drone [id], for its video tile. */
    fun frames(id: String): StateFlow<T?> = flows.getOrPut(id) { MutableStateFlow(null) }.asStateFlow()

    /** The drones whose newest picture is younger than the age limit. */
    fun liveDrones(): Set<String> {
        val now = clockMs()
        return latest.filterValues { now - it.arrivedAtMs <= maxAgeMs }.keys
    }

    /** The newest picture of any drone for the search pipeline, or null when none is fresh. */
    fun pipelineSource(): StampedFrame<T>? {
        val (id, frame) = newest ?: return null
        if (clockMs() - frame.arrivedAtMs > maxAgeMs) return null
        lastSourceId = id
        return frame
    }

    /** Stops the decoder of [id] and forgets its pictures. */
    fun drop(id: String) {
        decoders.remove(id)?.stop()
        latest.remove(id)
        flows[id]?.value = null
        if (newest?.first == id) newest = null
    }

    fun close() {
        closed = true
        decoders.values.forEach { runCatching { it.stop() } }
        decoders.clear()
        latest.clear()
        newest = null
        flows.values.forEach { it.value = null }
    }

    companion object {
        /** A drone's video counts as live while its newest picture is this young. */
        const val LIVE_MS = 2_000L
    }
}
