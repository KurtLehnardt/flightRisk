package com.flightrisk.mission.drone.mavlink

import com.flightrisk.mission.net.DroneNetwork
import java.io.IOException
import java.net.DatagramPacket
import java.net.DatagramSocket
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.SocketAddress
import java.net.SocketException
import java.util.concurrent.atomic.AtomicBoolean
import kotlinx.coroutines.channels.BufferOverflow
import kotlinx.coroutines.channels.Channel

/**
 * A link to one vehicle. The client sends whole frames and receives bytes: one datagram per call on a
 * datagram transport, any chunk of the byte stream on a stream transport ([isStream]).
 */
interface MavTransport : AutoCloseable {
    /** True when the transport learns the vehicle's address from its first packet, so the phone cannot speak first. */
    val isListening: Boolean

    /** True for a byte stream (TCP), where frames may be split across chunks. */
    val isStream: Boolean

    /** Sends one frame. Returns false when it could not be sent (no address yet, or the send failed). */
    fun send(frame: ByteArray): Boolean

    /** The next received bytes, or null once the transport is closed. */
    suspend fun receive(): ByteArray?
}

/** How a vehicle is reached: `host:port` (the phone sends first) or `listen:port` (the phone waits and answers its source). */
sealed interface MavAddress {
    /** The phone sends to [host]:[port] first. */
    data class Host(val host: String, val port: Int) : MavAddress

    /** The phone listens on [port] and replies to whoever sends. */
    data class Listen(val port: Int) : MavAddress

    /** A TCP connection to [host]:[port], for SITL (`tcpout://127.0.0.1:5760`). Only the test transport opens it. */
    data class TcpOut(val host: String, val port: Int) : MavAddress

    companion object {
        const val DEFAULT_LISTEN_PORT = 14550

        /**
         * Parses `host:port`, `listen:port` (or `listen`, port 14550), `udpout://host:port` (host mode),
         * `udpin://host:port` (listen mode on the port, the host part is ignored) and `tcpout://host:port`.
         * Returns null for anything else.
         */
        fun parse(text: String): MavAddress? {
            val t = text.trim()
            if (t.isEmpty()) return null
            if (t == "listen") return Listen(DEFAULT_LISTEN_PORT)
            val schemes = listOf("udpout://", "udpin://", "tcpout://")
            val scheme = schemes.firstOrNull { t.startsWith(it) }
            val rest = if (scheme != null) t.removePrefix(scheme) else t
            val colon = rest.lastIndexOf(':')
            if (colon <= 0 && !(scheme == null && rest.startsWith("listen:"))) return null
            val hostPart = rest.substring(0, colon)
            val port = rest.substring(colon + 1).toIntOrNull()?.takeIf { it in 1..65535 } ?: return null
            return when {
                scheme == "udpin://" -> Listen(port)
                scheme == "tcpout://" -> TcpOut(hostPart, port)
                hostPart == "listen" && scheme == null -> Listen(port)
                else -> Host(hostPart.removePrefix("[").removeSuffix("]"), port)
            }
        }
    }
}

/**
 * MAVLink over UDP. Every socket comes from [DroneNetwork.openDatagramSocket], so on a phone the traffic stays
 * on the drone's Wi-Fi. Host mode sends to the given address and accepts packets from that address only. Listen
 * mode binds the port and sends to the source of the latest packet.
 */
class UdpMavTransport private constructor(
    private val socket: DatagramSocket,
    private val fixedRemote: InetSocketAddress?,
) : MavTransport {
    private val incoming = Channel<ByteArray>(capacity = 256, onBufferOverflow = BufferOverflow.DROP_OLDEST)
    private val closed = AtomicBoolean(false)

    @Volatile
    private var remote: SocketAddress? = fixedRemote

    private val reader = Thread({ readLoop() }, "mavlink-udp-reader").apply { isDaemon = true }

    /** The local port, for tests that bind port 0. */
    val localPort: Int get() = socket.localPort

    override val isListening: Boolean get() = fixedRemote == null
    override val isStream: Boolean get() = false

    private fun start() {
        reader.start()
    }

    private fun readLoop() {
        val buf = ByteArray(MAX_DATAGRAM)
        val packet = DatagramPacket(buf, buf.size)
        while (!closed.get()) {
            try {
                packet.length = buf.size
                socket.receive(packet)
            } catch (_: IOException) {
                break
            }
            val source = packet.socketAddress
            if (fixedRemote != null) {
                // Host mode accepts only the vehicle's address, not any host on the Wi-Fi.
                val from = packet.address
                if (from != fixedRemote.address) continue
            } else if (MavCodec.Parser(streaming = false).feed(buf, packet.length).isNotEmpty()) {
                // Listen mode replies to the source of a packet that is MAVLink, not to any stray datagram.
                remote = source
            }
            incoming.trySend(buf.copyOf(packet.length))
        }
        incoming.close()
    }

    override fun send(frame: ByteArray): Boolean {
        val to = remote ?: return false
        return try {
            socket.send(DatagramPacket(frame, frame.size, to))
            true
        } catch (_: IOException) {
            false
        }
    }

    override suspend fun receive(): ByteArray? = incoming.receiveCatching().getOrNull()

    override fun close() {
        if (!closed.compareAndSet(false, true)) return
        socket.close()
        incoming.close()
    }

    companion object {
        private const val MAX_DATAGRAM = 2048

        /** Host mode: sends to [host]:[port] first. The socket is opened through [network]. */
        fun host(host: String, port: Int, network: DroneNetwork): UdpMavTransport {
            val remote = InetSocketAddress(InetAddress.getByName(host), port)
            val socket = network.openDatagramSocket()
            try {
                socket.bind(InetSocketAddress(0))
            } catch (e: IOException) {
                socket.close()
                throw e
            }
            return UdpMavTransport(socket, remote).also { it.start() }
        }

        /** Listen mode: binds [port] (0 for any free port) and replies to the source of the latest packet. */
        fun listen(port: Int, network: DroneNetwork): UdpMavTransport {
            val socket = network.openDatagramSocket()
            try {
                socket.reuseAddress = true
                socket.bind(InetSocketAddress(port))
            } catch (e: SocketException) {
                socket.close()
                throw e
            }
            return UdpMavTransport(socket, null).also { it.start() }
        }

        /** Opens the UDP transport for [address]; a TCP address is not a UDP transport and is refused. */
        fun open(address: MavAddress, network: DroneNetwork): UdpMavTransport = when (address) {
            is MavAddress.Host -> host(address.host, address.port, network)
            is MavAddress.Listen -> listen(address.port, network)
            is MavAddress.TcpOut -> throw IllegalArgumentException("TCP is only available to tests")
        }
    }
}
