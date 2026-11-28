package com.flightrisk.app.video

import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.ImageFormat
import android.graphics.Rect
import android.graphics.YuvImage
import android.media.Image
import android.media.MediaCodec
import android.media.MediaFormat
import android.util.Log
import java.io.ByteArrayOutputStream
import java.util.concurrent.ConcurrentLinkedQueue

/**
 * Hardware H264 decoder: raw NAL units in, downscaled RGB [Bitmap] frames out.
 *
 * Extracted unchanged from the Tello frame source so that any video link can
 * reuse it. It owns the [MediaCodec] in ByteBuffer output mode (API 26
 * compatible), a bounded NAL queue and the decode thread. Callers split their
 * transport into NAL units (see [findNalStartCodes]), pass them to [submit],
 * and receive each decoded frame through [onFrame]. The callback owns the
 * bitmap it is given.
 *
 * @param nativeWidth  Stream width the codec is configured with.
 * @param nativeHeight Stream height the codec is configured with.
 * @param targetWidth  Output width for the vision pipeline.
 * @param targetHeight Output height for the vision pipeline.
 * @param tag          Log tag of the owning source.
 * @param onFrame      Called on the decode thread for each decoded frame.
 */
class H264Decoder(
    private val nativeWidth: Int,
    private val nativeHeight: Int,
    private val targetWidth: Int,
    private val targetHeight: Int,
    private val tag: String = "H264Decoder",
    private val onFrame: (Bitmap) -> Unit,
) {

    companion object {
        private const val DECODE_POLL_TIMEOUT_US = 10_000L // 10ms
        private const val IDLE_SLEEP_MS = 5L

        // NAL queue size cap (~4 seconds at 30fps)
        private const val MAX_QUEUE_SIZE = 120

        /**
         * Locate all 4-byte NAL start codes (0x00 0x00 0x00 0x01) in [data].
         */
        fun findNalStartCodes(data: ByteArray): List<Int> {
            val positions = mutableListOf<Int>()
            if (data.size < 4) return positions
            for (i in 0..data.size - 4) {
                if (data[i] == 0x00.toByte() &&
                    data[i + 1] == 0x00.toByte() &&
                    data[i + 2] == 0x00.toByte() &&
                    data[i + 3] == 0x01.toByte()
                ) {
                    positions.add(i)
                }
            }
            return positions
        }
    }

    /** Called when the codec reaches an illegal state and decoding has stopped. */
    @Volatile
    var onFatalError: (() -> Unit)? = null

    @Volatile
    private var isRunning = false
    private var codec: MediaCodec? = null
    private var decodeThread: Thread? = null
    private val nalQueue = ConcurrentLinkedQueue<ByteArray>()

    /** Create the codec and start the decode thread. Throws if the codec cannot start. */
    fun start() {
        if (isRunning) return
        try {
            val format = MediaFormat.createVideoFormat(
                MediaFormat.MIMETYPE_VIDEO_AVC,
                nativeWidth,
                nativeHeight,
            )
            codec = MediaCodec.createDecoderByType(MediaFormat.MIMETYPE_VIDEO_AVC).apply {
                configure(format, null, null, 0) // null surface = ByteBuffer mode
                start()
            }
            isRunning = true
            decodeThread = Thread(::decodeLoop, "$tag-decode").apply {
                isDaemon = true
                start()
            }
        } catch (e: Exception) {
            try { codec?.stop() } catch (_: Exception) {}
            try { codec?.release() } catch (_: Exception) {}
            codec = null
            isRunning = false
            throw e
        }
    }

    /** Queue one NAL unit, dropping the oldest when the queue is full. */
    fun submit(nal: ByteArray) {
        while (nalQueue.size > MAX_QUEUE_SIZE) {
            nalQueue.poll() // drop oldest to prevent unbounded growth
        }
        nalQueue.add(nal)
    }

    /** Stop decoding. The codec is released on a background thread. */
    fun stop() {
        isRunning = false
        decodeThread?.interrupt()
        val codecRef = codec
        val decThread = decodeThread
        Thread {
            decThread?.join(2000)
            try {
                codecRef?.stop()
                codecRef?.release()
            } catch (e: Exception) {
                Log.w(tag, "Error releasing codec: ${e.message}")
            }
        }.start()
        codec = null
        decodeThread = null
        nalQueue.clear()
    }

    /**
     * Dequeue raw packets, extract NAL units, feed to MediaCodec,
     * and deliver decoded frames.
     */
    private fun decodeLoop() {
        val bufferInfo = MediaCodec.BufferInfo()

        while (isRunning) {
            val decoder = codec ?: break
            var didWork = false

            // --- Feed input ---
            val data = nalQueue.poll()
            if (data != null) {
                didWork = true
                try {
                    feedNalUnits(decoder, data)
                } catch (e: Exception) {
                    Log.e(tag, "Error feeding NAL units: ${e.message}")
                }
            }

            // --- Drain output ---
            try {
                val outputIndex = decoder.dequeueOutputBuffer(bufferInfo, DECODE_POLL_TIMEOUT_US)
                when {
                    outputIndex >= 0 -> {
                        didWork = true
                        try {
                            val outputFormat = decoder.outputFormat
                            // Prefer Image API (API 21+) for device-independent
                            // color format handling; fall back to raw ByteBuffer
                            val image = decoder.getOutputImage(outputIndex)
                            val bitmap = if (image != null) {
                                imageToBitmap(image)
                            } else {
                                val outputBuffer = decoder.getOutputBuffer(outputIndex)
                                if (outputBuffer != null) {
                                    outputBufferToBitmap(outputBuffer, outputFormat)
                                } else null
                            }
                            bitmap?.let(onFrame)
                        } catch (e: Exception) {
                            Log.e(tag, "Frame conversion failed, skipping frame", e)
                        } finally {
                            decoder.releaseOutputBuffer(outputIndex, false)
                        }
                    }
                    outputIndex == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED -> {
                        Log.d(tag, "Output format changed: ${decoder.outputFormat}")
                    }
                    // INFO_TRY_AGAIN_LATER or INFO_OUTPUT_BUFFERS_CHANGED: no-op
                }
            } catch (e: MediaCodec.CodecException) {
                Log.e(tag, "MediaCodec error in decode loop", e)
            } catch (e: IllegalStateException) {
                Log.e(tag, "MediaCodec illegal state", e)
                onFatalError?.invoke() // Signal the owner to stop receiving too
                break
            }

            if (!didWork) {
                try {
                    Thread.sleep(IDLE_SLEEP_MS)
                } catch (_: InterruptedException) {
                    break
                }
            }
        }
        Log.d(tag, "Decode loop exited")
    }

    // -- NAL unit handling ----------------------------------------------------

    /**
     * Find NAL start codes in [data] and feed each NAL unit to the decoder.
     *
     * The Tello sends raw H264 NAL units. Each unit is prefixed with a
     * four-byte start code (0x00 0x00 0x00 0x01). If no start code is
     * found, the entire packet is submitted as-is (some packets contain
     * a single NAL without a leading start code).
     */
    private fun feedNalUnits(decoder: MediaCodec, data: ByteArray) {
        val startCodes = findNalStartCodes(data)

        if (startCodes.isEmpty()) {
            // No start code found; submit the whole packet
            submitToDecoder(decoder, data)
            return
        }

        for (i in startCodes.indices) {
            val start = startCodes[i]
            val end = if (i + 1 < startCodes.size) startCodes[i + 1] else data.size
            val nalUnit = data.copyOfRange(start, end)
            submitToDecoder(decoder, nalUnit)
        }
    }

    /**
     * Submit a single NAL unit to the decoder's input buffer.
     */
    private fun submitToDecoder(decoder: MediaCodec, nalUnit: ByteArray) {
        try {
            val inputIndex = decoder.dequeueInputBuffer(DECODE_POLL_TIMEOUT_US)
            if (inputIndex >= 0) {
                val inputBuffer = decoder.getInputBuffer(inputIndex) ?: return
                if (nalUnit.size > inputBuffer.remaining()) {
                    Log.w(tag, "NAL unit too large for input buffer: ${nalUnit.size} > ${inputBuffer.remaining()}, dropping")
                    decoder.queueInputBuffer(inputIndex, 0, 0, 0, 0) // return empty buffer
                    return
                }
                inputBuffer.clear()
                inputBuffer.put(nalUnit)
                decoder.queueInputBuffer(inputIndex, 0, nalUnit.size, 0, 0)
            }
        } catch (e: MediaCodec.CodecException) {
            Log.e(tag, "Error submitting NAL unit to decoder", e)
        } catch (e: Exception) {
            Log.e(tag, "Unexpected error in submitToDecoder: ${e.message}")
        }
    }

    // -- Frame conversion -----------------------------------------------------

    /**
     * Convert a decoded [Image] (from [MediaCodec.getOutputImage]) to an RGB
     * [Bitmap] and downscale to [targetWidth] x [targetHeight].
     *
     * The Image API normalizes plane access regardless of the underlying
     * color format (NV12, I420, etc.), avoiding hardcoded assumptions.
     */
    private fun imageToBitmap(image: Image): Bitmap? {
        val width = image.width
        val height = image.height
        val yPlane = image.planes[0]
        val uPlane = image.planes[1]
        val vPlane = image.planes[2]

        val yBuffer = yPlane.buffer
        val uBuffer = uPlane.buffer
        val vBuffer = vPlane.buffer

        val yRowStride = yPlane.rowStride
        val uvRowStride = uPlane.rowStride
        val uvPixelStride = uPlane.pixelStride

        val nv21Size = width * height + width * (height / 2)
        val nv21 = ByteArray(nv21Size)

        // Copy Y plane row by row (row stride may exceed width)
        var pos = 0
        for (row in 0 until height) {
            yBuffer.position(row * yRowStride)
            yBuffer.get(nv21, pos, width)
            pos += width
        }

        // Build NV21 chroma: V then U interleaved
        val uvHeight = height / 2
        val uvWidth = width / 2
        for (row in 0 until uvHeight) {
            for (col in 0 until uvWidth) {
                val uvIndex = row * uvRowStride + col * uvPixelStride
                nv21[pos++] = vBuffer.get(uvIndex) // V first for NV21
                nv21[pos++] = uBuffer.get(uvIndex) // then U
            }
        }

        val yuvImage = YuvImage(nv21, ImageFormat.NV21, width, height, null)
        val outputStream = ByteArrayOutputStream()
        yuvImage.compressToJpeg(Rect(0, 0, width, height), 90, outputStream)

        val jpegBytes = outputStream.toByteArray()
        val fullBitmap = BitmapFactory.decodeByteArray(jpegBytes, 0, jpegBytes.size) ?: return null

        val scaled = Bitmap.createScaledBitmap(fullBitmap, targetWidth, targetHeight, true)
        if (scaled !== fullBitmap) {
            fullBitmap.recycle()
        }
        return scaled
    }

    /**
     * Convert a decoded YUV output buffer to an RGB [Bitmap] and downscale
     * to [targetWidth] x [targetHeight].
     *
     * Fallback path when [MediaCodec.getOutputImage] returns null.
     * Uses [YuvImage] + JPEG compression.
     */
    private fun outputBufferToBitmap(buffer: java.nio.ByteBuffer, format: MediaFormat): Bitmap? {
        val width = format.getInteger(MediaFormat.KEY_WIDTH)
        val height = format.getInteger(MediaFormat.KEY_HEIGHT)
        val stride = if (format.containsKey(MediaFormat.KEY_STRIDE)) {
            format.getInteger(MediaFormat.KEY_STRIDE)
        } else {
            width
        }

        // Account for slice height (may be larger than height on some decoders)
        val sliceHeight = if (format.containsKey(MediaFormat.KEY_SLICE_HEIGHT)) {
            format.getInteger(MediaFormat.KEY_SLICE_HEIGHT).let { if (it > 0) it else height }
        } else {
            height
        }

        // MediaCodec outputs NV12 (COLOR_FormatYUV420SemiPlanar) by default.
        // YuvImage expects NV21 (VU interleaved), so swap U and V bytes.
        // Y plane occupies stride * sliceHeight bytes (includes padding rows)
        val yBufferSize = stride * sliceHeight
        val uvBufferSize = stride * (sliceHeight / 2)

        // Ensure buffer has enough data
        val bufferTotalSize = yBufferSize + uvBufferSize
        if (buffer.remaining() < bufferTotalSize) {
            // Fall back to actual remaining size
            val available = buffer.remaining()
            if (available < width * height) return null
            return outputBufferToBitmapFallback(buffer, width, height)
        }

        // Output NV21 array sized for actual image dimensions (no padding)
        val nv21YSize = stride * height
        val nv21UvSize = stride * (height / 2)
        val nv21Total = nv21YSize + nv21UvSize
        val nv21 = ByteArray(nv21Total)

        // Copy Y rows (skip padding between sliceHeight and height)
        val fullBuffer = ByteArray(bufferTotalSize)
        buffer.get(fullBuffer, 0, bufferTotalSize)

        System.arraycopy(fullBuffer, 0, nv21, 0, nv21YSize)

        // Copy UV rows from offset yBufferSize (after Y plane including padding)
        val uvSrcOffset = yBufferSize
        val uvCopySize = nv21UvSize.coerceAtMost(uvBufferSize)
        System.arraycopy(fullBuffer, uvSrcOffset, nv21, nv21YSize, uvCopySize)

        // NV12 -> NV21: swap U/V pairs in the chroma plane
        for (i in nv21YSize until nv21Total - 1 step 2) {
            val temp = nv21[i]
            nv21[i] = nv21[i + 1]
            nv21[i + 1] = temp
        }

        val yuvImage = YuvImage(nv21, ImageFormat.NV21, stride, height, null)
        val outputStream = ByteArrayOutputStream()
        yuvImage.compressToJpeg(Rect(0, 0, width, height), 90, outputStream)

        val jpegBytes = outputStream.toByteArray()
        val fullBitmap = BitmapFactory.decodeByteArray(jpegBytes, 0, jpegBytes.size) ?: return null

        // Downscale to target resolution
        val scaled = Bitmap.createScaledBitmap(fullBitmap, targetWidth, targetHeight, true)
        if (scaled !== fullBitmap) {
            fullBitmap.recycle()
        }

        return scaled
    }

    /**
     * Fallback YUV-to-Bitmap conversion when the buffer size doesn't match
     * the expected stride-based layout.
     */
    private fun outputBufferToBitmapFallback(
        buffer: java.nio.ByteBuffer,
        width: Int,
        height: Int,
    ): Bitmap? {
        val ySize = width * height
        val uvSize = width * height / 2
        val totalSize = ySize + uvSize
        if (buffer.remaining() < totalSize) return null

        val nv21 = ByteArray(totalSize)
        buffer.get(nv21, 0, totalSize)

        // NV12 -> NV21: swap U/V
        for (i in ySize until totalSize - 1 step 2) {
            val temp = nv21[i]
            nv21[i] = nv21[i + 1]
            nv21[i + 1] = temp
        }

        val yuvImage = YuvImage(nv21, ImageFormat.NV21, width, height, null)
        val outputStream = ByteArrayOutputStream()
        yuvImage.compressToJpeg(Rect(0, 0, width, height), 90, outputStream)

        val jpegBytes = outputStream.toByteArray()
        val fullBitmap = BitmapFactory.decodeByteArray(jpegBytes, 0, jpegBytes.size) ?: return null

        val scaled = Bitmap.createScaledBitmap(fullBitmap, targetWidth, targetHeight, true)
        if (scaled !== fullBitmap) {
            fullBitmap.recycle()
        }

        return scaled
    }
}
