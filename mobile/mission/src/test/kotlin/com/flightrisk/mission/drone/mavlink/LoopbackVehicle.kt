package com.flightrisk.mission.drone.mavlink

import com.flightrisk.mission.LoopbackGuard
import com.flightrisk.mission.net.NoOpDroneNetwork
import java.io.IOException
import java.net.DatagramPacket
import java.net.DatagramSocket
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.ServerSocket
import java.net.Socket
import java.net.SocketAddress
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.atomic.AtomicBoolean
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive

/**
 * A scripted ArduCopter or PX4 for tests, with no I/O: it answers the frames the client sends, the way the
 * transcripts say the autopilots answer. Faults are switches on the object. It speaks only the client's message
 * subset and is built from the golden layouts, not from the client's own encoder.
 */
class LoopbackVehicle(
    val autopilot: Autopilot,
    private val sysid: Int = 1,
    private val compid: Int = 1,
) {
    // ---- state ----
    @Volatile var customMode: Long = if (autopilot == Autopilot.ARDUPILOT) 0 else 196608
    @Volatile var armed = false
    @Volatile var home: Pair<Int, Int>? = Pair(406894000, -1117310000)
    val params = LinkedHashMap<String, Pair<Double, Int>>()
    val receivedItems = CopyOnWriteArrayList<List<Number>>()
    val receivedCommands = CopyOnWriteArrayList<Int>()
    val statusTexts = CopyOnWriteArrayList<String>()
    @Volatile var heartbeatsReceived = 0
    var lat = 406894000
    var lon = -1117310000
    var relAltMm = 0
    var batteryPct = 80

    // ---- faults ----
    /** Command numbers answered with this MAV_RESULT instead of being executed. */
    val refuse = HashMap<Int, Int>()

    /** Number of commands to leave unanswered. */
    @Volatile var ignoreCommands = 0

    /** Answers parameter reads of unknown names with PARAM_ERROR (ArduCopter 4.7); otherwise silence. */
    @Volatile var paramErrors = false

    /** MISSION_ACK result sent at the end of an upload (0 accepted). */
    @Volatile var missionAckResult = 0

    private var expectedCount = 0
    private var itemsSoFar = 0
    private var uploading = false
    private var missionTotal = 0

    private fun frame(name: String, vararg fields: Pair<String, Any>): ByteArray {
        val o = JsonObject(fields.associate { (k, v) -> k to json(v) })
        return LayoutEncoder.encode(name, o, sysid, compid, seq++ and 0xFF)
    }

    private var seq = 0

    private fun json(v: Any): JsonElement = when (v) {
        is Number -> JsonPrimitive(v)
        is String -> JsonPrimitive(v)
        is List<*> -> JsonArray(v.map { json(it!!) })
        else -> error("unsupported $v")
    }

    private fun baseMode() = 1 or (if (armed) 128 else 0)

    fun heartbeat(): ByteArray = frame(
        "HEARTBEAT",
        "type" to 2, "autopilot" to autopilot.id, "base_mode" to baseMode(), "custom_mode" to customMode,
        "system_status" to 4, "mavlink_version" to 3,
    )

    /** The telemetry frames a vehicle streams once the client asked for intervals. */
    fun telemetry(): List<ByteArray> = listOf(
        frame("GLOBAL_POSITION_INT", "time_boot_ms" to 1000, "lat" to lat, "lon" to lon, "alt" to 1_600_000, "relative_alt" to relAltMm, "hdg" to 9000),
        frame("SYS_STATUS", "voltage_battery" to 15800, "battery_remaining" to batteryPct),
        frame("GPS_RAW_INT", "fix_type" to 3, "lat" to lat, "lon" to lon, "satellites_visible" to 12),
        frame("EXTENDED_SYS_STATE", "landed_state" to if (relAltMm > 500) 2 else 1),
        frame("MISSION_CURRENT", "seq" to 0, "total" to missionTotal),
    )

    private fun ack(command: Int, result: Int) = frame("COMMAND_ACK", "command" to command, "result" to result, "target_system" to 255, "target_component" to 190)

    private fun modeFrom(p2: Int, p3: Int): Long = if (autopilot == Autopilot.ARDUPILOT) p2.toLong() else (p2.toLong() shl 16) or (p3.toLong() shl 24)

    private fun modeFor(role: ModeRole): Long = MavModes.table(autopilot).entries.first { it.value.role == role }.key

    private fun paramFrame(name: String): ByteArray? {
        val (value, type) = params[name] ?: return null
        val raw: Float = if (autopilot == Autopilot.PX4 && type != 9) {
            Float.fromBits(value.toInt())
        } else {
            value.toFloat()
        }
        return frame("PARAM_VALUE", "param_id" to name, "param_value" to raw.toDouble(), "param_type" to type, "param_count" to params.size, "param_index" to 65535)
    }

    /** Handles one frame from the client and returns the frames the vehicle answers with. */
    fun receive(bytes: ByteArray): List<ByteArray> {
        val out = ArrayList<ByteArray>()
        for (f in MavCodec.Parser(streaming = false).feed(bytes)) {
            when (val m = f.message) {
                is com.divpundir.mavlink.definitions.minimal.Heartbeat -> {
                    heartbeatsReceived++
                    out += heartbeat()
                }
                is com.divpundir.mavlink.definitions.common.CommandLong -> out += command(m)
                is com.divpundir.mavlink.definitions.common.ParamRequestRead -> out += paramRead(m.paramId.trimEnd('\u0000'))
                is com.divpundir.mavlink.definitions.common.MissionCount -> out += missionCount(m.count.toInt())
                is com.divpundir.mavlink.definitions.common.MissionItemInt -> out += missionItem(m)
                else -> Unit
            }
        }
        return out
    }

    private fun paramRead(name: String): List<ByteArray> {
        paramFrame(name)?.let { return listOf(it) }
        return if (paramErrors) {
            listOf(frame("PARAM_ERROR", "target_system" to 255, "target_component" to 190, "param_id" to name, "param_index" to -1, "error" to 1))
        } else {
            emptyList()
        }
    }

    private fun missionCount(count: Int): List<ByteArray> {
        if (missionAckResult != 0) return listOf(frame("MISSION_ACK", "target_system" to 255, "target_component" to 190, "type" to missionAckResult))
        expectedCount = count
        itemsSoFar = 0
        uploading = true
        receivedItems.clear()
        return listOf(request(0))
    }

    private fun request(seq: Int): ByteArray {
        val name = if (autopilot == Autopilot.ARDUPILOT) "MISSION_REQUEST" else "MISSION_REQUEST_INT"
        return frame(name, "target_system" to 255, "target_component" to 190, "seq" to seq)
    }

    private fun missionItem(m: com.divpundir.mavlink.definitions.common.MissionItemInt): List<ByteArray> {
        if (!uploading) return emptyList()
        val seq = m.seq.toInt()
        if (seq != itemsSoFar) return listOf(request(itemsSoFar))
        receivedItems.add(listOf(seq, m.frame.value.toInt(), m.command.value.toInt(), m.x, m.y, m.z, m.param4))
        itemsSoFar++
        if (itemsSoFar < expectedCount) return listOf(request(itemsSoFar))
        uploading = false
        missionTotal = expectedCount
        return listOf(frame("MISSION_ACK", "target_system" to 255, "target_component" to 190, "type" to 0))
    }

    private fun command(m: com.divpundir.mavlink.definitions.common.CommandLong): List<ByteArray> {
        if (m.targetSystem.toInt() != sysid) return emptyList()
        val cmd = m.command.value.toInt()
        receivedCommands.add(cmd)
        if (ignoreCommands > 0) {
            ignoreCommands--
            return emptyList()
        }
        refuse[cmd]?.let { return listOf(ack(cmd, it)) }
        val p1 = m.param1
        val p2 = m.param2
        val p3 = m.param3
        return when (cmd) {
            MavIds.CMD_SET_MESSAGE_INTERVAL -> listOf(ack(cmd, 0))
            MavIds.CMD_REQUEST_MESSAGE -> requestMessage(cmd, p1.toInt())
            MavIds.CMD_DO_SET_MODE -> {
                customMode = modeFrom(p2.toInt(), p3.toInt())
                listOf(ack(cmd, 0))
            }
            MavIds.CMD_COMPONENT_ARM_DISARM -> {
                armed = p1 == 1f
                listOf(ack(cmd, 0))
            }
            MavIds.CMD_MISSION_START -> {
                if (!armed) {
                    listOf(ack(cmd, 2))
                } else {
                    customMode = modeFor(ModeRole.MISSION)
                    listOf(ack(cmd, 0))
                }
            }
            MavIds.CMD_NAV_RETURN_TO_LAUNCH -> {
                customMode = modeFor(ModeRole.RETURN)
                listOf(ack(cmd, 0))
            }
            MavIds.CMD_NAV_LAND -> {
                customMode = modeFor(ModeRole.LAND)
                listOf(ack(cmd, 0))
            }
            else -> listOf(ack(cmd, 3))
        }
    }

    private fun requestMessage(cmd: Int, msgid: Int): List<ByteArray> = when (msgid) {
        MavIds.MSG_HOME_POSITION -> {
            val h = home
            if (h == null) {
                listOf(ack(cmd, if (autopilot == Autopilot.PX4) 2 else 0))
            } else {
                val homeFrame = frame("HOME_POSITION", "latitude" to h.first, "longitude" to h.second, "altitude" to 1_600_000, "q" to listOf(1.0, 0.0, 0.0, 0.0))
                if (autopilot == Autopilot.PX4) listOf(homeFrame, ack(cmd, 0)) else listOf(ack(cmd, 0), homeFrame)
            }
        }
        MavIds.MSG_AUTOPILOT_VERSION -> {
            val version = if (autopilot == Autopilot.PX4) 17891583L else 67503103L
            listOf(ack(cmd, 0), frame("AUTOPILOT_VERSION", "capabilities" to 65007, "flight_sw_version" to version))
        }
        else -> listOf(ack(cmd, 3))
    }
}

