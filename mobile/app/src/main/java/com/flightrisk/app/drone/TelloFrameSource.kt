package com.flightrisk.app.drone

import android.graphics.Bitmap
import android.util.Log
import com.flightrisk.app.camera.FrameSource
import com.flightrisk.app.camera.LatestFrameSlot
import com.flightrisk.app.camera.StampedFrame
import com.flightrisk.app.config.DroneConfig
import com.flightrisk.app.video.H264Decoder
import java.io.ByteArrayOutputStream
import java.io.IOException
import java.net.DatagramPacket
import java.net.DatagramSocket
import java.net.SocketTimeoutException
import java.util.concurrent.locks.ReentrantLock
import kotlin.concurrent.withLock

/**
 * [FrameSource] that receives and decodes the Tello's H264 video stream.
 *
 * The Tello streams H264 at 960x720 over UDP port 11111. This class
 * receives raw NAL units, feeds them to a [MediaCodec] hardware decoder
 * in ByteBuffer output mode (for API 26 compatibility), converts the
 * decoded YUV frames to RGB [Bitmap], and downscales to the pipeline
 * target resolution (640x480 by default).
 *
 * Frozen-frame detection mirrors the Python implementation in
 * `flightrisk/drone/tello.py`: a hash of center pixels is compared
 * across consecutive frames, and [onStreamFrozen] fires when the
 * count exceeds [frozenFrameThreshold].
 *
 * @param config       Drone configuration (provides video port).
 * @param nativeWidth  Tello native stream width (960).
 * @param nativeHeight Tello native stream height (720).
 * @param targetWidth  Desired output width for the vision pipeline.
 * @param targetHeight Desired output height for the vision pipeline.
 */
