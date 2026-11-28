package com.flightrisk.mission.net

import java.net.DatagramSocket
import java.util.concurrent.CopyOnWriteArrayList
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test

class DroneNetworkTest {
    private class FakeNetwork(var available: Boolean) : DroneNetwork {
        val bound = CopyOnWriteArrayList<DatagramSocket>()
        private val listeners = CopyOnWriteArrayList<(Boolean) -> Unit>()
        override val isAvailable get() = available

        override fun bind(socket: DatagramSocket) {
            if (!available) throw DroneNetworkUnavailableException("drone network unavailable")
            bound.add(socket)
        }

        override fun addAvailabilityListener(listener: (Boolean) -> Unit): AutoCloseable {
            listeners.add(listener)
            return AutoCloseable { listeners.remove(listener) }
        }

        fun set(value: Boolean) {
            available = value
            listeners.forEach { it(value) }
        }
    }

    @Test
    fun noOpDefaultIsAvailableAndLeavesSocketUnbound() {
        assertTrue(NoOpDroneNetwork.isAvailable)
        NoOpDroneNetwork.openDatagramSocket().use { assertFalse(it.isBound) }
    }

    @Test
    fun openBindsThroughTheNetwork() {
        val net = FakeNetwork(true)
        net.openDatagramSocket().use { assertEquals(listOf(it), net.bound.toList()) }
    }

    @Test
    fun unavailableNetworkRefusesAndClosesTheSocket() {
        val net = FakeNetwork(false)
        try {
            net.openDatagramSocket()
            fail("expected refusal")
        } catch (e: DroneNetworkUnavailableException) {
            assertTrue(net.bound.isEmpty())
        }
    }

    @Test
    fun listenerSeesChangesUntilRemoved() {
        val net = FakeNetwork(true)
        val seen = mutableListOf<Boolean>()
        val handle = net.addAvailabilityListener { seen.add(it) }
        net.set(false)
        net.set(true)
        handle.close()
        net.set(false)
        assertEquals(listOf(false, true), seen)
    }
}
