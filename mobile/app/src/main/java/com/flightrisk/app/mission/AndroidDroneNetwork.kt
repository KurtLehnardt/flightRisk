package com.flightrisk.app.mission

import android.content.Context
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import com.flightrisk.mission.net.DroneNetwork
import com.flightrisk.mission.net.DroneNetworkUnavailableException
import java.net.DatagramSocket
import java.util.concurrent.CopyOnWriteArrayList

/** A network the platform can bind sockets to. The real one wraps [Network]; tests use a fake. */
interface BindableNetwork {
    fun bindSocket(socket: DatagramSocket)
}

/** Events for one network request. Callbacks may arrive on any thread. */
interface NetworkEvents {
    fun onAvailable(network: BindableNetwork, validated: Boolean)
    fun onValidationChanged(network: BindableNetwork, validated: Boolean)
    fun onLost(network: BindableNetwork)
}

/** The small slice of ConnectivityManager the drone network needs, so tests can fake it. */
interface ConnectivityPort {
    /** Asks for a Wi-Fi network without requiring internet, so a drone Wi-Fi qualifies. */
    fun requestWifi(events: NetworkEvents): AutoCloseable

    /** Watches for a validated cellular network. It never asks the platform to bring cellular up. */
    fun watchValidatedCellular(events: NetworkEvents): AutoCloseable

    /** Binds every new connection of the process to [network], or clears the binding on null. */
    fun bindProcessTo(network: BindableNetwork?)
}

/**
 * Binds drone sockets to the drone Wi-Fi with Network.bindSocket, even when that Wi-Fi has no
 * internet. While the Wi-Fi is not validated and a validated cellular network exists, the
 * process default is bound to cellular so uploads and every other connection use mobile data.
 * Sockets already bound to the Wi-Fi stay on it. The process binding and both requests are
 * dropped when the last holder calls close on the handle from [acquire].
 */
class AndroidDroneNetwork(private val port: ConnectivityPort) : DroneNetwork {
    private val lock = Any()
    private val listeners = CopyOnWriteArrayList<(Boolean) -> Unit>()
    private var holders = 0
    private var wifiRequest: AutoCloseable? = null
    private var cellularRequest: AutoCloseable? = null
    private var wifi: BindableNetwork? = null
    private var wifiValidated = false
    private var cellular: BindableNetwork? = null
    private var processBoundTo: BindableNetwork? = null

    override val isAvailable: Boolean get() = synchronized(lock) { wifi != null }

    /** Starts looking for the drone Wi-Fi. Each call must be closed; the last close releases everything. */
    fun acquire(): AutoCloseable {
        synchronized(lock) {
            holders++
            if (holders == 1) {
                wifiRequest = port.requestWifi(wifiEvents)
                cellularRequest = port.watchValidatedCellular(cellularEvents)
            }
        }
        var closed = false
        return AutoCloseable {
            val last = synchronized(lock) {
                if (closed) return@AutoCloseable
                closed = true
                holders--
                if (holders == 0) release()
                holders == 0
            }
            if (last) notifyAvailability(false)
        }
    }

    override fun bind(socket: DatagramSocket) {
        val network = synchronized(lock) { wifi }
            ?: throw DroneNetworkUnavailableException("The drone Wi-Fi is not available to bind to.")
        network.bindSocket(socket)
    }

    override fun addAvailabilityListener(listener: (Boolean) -> Unit): AutoCloseable {
        listeners.add(listener)
        return AutoCloseable { listeners.remove(listener) }
    }

    private val wifiEvents = object : NetworkEvents {
        override fun onAvailable(network: BindableNetwork, validated: Boolean) {
            synchronized(lock) { wifi = network; wifiValidated = validated; updateProcessBinding() }
            notifyAvailability(true)
        }

        override fun onValidationChanged(network: BindableNetwork, validated: Boolean) {
            synchronized(lock) {
                if (wifi !== network) return
                wifiValidated = validated
                updateProcessBinding()
            }
        }

        override fun onLost(network: BindableNetwork) {
            synchronized(lock) {
                if (wifi !== network) return
                wifi = null; wifiValidated = false; updateProcessBinding()
            }
            notifyAvailability(false)
        }
    }

