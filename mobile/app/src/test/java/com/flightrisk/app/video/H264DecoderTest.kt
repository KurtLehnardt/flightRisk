package com.flightrisk.app.video

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class H264DecoderTest {

    private fun b(vararg v: Int) = ByteArray(v.size) { v[it].toByte() }

    @Test
    fun findsEveryFourByteStartCode() {
        val data = b(0, 0, 0, 1, 0x67, 1, 2, 0, 0, 0, 1, 0x68, 3, 0, 0, 0, 1, 0x65)
        assertEquals(listOf(0, 7, 13), H264Decoder.findNalStartCodes(data))
    }

    @Test
    fun ignoresThreeByteStartCodesAndShortInput() {
        assertTrue(H264Decoder.findNalStartCodes(b(0, 0, 1, 0x67, 9)).isEmpty())
        assertTrue(H264Decoder.findNalStartCodes(b(0, 0, 0)).isEmpty())
        assertTrue(H264Decoder.findNalStartCodes(ByteArray(0)).isEmpty())
    }
}
