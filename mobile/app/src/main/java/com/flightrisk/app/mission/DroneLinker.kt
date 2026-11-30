package com.flightrisk.app.mission

import com.flightrisk.mission.diag.Diag
import com.flightrisk.mission.drone.mavlink.MavAddress
import com.flightrisk.mission.drone.mavlink.MavOutcome
import com.flightrisk.mission.drone.mavlink.UdpMavTransport
import com.flightrisk.mission.drone.tello.TelloConfig
import com.flightrisk.mission.net.DroneNetwork
import com.flightrisk.mission.runtime.MissionRunner
import kotlinx.coroutines.CancellationException

/** Connects one saved drone to the runner. A fake stands in for it in tests, so no test touches a network. */
interface DroneLinker {
    /** Returns true when the drone linked. Never throws. */
    suspend fun connect(runner: MissionRunner, profile: DroneProfile, videoPort: Int): Boolean

    /** Lets go of the drone network. */
    fun release()
}

/**
 * The real linker. The first connect acquires the drone network and keeps it for as long as a drone is linked: the
 * handle is let go only when nothing linked or when [release] is called. Every socket then comes from [network].
 */
class AndroidDroneLinker(
    private val network: AndroidDroneNetwork?,
    private val telloHost: String = TELLO_HOST,
) : DroneLinker {
    private val lock = Any()
    private var handle: AutoCloseable? = null
    private var linked = 0

    private fun hold() = synchronized(lock) {
        if (handle == null) handle = network?.acquire()
    }

    override suspend fun connect(runner: MissionRunner, profile: DroneProfile, videoPort: Int): Boolean {
        // Without a connectivity service no drone socket can be bound to the drone Wi-Fi, so nothing links.
        if (network == null) return false
        hold()
        val ok = try {
            when (profile.type) {
                DroneType.TELLO -> runner.addTello(profile.id, TelloConfig(host = telloHost))
                DroneType.MAVLINK -> connectMavlink(runner, profile, videoPort)
            }
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            Diag.e(e) { mapOf("what" to "connect", "drone" to profile.id) }
            false
        }
        synchronized(lock) {
            if (ok) linked++
            if (linked == 0) {
                runCatching { handle?.close() }
                handle = null
            }
        }
        return ok
    }

    private suspend fun connectMavlink(runner: MissionRunner, profile: DroneProfile, videoPort: Int): Boolean {
        val address = MavAddress.parse(profile.address) as? MavAddress.Host ?: return false
        val transport = UdpMavTransport.host(address.host, address.port, network ?: return false)
        val result = runner.addMavlink(profile.id, transport)
        if (result !is MavOutcome.Ok) return false
        runner.startMavlinkVideo(profile.id, videoPort)
        return true
    }

    override fun release() {
        synchronized(lock) {
            runCatching { handle?.close() }
            handle = null
            linked = 0
        }
    }

    companion object {
        /** The address a Tello answers on once the phone has joined its Wi-Fi. */
        const val TELLO_HOST = "192.168.10.1"
    }
}

/** The UDP port the video of the [index]th MAVLink drone is expected on (the usual RTP port, one more per drone). */
fun mavlinkVideoPort(index: Int): Int = 5600 + index
