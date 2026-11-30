package com.flightrisk.app.mission

import com.flightrisk.mission.net.DroneNetworkUnavailableException
import java.net.DatagramSocket
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test

class AndroidDroneNetworkTest {
    private class FakeNet(val name: String) : BindableNetwork {
        val bound = mutableListOf<DatagramSocket>()
        override fun bindSocket(socket: DatagramSocket) { bound.add(socket) }
    }

    private class FakePort : ConnectivityPort {
        var wifiEvents: NetworkEvents? = null
        var cellEvents: NetworkEvents? = null
        var wifiClosed = 0
        var cellClosed = 0
        val processBindings = mutableListOf<BindableNetwork?>()
        override fun requestWifi(events: NetworkEvents): AutoCloseable {
            wifiEvents = events; return AutoCloseable { wifiClosed++ }
        }
        override fun watchValidatedCellular(events: NetworkEvents): AutoCloseable {
            cellEvents = events; return AutoCloseable { cellClosed++ }
        }
        override fun bindProcessTo(network: BindableNetwork?) { processBindings.add(network) }
    }

    private val port = FakePort()
    private val net = AndroidDroneNetwork(port)

    @Test fun bindThrowsBeforeWifiAppears() {
        assertFalse(net.isAvailable)
        try { net.bind(DatagramSocket(null)); fail() } catch (e: DroneNetworkUnavailableException) { }
    }

    @Test fun socketsBindToTheWifiNetwork() {
        val wifi = FakeNet("wifi")
        net.acquire()
        port.wifiEvents!!.onAvailable(wifi, validated = false)
        assertTrue(net.isAvailable)
        net.openDatagramSocket().use { assertEquals(listOf(it), wifi.bound) }
    }

    @Test fun listenersSeeAvailabilityAndLoss() {
        val seen = mutableListOf<Boolean>()
        net.addAvailabilityListener { seen.add(it) }
        net.acquire()
        val wifi = FakeNet("wifi")
        port.wifiEvents!!.onAvailable(wifi, false)
        port.wifiEvents!!.onLost(wifi)
        assertEquals(listOf(true, false), seen)
        assertFalse(net.isAvailable)
    }

    @Test fun processBindsToCellularWhileWifiHasNoInternet() {
        val wifi = FakeNet("wifi"); val cell = FakeNet("cell")
        net.acquire()
        port.cellEvents!!.onAvailable(cell, validated = true)
        assertTrue(port.processBindings.isEmpty())
        port.wifiEvents!!.onAvailable(wifi, validated = false)
        assertSame(cell, port.processBindings.last())
        port.wifiEvents!!.onValidationChanged(wifi, validated = true)
        assertNull(port.processBindings.last())
        port.wifiEvents!!.onValidationChanged(wifi, validated = false)
        assertSame(cell, port.processBindings.last())
    }

    @Test fun processStaysUnboundWithoutValidatedCellular() {
        net.acquire()
        port.wifiEvents!!.onAvailable(FakeNet("wifi"), validated = false)
        assertTrue(port.processBindings.isEmpty())
    }

    @Test fun cellularLossClearsTheProcessBinding() {
        val wifi = FakeNet("wifi"); val cell = FakeNet("cell")
        net.acquire()
        port.wifiEvents!!.onAvailable(wifi, false)
        port.cellEvents!!.onAvailable(cell, true)
        assertSame(cell, port.processBindings.last())
        port.cellEvents!!.onLost(cell)
        assertNull(port.processBindings.last())
    }

    @Test fun lastCloseUnbindsAndReleasesRequests() {
        val wifi = FakeNet("wifi"); val cell = FakeNet("cell")
        val a = net.acquire(); val b = net.acquire()
        port.wifiEvents!!.onAvailable(wifi, false)
        port.cellEvents!!.onAvailable(cell, true)
        a.close()
        assertEquals(0, port.wifiClosed)
        assertSame(cell, port.processBindings.last())
        b.close(); b.close()
        assertEquals(1, port.wifiClosed)
        assertEquals(1, port.cellClosed)
        assertNull(port.processBindings.last())
        assertFalse(net.isAvailable)
    }

    @Test fun reacquireRequestsAgain() {
        net.acquire().close()
        port.wifiEvents = null
        net.acquire()
        assertTrue(port.wifiEvents != null)
    }
}
