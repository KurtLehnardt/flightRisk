package com.flightrisk.mission.drone.tello

import com.flightrisk.mission.LoopbackGuard
import java.net.DatagramPacket
import java.net.DatagramSocket
import java.net.InetAddress
import java.util.concurrent.CopyOnWriteArrayList
import kotlin.concurrent.thread

/** How the loopback Tello answers one command: [text] after [delayMs], or never when [text] is null. */
data class TelloReply(val text: String?, val delayMs: Long = 0)

/**
 * A fake Tello on a loopback address, for the adapter's tests. It answers commands on one socket, streams state
 * packets to a port, and can send raw video bytes. It binds only an address that [LoopbackGuard] accepts.
 */
class LoopbackTello(host: String = "127.0.0.1") : AutoCloseable {
    private val address: InetAddress = InetAddress.getByName(LoopbackGuard.require(host))
    private val commandSocket = DatagramSocket(0, address)
    private val stateSocket = DatagramSocket(0, address)
    private val videoSocket = DatagramSocket(0, address)

    val host: String = host
    val commandPort: Int = commandSocket.localPort

    /** Every command received, in order. */
    val received = CopyOnWriteArrayList<String>()

    @Volatile var handler: (String) -> TelloReply = { TelloReply("ok") }

    @Volatile var height = 80
    @Volatile var tof: Int? = 88
    @Volatile var battery = 90

    /** The `temph` the state packets carry; null leaves the field out, as a drone that never reports one would. */
    @Volatile var tempHigh: Int? = 62
    @Volatile var streamState = true

    @Volatile private var running = true
    private var statePort = 0
    private var stateIntervalMs = 60L

    init {
        thread(isDaemon = true, name = "loopback-tello-commands") {
            val buffer = ByteArray(1024)
            while (running) {
                val packet = DatagramPacket(buffer, buffer.size)
                try {
                    commandSocket.receive(packet)
                } catch (_: Exception) {
                    break
                }
                val text = String(packet.data, 0, packet.length, Charsets.UTF_8)
                received.add(text)
                val peer = packet.address
                val peerPort = packet.port
                // A real Tello never answers rc or emergency, so neither does this one.
                if (text.startsWith("rc ") || text == "emergency") continue
                thread(isDaemon = true) {
                    val reply = handler(text)
                    if (reply.delayMs > 0) Thread.sleep(reply.delayMs)
                    reply.text?.let {
                        val bytes = it.toByteArray()
                        runCatching { commandSocket.send(DatagramPacket(bytes, bytes.size, peer, peerPort)) }
                    }
                }
            }
        }
        thread(isDaemon = true, name = "loopback-tello-state") {
            while (running) {
                Thread.sleep(stateIntervalMs)
                if (statePort == 0 || !streamState) continue
                val text = "mid:-1;x:0;y:0;z:0;pitch:0;roll:0;yaw:0;vgx:0;vgy:0;vgz:0;templ:60;${tempHigh?.let { "temph:$it;" } ?: ""}" +
                    "tof:${tof ?: 0};h:$height;bat:$battery;baro:1.0;time:0;agx:0.0;agy:0.0;agz:-1000.0;"
                val bytes = text.toByteArray()
                runCatching { stateSocket.send(DatagramPacket(bytes, bytes.size, address, statePort)) }
            }
        }
    }

    /** Streams state packets to the adapter's state port, one every [intervalMs]. */
    fun streamStateTo(port: Int, intervalMs: Long = 60) {
        stateIntervalMs = intervalMs
        statePort = port
    }

    fun sendVideo(port: Int, bytes: ByteArray) {
        videoSocket.send(DatagramPacket(bytes, bytes.size, address, port))
    }

    fun commandsStartingWith(prefix: String): List<String> = received.filter { it.startsWith(prefix) }

    override fun close() {
        running = false
        commandSocket.close()
        stateSocket.close()
        videoSocket.close()
    }
}
