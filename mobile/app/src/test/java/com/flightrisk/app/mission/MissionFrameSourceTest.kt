package com.flightrisk.app.mission

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class MissionFrameSourceTest {
    private var now = 0L
    private val emitters = HashMap<String, (String) -> Unit>()
    private val stopped = mutableListOf<String>()

    private fun source() = MissionFrameSource<String>(
        clockMs = { now },
        decoderFactory = { id, onFrame ->
            emitters[id] = onFrame
            object : NalDecoder {
                override fun submit(nal: ByteArray) = onFrame("$id:${nal.size}")

                override fun stop() {
                    stopped += id
                }
            }
        },
    )

    @Test
    fun noFrameBeforeAnyVideo() {
        val s = source()
        assertNull(s.pipelineSource())
        assertTrue(s.liveDrones().isEmpty())
    }

    @Test
    fun pipelineGetsTheNewestPictureOfAnyDroneAndKnowsItsSource() {
        val s = source()
        s.onNal("a", ByteArray(1), 0)
        now = 10
        s.onNal("b", ByteArray(2), 10)
        val frame = s.pipelineSource()
        assertEquals("b:2", frame?.frame)
        assertEquals("b", s.lastSourceId)
        now = 20
        s.onNal("a", ByteArray(3), 20)
        assertEquals("a", s.run { pipelineSource(); lastSourceId })
    }

    @Test
    fun everyPictureGetsAGrowingSequenceNumber() {
        val s = source()
        s.onNal("a", ByteArray(1), 0)
        val first = s.pipelineSource()!!.sequence
        s.onNal("b", ByteArray(1), 0)
        assertTrue(s.pipelineSource()!!.sequence > first)
    }

    @Test
    fun aStalePictureIsNeverHandedOut() {
        val s = source()
        s.onNal("a", ByteArray(1), 0)
        now = MissionFrameSource.LIVE_MS + 1
        assertNull(s.pipelineSource())
        assertTrue(s.liveDrones().isEmpty())
    }

    @Test
    fun liveDronesAreThoseWithAFreshPicture() {
        val s = source()
        s.onNal("a", ByteArray(1), 0)
        now = 1_500
        s.onNal("b", ByteArray(1), 0)
        now = 2_500
        assertEquals(setOf("b"), s.liveDrones())
    }

    @Test
    fun eachDroneHasItsOwnTileFlow() {
        val s = source()
        s.onNal("a", ByteArray(4), 0)
        s.onNal("b", ByteArray(5), 0)
        assertEquals("a:4", s.frames("a").value)
        assertEquals("b:5", s.frames("b").value)
    }

    @Test
    fun dropStopsTheDecoderAndClearsThePicture() {
        val s = source()
        s.onNal("a", ByteArray(1), 0)
        s.drop("a")
        assertEquals(listOf("a"), stopped)
        assertNull(s.frames("a").value)
        assertNull(s.pipelineSource())
    }

    @Test
    fun closeStopsEveryDecoderAndIgnoresLaterVideo() {
        val s = source()
        s.onNal("a", ByteArray(1), 0)
        s.onNal("b", ByteArray(1), 0)
        s.close()
        assertEquals(setOf("a", "b"), stopped.toSet())
        s.onNal("a", ByteArray(1), 0)
        assertNotNull(s.frames("a"))
        assertNull(s.frames("a").value)
    }
}
