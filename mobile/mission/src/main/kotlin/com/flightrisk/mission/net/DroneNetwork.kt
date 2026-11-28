package com.flightrisk.mission.net

import java.net.DatagramSocket

/**
 * The seam through which every drone socket is opened. A platform implementation binds each
 * drone socket to the drone's Wi-Fi network, so traffic to the drone stays on that Wi-Fi even
 * when the process default route is cellular. The core never opens a drone socket any other way.
 */
interface DroneNetwork {
    /** True while the drone network is available to bind to. */
    val isAvailable: Boolean

    /**
     * Binds the socket to the drone network before it is connected or used. Throws
     * [DroneNetworkUnavailableException] when the network is not available and the platform
     * requires binding. The default implementation does nothing.
     */
    fun bind(socket: DatagramSocket)

    /** Registers a listener for availability changes. Returns a handle that removes it. */
    fun addAvailabilityListener(listener: (Boolean) -> Unit): AutoCloseable

    /** Creates an unconnected datagram socket and binds it through this network. */
    fun openDatagramSocket(): DatagramSocket {
        val socket = DatagramSocket(null)
        try {
            bind(socket)
        } catch (e: Throwable) {
            socket.close()
            throw e
        }
        return socket
    }
}

class DroneNetworkUnavailableException(message: String) : java.io.IOException(message)

/** The default: no binding, always available. Used on the JVM, in tests and on loopback. */
object NoOpDroneNetwork : DroneNetwork {
    override val isAvailable: Boolean = true

    override fun bind(socket: DatagramSocket) = Unit

    override fun addAvailabilityListener(listener: (Boolean) -> Unit): AutoCloseable = AutoCloseable { }
}