class TelloFrameSource(
    private val config: DroneConfig,
    private val nativeWidth: Int = 960,
    private val nativeHeight: Int = 720,
    private val targetWidth: Int = 640,
    private val targetHeight: Int = 480,
) : FrameSource {

    companion object {
        private const val TAG = "TelloFrameSource"
        private const val UDP_BUFFER_SIZE = 2048
        private const val SOCKET_TIMEOUT_MS = 2000
    }

    // Thread-safe latest frame
    private val lock = ReentrantLock()
    private val latestSlot = LatestFrameSlot<Bitmap>(System::currentTimeMillis)
    private var frameCallback: ((Bitmap) -> Unit)? = null
    @Volatile
    private var isRunning = false

    /** Set by DroneManager to handle frozen-stream recovery. */
    var onStreamFrozen: (() -> Unit)? = null

    // H264 decoder (shared component)
    private var decoder: H264Decoder? = null

    // UDP receiver
    private var udpSocket: DatagramSocket? = null
    private var receiveThread: Thread? = null

    // NAL reassembly across UDP packet boundaries
    private val maxAccumulatorSize = 512 * 1024 // 512KB
    private val nalAccumulator = ByteArrayOutputStream(65536)
    @Volatile
    private var seenFirstStartCode = false

    // Frozen frame tracking
    private var lastFrameHash: Long = 0
    private var frozenFrameCount = 0
    private val frozenFrameThreshold = 100

    // -- FrameSource interface ------------------------------------------------

    override fun start() {
        if (isRunning) return

        try {
            // UDP socket
            udpSocket = DatagramSocket(config.telloVideoPort).apply {
                soTimeout = SOCKET_TIMEOUT_MS
            }

            // MediaCodec H264 decoder in ByteBuffer output mode
            decoder = H264Decoder(
                nativeWidth, nativeHeight, targetWidth, targetHeight, TAG, ::handleDecodedFrame,
            ).also {
                it.onFatalError = { isRunning = false } // Signal receiveLoop to stop too
                it.start()
            }

            // All resources created successfully
            isRunning = true

            // Receive thread (daemon)
            receiveThread = Thread(::receiveLoop, "TelloFrameSource-recv").apply {
                isDaemon = true
                start()
            }

            Log.i(TAG, "Started on UDP port ${config.telloVideoPort}")
        } catch (e: Exception) {
            // Cleanup any partially created resources
            decoder?.stop()
            decoder = null
            try { udpSocket?.close() } catch (_: Exception) {}
            udpSocket = null
            isRunning = false
            Log.e(TAG, "Failed to start: ${e.message}", e)
            throw e
        }
    }

    override fun stop() {
        if (!isRunning) return
        isRunning = false

        // Close socket to unblock receive thread
        try {
            udpSocket?.close()
        } catch (e: Exception) {
            Log.w(TAG, "Error closing UDP socket", e)
        }

        // Interrupt threads to speed up exit
        receiveThread?.interrupt()

        // The decoder releases its codec on a background thread
        decoder?.stop()

        lock.withLock {
            latestSlot.clear()?.recycle()
            frameCallback = null
        }

        decoder = null
        udpSocket = null
        receiveThread = null
        nalAccumulator.reset()
        seenFirstStartCode = false
        lastFrameHash = 0
        frozenFrameCount = 0

        Log.i(TAG, "TelloFrameSource stopped")
    }

    override fun getLatestFrame(): Bitmap? = getLatestStampedFrame()?.frame

    override fun getLatestStampedFrame(): StampedFrame<Bitmap>? {
        lock.withLock {
            val held = latestSlot.latest() ?: return null
            val copy = held.frame.copy(Bitmap.Config.ARGB_8888, false) ?: return null
            return StampedFrame(copy, held.sequence, held.arrivedAtMs)
        }
    }

    override fun setOnFrameCallback(callback: (Bitmap) -> Unit) {
        lock.withLock {
            frameCallback = callback
        }
    }

    // -- Internal threads -----------------------------------------------------

    /**
     * Receive UDP packets from the Tello and reassemble NAL units across
     * packet boundaries before enqueuing for decoding.
     *
     * H264 NAL units (especially IDR frames) can span multiple UDP packets.
     * We accumulate incoming bytes and split on NAL start codes
     * (0x00 0x00 0x00 0x01), emitting complete NAL units to the decode queue.
     */
    private fun receiveLoop() {
        val buffer = ByteArray(UDP_BUFFER_SIZE)
        val packet = DatagramPacket(buffer, buffer.size)

        while (isRunning) {
            try {
                packet.setLength(buffer.size) // Reset length before each receive
                udpSocket?.receive(packet) ?: break

                // Validate sender address to reject spoofed packets
                val expectedAddress = java.net.InetAddress.getByName(config.telloDefaultHost)
                if (packet.address != expectedAddress) {
                    continue
                }

                // Guard against unbounded accumulator growth
                if (nalAccumulator.size() > maxAccumulatorSize) {
                    Log.w(TAG, "NAL accumulator exceeded $maxAccumulatorSize bytes, resetting")
                    nalAccumulator.reset()
                    seenFirstStartCode = false
                }

                // Append received bytes to accumulator
                nalAccumulator.write(
                    packet.data, packet.offset, packet.length
                )

                // Scan accumulated buffer for NAL start codes
                val accumulated = nalAccumulator.toByteArray()
                val startCodes = H264Decoder.findNalStartCodes(accumulated)

                if (startCodes.isEmpty()) continue // keep accumulating

                if (!seenFirstStartCode) {
                    seenFirstStartCode = true
                    // Data before first start code is a partial NAL — discard it
                }

                // Emit complete NALs (each bounded by two consecutive start codes)
                for (i in 0 until startCodes.size - 1) {
                    decoder?.submit(accumulated.copyOfRange(startCodes[i], startCodes[i + 1]))
                }

                // Keep the last (potentially incomplete) NAL in the accumulator
                nalAccumulator.reset()
                val lastStart = startCodes.last()
                nalAccumulator.write(accumulated, lastStart, accumulated.size - lastStart)
            } catch (_: SocketTimeoutException) {
                // Expected when no data arrives within timeout; loop continues
            } catch (_: IOException) {
                // Socket closed (normal shutdown) or network error
                if (isRunning) {
                    Log.w(TAG, "UDP receive error, exiting receive loop")
                }
                break
            }
        }
        Log.d(TAG, "Receive loop exited")
    }

    // -- Frozen frame detection -----------------------------------------------

    /**
     * Check for frozen frames and update [latestSlot] + invoke callback.
     */
    private fun handleDecodedFrame(bitmap: Bitmap) {
        val hash = computeFrameHash(bitmap)
        if (hash == lastFrameHash) {
            frozenFrameCount++
            if (frozenFrameCount >= frozenFrameThreshold) {
                Log.w(TAG, "Frozen frame detected ($frozenFrameCount identical)")
                onStreamFrozen?.invoke()
                frozenFrameCount = 0
                // Don't update latestSlot with a frozen frame
                bitmap.recycle()
                return
            }
        } else {
            frozenFrameCount = 0
        }
        lastFrameHash = hash

        var callback: ((Bitmap) -> Unit)? = null
        lock.withLock {
            latestSlot.put(bitmap)?.recycle()
            callback = frameCallback
        }
        // Give the callback a COPY so the consumer owns it independently.
        // TelloFrameSource owns latestSlot; the consumer owns the copy.
        val frameCopy = bitmap.copy(Bitmap.Config.ARGB_8888, false)
        callback?.invoke(frameCopy)
    }

    /**
     * Hash a small region of center pixels for frozen-frame detection.
     *
     * Mirrors the Python approach in `tello.py` which hashes a 10x10
     * block at the frame center.
     */
    private fun computeFrameHash(bitmap: Bitmap): Long {
        val blockSize = 8
        val cx = bitmap.width / 2
        val cy = bitmap.height / 2
        val left = (cx - blockSize / 2).coerceAtLeast(0)
        val top = (cy - blockSize / 2).coerceAtLeast(0)
        val right = (left + blockSize).coerceAtMost(bitmap.width)
        val bottom = (top + blockSize).coerceAtMost(bitmap.height)

        var hash = 17L
        for (y in top until bottom) {
            for (x in left until right) {
                hash = hash * 31 + bitmap.getPixel(x, y).toLong()
            }
        }
        return hash
    }
}
