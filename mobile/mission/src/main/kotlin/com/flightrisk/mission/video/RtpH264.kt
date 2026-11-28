package com.flightrisk.mission.video

/** One H.264 NAL unit without a start code. [auEnd] is true when its last packet carried the RTP marker bit. */
class NalUnit(val data: ByteArray, val timestamp: Long, val auEnd: Boolean)

/** Drop counters of an [RtpH264] depacketizer. */
data class RtpCounters(
    val stapADropped: Int = 0,
    val fuADropped: Int = 0,
    val unsupportedDropped: Int = 0,
    val invalidDropped: Int = 0,
)

/**
 * RTP/H.264 depacketizer (RFC 3550 header, RFC 6184 payload) for MAVLink drone video on UDP port 5600 plus the
 * drone index. It handles single NAL unit packets and FU-A. STAP-A is dropped and counted; the other aggregation
 * and interleaved types are dropped as unsupported. Payload type and SSRC are not checked. Not thread safe: feed
 * it from one receive loop.
 */
class RtpH264 {
    var counters: RtpCounters = RtpCounters()
        private set

    private var fuBuffer: java.io.ByteArrayOutputStream? = null
    private var fuTimestamp = 0L
    private var fuNextSeq = 0
    private var fuPackets = 0

    /** Feeds one UDP datagram and returns the NAL units it completes (zero or one). */
    fun push(datagram: ByteArray, length: Int = datagram.size): List<NalUnit> {
        val packet = parse(datagram, length)
        if (packet == null) {
            counters = counters.copy(invalidDropped = counters.invalidDropped + 1)
            return emptyList()
        }
        val type = datagram[packet.start].toInt() and 0x1F
        if (type != FU_A) abandonFragment()
        return when (type) {
            in 1..23 -> listOf(NalUnit(datagram.copyOfRange(packet.start, packet.end), packet.timestamp, packet.marker))
            STAP_A -> {
                counters = counters.copy(stapADropped = counters.stapADropped + 1)
                emptyList()
            }
            FU_A -> fragment(datagram, packet)
            else -> {
                counters = counters.copy(unsupportedDropped = counters.unsupportedDropped + 1)
                emptyList()
            }
        }
    }

    /** Forgets any unfinished fragmented NAL, for example after a socket restart. Counts its packets as dropped. */
    fun reset() = abandonFragment()

    private fun fragment(d: ByteArray, p: Packet): List<NalUnit> {
        if (p.end - p.start < 2) {
            abandonFragment()
            drop(1)
            return emptyList()
        }
        val indicator = d[p.start].toInt() and 0xFF
        val header = d[p.start + 1].toInt() and 0xFF
        val start = header and 0x80 != 0
        val end = header and 0x40 != 0
        if (start) {
            abandonFragment()
            if (end) {
                drop(1)
                return emptyList()
            }
            val buffer = java.io.ByteArrayOutputStream()
            buffer.write((indicator and 0xE0) or (header and 0x1F))
            buffer.write(d, p.start + 2, p.end - p.start - 2)
            fuBuffer = buffer
            fuTimestamp = p.timestamp
            fuNextSeq = (p.seq + 1) and 0xFFFF
            fuPackets = 1
            return emptyList()
        }
        val buffer = fuBuffer
        if (buffer == null) {
            drop(1)
            return emptyList()
        }
        if (p.seq != fuNextSeq || p.timestamp != fuTimestamp) {
            abandonFragment()
            drop(1)
            return emptyList()
        }
        buffer.write(d, p.start + 2, p.end - p.start - 2)
        fuNextSeq = (p.seq + 1) and 0xFFFF
        fuPackets++
        if (!end) return emptyList()
        fuBuffer = null
        fuPackets = 0
        return listOf(NalUnit(buffer.toByteArray(), p.timestamp, p.marker))
    }

    private fun abandonFragment() {
        if (fuBuffer != null) drop(fuPackets)
        fuBuffer = null
        fuPackets = 0
    }

    private fun drop(n: Int) {
        counters = counters.copy(fuADropped = counters.fuADropped + n)
    }

    private class Packet(val start: Int, val end: Int, val seq: Int, val timestamp: Long, val marker: Boolean)

    private fun parse(d: ByteArray, length: Int): Packet? {
        val n = minOf(length, d.size)
        if (n < 12) return null
        val b0 = d[0].toInt() and 0xFF
        if (b0 ushr 6 != 2) return null
        var start = 12 + 4 * (b0 and 0x0F)
        if (b0 and 0x10 != 0) {
            if (start + 4 > n) return null
            val words = ((d[start + 2].toInt() and 0xFF) shl 8) or (d[start + 3].toInt() and 0xFF)
            start += 4 + 4 * words
        }
        var end = n
        if (b0 and 0x20 != 0) {
            val pad = d[n - 1].toInt() and 0xFF
            if (pad == 0 || pad > n - start) return null
            end -= pad
        }
        if (start >= end) return null
        val seq = ((d[2].toInt() and 0xFF) shl 8) or (d[3].toInt() and 0xFF)
        var ts = 0L
        for (i in 4..7) ts = (ts shl 8) or (d[i].toLong() and 0xFF)
        return Packet(start, end, seq, ts, d[1].toInt() and 0x80 != 0)
    }

    private companion object {
        const val STAP_A = 24
        const val FU_A = 28
    }
}
