package com.flightrisk.mission.drone.mavlink

import com.divpundir.mavlink.api.MavMessage
import com.divpundir.mavlink.definitions.common.BatteryStatus
import com.divpundir.mavlink.definitions.common.CommandAck
import com.divpundir.mavlink.definitions.common.CommandLong
import com.divpundir.mavlink.definitions.common.ExtendedSysState
import com.divpundir.mavlink.definitions.common.GpsRawInt
import com.divpundir.mavlink.definitions.common.HomePosition as MavHomePosition
import com.divpundir.mavlink.definitions.common.MissionAck
import com.divpundir.mavlink.definitions.common.MissionCount
import com.divpundir.mavlink.definitions.common.MissionCurrent
import com.divpundir.mavlink.definitions.common.MissionItemInt
import com.divpundir.mavlink.definitions.common.MissionRequest
import com.divpundir.mavlink.definitions.common.MissionRequestInt
import com.divpundir.mavlink.definitions.common.ParamError
import com.divpundir.mavlink.definitions.common.ParamRequestRead
import com.divpundir.mavlink.definitions.common.ParamValue
import com.divpundir.mavlink.definitions.common.Statustext
import com.divpundir.mavlink.definitions.common.SysStatus
import com.divpundir.mavlink.definitions.minimal.Heartbeat
import com.divpundir.mavlink.definitions.standard.AutopilotVersion
import com.divpundir.mavlink.definitions.standard.GlobalPositionInt

/** One decoded MAVLink 2 frame of the client's message subset. */
class MavFrameIn(
    val sysid: Int,
    val compid: Int,
    val seq: Int,
    val msgid: Int,
    val message: MavMessage<*>,
)

/** The 20 messages of the client's subset (plan section 2.6 plus MISSION_REQUEST and PARAM_ERROR). */
object MavSubset {
    private class Spec(val name: String, val companion: MavMessage.MavCompanion<out MavMessage<*>>)

    private val specs: Map<Int, Spec> = listOf(
        Spec("HEARTBEAT", Heartbeat),
        Spec("SYS_STATUS", SysStatus),
        Spec("BATTERY_STATUS", BatteryStatus),
        Spec("GPS_RAW_INT", GpsRawInt),
        Spec("GLOBAL_POSITION_INT", GlobalPositionInt),
        Spec("HOME_POSITION", MavHomePosition),
        Spec("EXTENDED_SYS_STATE", ExtendedSysState),
        Spec("STATUSTEXT", Statustext),
        Spec("COMMAND_LONG", CommandLong),
        Spec("COMMAND_ACK", CommandAck),
        Spec("PARAM_REQUEST_READ", ParamRequestRead),
        Spec("PARAM_VALUE", ParamValue),
        Spec("PARAM_ERROR", ParamError),
        Spec("MISSION_COUNT", MissionCount),
        Spec("MISSION_REQUEST", MissionRequest),
        Spec("MISSION_REQUEST_INT", MissionRequestInt),
        Spec("MISSION_ITEM_INT", MissionItemInt),
        Spec("MISSION_ACK", MissionAck),
        Spec("MISSION_CURRENT", MissionCurrent),
        Spec("AUTOPILOT_VERSION", AutopilotVersion),
    ).associateBy { it.companion.id.toInt() }

    val names: List<String> get() = specs.values.map { it.name }

    fun isKnown(msgid: Int): Boolean = msgid in specs

    fun name(msgid: Int): String? = specs[msgid]?.name

    fun crcExtra(msgid: Int): Int? = specs[msgid]?.companion?.crcExtra?.toInt()?.and(0xFF)

    internal fun deserialize(msgid: Int, payload: ByteArray): MavMessage<*>? = specs[msgid]?.companion?.deserialize(payload)
}

/**
 * MAVLink 2 framing for the subset: encoding with trailing-zero truncation, and a decoder that checks the
 * checksum. Frames the client cannot accept (a bad checksum, a signed frame, an unknown incompat flag, a
 * message outside the subset, MAVLink 1) produce nothing, and the search resumes at the byte after the start
 * byte, so one bad frame never costs a good one.
 */
object MavCodec {
    const val STX_V2 = 0xFD
    private const val HEADER = 10
    private const val CRC = 2

    /** Payload size handed to a message deserializer. Longer than any known message, so a truncated payload is zero-filled. */
    private const val DESERIALIZE_SIZE = 255