/** Serves a [LoopbackVehicle] over UDP on 127.0.0.1. Test only: every address goes through the loopback guard. */
class UdpLoopbackServer(private val vehicle: LoopbackVehicle) : AutoCloseable {
    private val socket: DatagramSocket = NoOpDroneNetwork.openDatagramSocket().also {
        it.bind(InetSocketAddress(InetAddress.getByName(LoopbackGuard.require("127.0.0.1")), 0))
    }
    private val closed = AtomicBoolean(false)

    @Volatile
    private var peer: SocketAddress? = null

    val port: Int get() = socket.localPort

    private val thread = Thread({
        val buf = ByteArray(2048)
        val packet = DatagramPacket(buf, buf.size)
        while (!closed.get()) {
            try {
                packet.length = buf.size
                socket.receive(packet)
            } catch (_: IOException) {
                break
            }
            peer = packet.socketAddress
            for (reply in vehicle.receive(buf.copyOf(packet.length))) sendTo(peer, reply)
        }
    }, "loopback-vehicle-udp").apply { isDaemon = true; start() }

    private fun sendTo(to: SocketAddress?, bytes: ByteArray) {
        if (to == null || closed.get()) return
        try {
            socket.send(DatagramPacket(bytes, bytes.size, to))
        } catch (_: IOException) {
        }
    }