    private val cellularEvents = object : NetworkEvents {
        override fun onAvailable(network: BindableNetwork, validated: Boolean) {
            synchronized(lock) { cellular = if (validated) network else null; updateProcessBinding() }
        }

        override fun onValidationChanged(network: BindableNetwork, validated: Boolean) {
            synchronized(lock) { cellular = if (validated) network else if (cellular === network) null else cellular; updateProcessBinding() }
        }

        override fun onLost(network: BindableNetwork) {
            synchronized(lock) { if (cellular === network) cellular = null; updateProcessBinding() }
        }
    }

    /** Caller holds [lock]. Binds the process to cellular only while the drone Wi-Fi lacks internet. */
    private fun updateProcessBinding() {
        val target = if (wifi != null && !wifiValidated) cellular else null
        if (target === processBoundTo) return
        processBoundTo = target
        port.bindProcessTo(target)
    }

    /** Caller holds [lock]. */
    private fun release() {
        wifiRequest?.close(); wifiRequest = null
        cellularRequest?.close(); cellularRequest = null
        wifi = null; wifiValidated = false; cellular = null
        updateProcessBinding()
    }

    private var lastNotified: Boolean? = null

    private fun notifyAvailability(available: Boolean) {
        synchronized(lock) {
            if (lastNotified == available) return
            lastNotified = available
        }
        listeners.forEach { it(available) }
    }

    companion object {
        fun create(context: Context): AndroidDroneNetwork? {
            val cm = context.applicationContext.getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
                ?: return null
            return AndroidDroneNetwork(ConnectivityManagerPort(cm))
        }
    }
}

private class RealNetwork(val network: Network) : BindableNetwork {
    override fun bindSocket(socket: DatagramSocket) = network.bindSocket(socket)
    override fun equals(other: Any?) = other is RealNetwork && other.network == network
    override fun hashCode() = network.hashCode()
}

/** The production [ConnectivityPort]. Not covered by JVM tests, which cannot create a Network. */
class ConnectivityManagerPort(private val cm: ConnectivityManager) : ConnectivityPort {
    private fun callback(events: NetworkEvents) = object : ConnectivityManager.NetworkCallback() {
        override fun onAvailable(network: Network) {
            events.onAvailable(RealNetwork(network), validated(cm.getNetworkCapabilities(network)))
        }

        override fun onCapabilitiesChanged(network: Network, caps: NetworkCapabilities) {
            events.onValidationChanged(RealNetwork(network), validated(caps))
        }

        override fun onLost(network: Network) = events.onLost(RealNetwork(network))
    }

    private fun validated(caps: NetworkCapabilities?) =
        caps?.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED) == true

    override fun requestWifi(events: NetworkEvents): AutoCloseable {
        val request = NetworkRequest.Builder()
            .addTransportType(NetworkCapabilities.TRANSPORT_WIFI)
            .removeCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
            .build()
        val cb = callback(events)
        cm.requestNetwork(request, cb)
        return AutoCloseable { runCatching { cm.unregisterNetworkCallback(cb) } }
    }

    override fun watchValidatedCellular(events: NetworkEvents): AutoCloseable {
        val request = NetworkRequest.Builder()
            .addTransportType(NetworkCapabilities.TRANSPORT_CELLULAR)
            .addCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
            .addCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED)
            .build()
        val cb = callback(events)
        cm.registerNetworkCallback(request, cb)
        return AutoCloseable { runCatching { cm.unregisterNetworkCallback(cb) } }
    }

    override fun bindProcessTo(network: BindableNetwork?) {
        cm.bindProcessToNetwork((network as? RealNetwork)?.network)
    }
}