    /** Encodes [message] as a MAVLink 2 frame with [sysid], [compid] and [seq] (low 8 bits). */
    fun encode(message: MavMessage<*>, sysid: Int, compid: Int, seq: Int): ByteArray {
        val companion = message.instanceCompanion
        val msgid = companion.id.toInt()
        val crcExtra = companion.crcExtra.toInt() and 0xFF
        val full = message.serializeV2()
        var len = full.size
        while (len > 1 && full[len - 1] == 0.toByte()) len--
        val out = ByteArray(HEADER + len + CRC)
        out[0] = STX_V2.toByte()
        out[1] = len.toByte()
        out[2] = 0
        out[3] = 0
        out[4] = seq.toByte()
        out[5] = sysid.toByte()
        out[6] = compid.toByte()
        out[7] = msgid.toByte()
        out[8] = (msgid shr 8).toByte()
        out[9] = (msgid shr 16).toByte()
        System.arraycopy(full, 0, out, HEADER, len)
        val crc = checksum(out, 1, HEADER - 1 + len, crcExtra)
        out[HEADER + len] = crc.toByte()
        out[HEADER + len + 1] = (crc shr 8).toByte()
        return out
    }

    internal fun checksum(bytes: ByteArray, offset: Int, length: Int, crcExtra: Int): Int {
        var crc = 0xFFFF
        for (i in offset until offset + length) crc = accumulate(crc, bytes[i].toInt() and 0xFF)
        return accumulate(crc, crcExtra and 0xFF)
    }

    /** One step of the MCRF4XX (CRC-16/X.25) checksum of MAVLink. */
    private fun accumulate(crc: Int, byte: Int): Int {
        var tmp = byte xor (crc and 0xFF)
        tmp = (tmp xor (tmp shl 4)) and 0xFF
        return ((crc shr 8) xor (tmp shl 8) xor (tmp shl 3) xor (tmp shr 4)) and 0xFFFF
    }

    /**
     * A frame parser. In [streaming] mode (TCP) an incomplete frame at the end of the buffer waits for more
     * bytes; otherwise (UDP, one datagram per call) it is dropped.
     */
    class Parser(private val streaming: Boolean) {
        private var pending = ByteArray(0)

        /** Drops the bytes held back for the next call. */
        fun reset() {
            pending = ByteArray(0)
        }

        /** Decodes the frames in [bytes] (after any bytes held back from the last call). */
        fun feed(bytes: ByteArray, length: Int = bytes.size): List<MavFrameIn> {
            val buf = if (pending.isEmpty()) bytes.copyOf(length) else pending + bytes.copyOf(length)
            val frames = ArrayList<MavFrameIn>(2)
            var i = 0
            val n = buf.size
            while (i < n) {
                if ((buf[i].toInt() and 0xFF) != STX_V2) {
                    i++
                    continue
                }
                if (n - i < HEADER + CRC) {
                    break
                }
                val len = buf[i + 1].toInt() and 0xFF
                val incompat = buf[i + 2].toInt() and 0xFF
                if (incompat != 0) {
                    i++
                    continue
                }
                val total = HEADER + len + CRC
                if (i + total > n) {
                    if (streaming) break
                    i++
                    continue
                }
                val msgid = (buf[i + 7].toInt() and 0xFF) or ((buf[i + 8].toInt() and 0xFF) shl 8) or
                    ((buf[i + 9].toInt() and 0xFF) shl 16)
                val crcExtra = MavSubset.crcExtra(msgid)
                if (crcExtra == null) {
                    i++
                    continue
                }
                val expected = checksum(buf, i + 1, HEADER - 1 + len, crcExtra)
                val got = (buf[i + HEADER + len].toInt() and 0xFF) or ((buf[i + HEADER + len + 1].toInt() and 0xFF) shl 8)
                if (expected != got) {
                    i++
                    continue
                }
                val payload = buf.copyOfRange(i + HEADER, i + HEADER + len)
                val message = try {
                    MavSubset.deserialize(msgid, payload.copyOf(maxOf(len, DESERIALIZE_SIZE)))
                } catch (_: Throwable) {
                    null
                }
                if (message != null) {
                    frames.add(
                        MavFrameIn(
                            sysid = buf[i + 5].toInt() and 0xFF,
                            compid = buf[i + 6].toInt() and 0xFF,
                            seq = buf[i + 4].toInt() and 0xFF,
                            msgid = msgid,
                            message = message,
                        ),
                    )
                }
                i += total
            }
            pending = if (streaming && i < n) {
                // Keep a possible partial frame, but never an unbounded run of bytes.
                val rest = buf.copyOfRange(i, n)
                if (rest.size > MAX_PENDING) ByteArray(0) else rest
            } else {
                ByteArray(0)
            }
            return frames
        }

        private companion object {
            const val MAX_PENDING = 2 * (HEADER + 255 + CRC)
        }
    }
}