    /** Sends the vehicle's heartbeat and telemetry to the client's address (the client must have written once, or [sendTo] a port). */
    fun pushTelemetry() {
        sendTo(peer, vehicle.heartbeat())
        for (f in vehicle.telemetry()) sendTo(peer, f)
    }

    /** Speaks first to a client that is listening on [clientPort] (listen mode). */
    fun speakTo(clientPort: Int) {
        peer = InetSocketAddress(InetAddress.getByName(LoopbackGuard.require("127.0.0.1")), clientPort)
        sendTo(peer, vehicle.heartbeat())
    }

    override fun close() {
        closed.set(true)
        socket.close()
        thread.join(1000)
    }
}

/** Serves a [LoopbackVehicle] over TCP on 127.0.0.1, one client at a time. */
class TcpLoopbackServer(private val vehicle: LoopbackVehicle) : AutoCloseable {
    private val server = ServerSocket(0, 1, InetAddress.getByName(LoopbackGuard.require("127.0.0.1")))
    private val closed = AtomicBoolean(false)

    @Volatile
    private var client: Socket? = null

    val port: Int get() = server.localPort

    private val thread = Thread({
        try {
            val s = server.accept()
            client = s
            val input = s.getInputStream()
            val buf = ByteArray(512)
            val parser = MavCodec.Parser(streaming = true)
            while (!closed.get()) {
                val n = input.read(buf)
                if (n < 0) break
                // The vehicle sees whole frames, so feed each decoded frame back through its own entry point.
                for (frame in parser.feed(buf, n)) {
                    val bytes = MavCodec.encode(frame.message, frame.sysid, frame.compid, frame.seq)
                    for (reply in vehicle.receive(bytes)) write(reply)
                }
            }
        } catch (_: IOException) {
        }
    }, "loopback-vehicle-tcp").apply { isDaemon = true; start() }

    private fun write(bytes: ByteArray) {
        val s = client ?: return
        synchronized(this) {
            try {
                s.getOutputStream().write(bytes)
                s.getOutputStream().flush()
            } catch (_: IOException) {
            }
        }
    }

    fun pushTelemetry() {
        write(vehicle.heartbeat())
        for (f in vehicle.telemetry()) write(f)
    }

    override fun close() {
        closed.set(true)
        client?.close()
        server.close()
        thread.join(1000)
    }
}

/** MAVLink over TCP, for SITL (`tcpout://127.0.0.1:5760`) and the loopback vehicle. Test only: it refuses any non-loopback host. */
class TcpMavTransport(host: String, port: Int) : MavTransport {
    private val socket = Socket()
    private val incoming = kotlinx.coroutines.channels.Channel<ByteArray>(capacity = 256)
    private val closed = AtomicBoolean(false)

    init {
        socket.connect(InetSocketAddress(InetAddress.getByName(LoopbackGuard.require(host)), port), 3000)
        socket.tcpNoDelay = true
        Thread({
            val buf = ByteArray(2048)
            try {
                val input = socket.getInputStream()
                while (!closed.get()) {
                    val n = input.read(buf)
                    if (n < 0) break
                    incoming.trySend(buf.copyOf(n))
                }
            } catch (_: IOException) {
            }
            incoming.close()
        }, "mavlink-tcp-reader").apply { isDaemon = true; start() }
    }

    override val isListening: Boolean get() = false
    override val isStream: Boolean get() = true

    override fun send(frame: ByteArray): Boolean = try {
        synchronized(socket) {
            socket.getOutputStream().write(frame)
            socket.getOutputStream().flush()
        }
        true
    } catch (_: IOException) {
        false
    }

    override suspend fun receive(): ByteArray? = incoming.receiveCatching().getOrNull()

    override fun close() {
        if (closed.compareAndSet(false, true)) {
            try {
                socket.close()
            } catch (_: IOException) {
            }
            incoming.close()
        }
    }
}
