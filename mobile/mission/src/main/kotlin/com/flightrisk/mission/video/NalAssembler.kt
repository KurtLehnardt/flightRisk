package com.flightrisk.mission.video

/**
 * Reassembles H.264 NAL units from the raw Annex B byte stream that a Tello sends on UDP port 11111.
 * One NAL unit can span several datagrams, and a start code (00 00 00 01) can itself be split across two.
 * Moved from the receive loop of the app's `TelloFrameSource`; the decoder stays in the app.
 *
 * Bytes before the first start code are a partial NAL unit and are dropped. A NAL unit is emitted, with its
 * start code, only once the next start code shows that it is complete. Not thread safe: feed it from one
 * receive loop.
 */
class NalAssembler(private val maxBytes: Int = DEFAULT_MAX_BYTES) {
    private var buffer = ByteArray(INITIAL_CAPACITY)
    private var size = 0
    private var scanFrom = 0
    private val starts = ArrayList<Int>()

    /** How many times the accumulator grew past [maxBytes] and was reset. */
    var overflowResets: Int = 0
        private set

    /** Feeds [length] bytes of [data] from [offset] and returns the NAL units they complete. */
    fun push(data: ByteArray, offset: Int = 0, length: Int = data.size - offset): List<ByteArray> {
        require(offset >= 0 && length >= 0 && offset + length <= data.size) { "Range outside the array" }
        if (size > maxBytes) reset(overflow = true)
        ensureCapacity(size + length)
        System.arraycopy(data, offset, buffer, size, length)
        size += length
        scan()
        if (starts.isEmpty()) return emptyList()

        val out = ArrayList<ByteArray>(starts.size - 1)
        for (i in 0 until starts.size - 1) {
            out.add(buffer.copyOfRange(starts[i], starts[i + 1]))
        }
        // Keep the last, possibly incomplete, NAL unit; it starts at index 0 afterwards.
        val last = starts.last()
        System.arraycopy(buffer, last, buffer, 0, size - last)
        size -= last
        starts.clear()
        starts.add(0)
        scanFrom = START_CODE.size
        return out
    }

    /** Drops everything buffered. */
    fun reset() = reset(overflow = false)

    private fun reset(overflow: Boolean) {
        if (overflow) overflowResets++
        size = 0
        scanFrom = 0
        starts.clear()
    }

    private fun scan() {
        var i = scanFrom
        while (i <= size - START_CODE.size) {
            if (buffer[i] == 0.toByte() && buffer[i + 1] == 0.toByte() &&
                buffer[i + 2] == 0.toByte() && buffer[i + 3] == 1.toByte()
            ) {
                starts.add(i)
                i += START_CODE.size
            } else {
                i++
            }
        }
        // A start code may begin in the last three bytes and finish in the next datagram.
        scanFrom = maxOf(i, size - (START_CODE.size - 1)).coerceAtLeast(0)
    }

    private fun ensureCapacity(needed: Int) {
        if (needed <= buffer.size) return
        buffer = buffer.copyOf(maxOf(needed, buffer.size * 2))
    }

    companion object {
        const val DEFAULT_MAX_BYTES = 512 * 1024
        private const val INITIAL_CAPACITY = 8 * 1024
        private val START_CODE = byteArrayOf(0, 0, 0, 1)
    }
}
