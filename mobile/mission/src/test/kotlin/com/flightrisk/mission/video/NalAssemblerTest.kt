package com.flightrisk.mission.video

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class NalAssemblerTest {
    private val sc = byteArrayOf(0, 0, 0, 1)

    private fun nal(vararg body: Int) = sc + body.map { it.toByte() }.toByteArray()

    @Test
    fun emitsAUnitOnlyWhenTheNextStartCodeArrives() {
        val a = NalAssembler()
        assertTrue(a.push(nal(0x67, 1, 2)).isEmpty())
        val out = a.push(nal(0x68, 3))
        assertEquals(1, out.size)
        assertArrayEquals(nal(0x67, 1, 2), out[0])
    }

    @Test
    fun dropsBytesBeforeTheFirstStartCode() {
        val a = NalAssembler()
        val out = a.push(byteArrayOf(9, 9, 9) + nal(0x67, 1) + nal(0x68, 2))
        assertEquals(1, out.size)
        assertArrayEquals(nal(0x67, 1), out[0])
    }

    @Test
    fun joinsAUnitSplitAcrossDatagrams() {
        val a = NalAssembler()
        val whole = nal(0x65, 1, 2, 3, 4, 5, 6) + nal(0x41, 7)
        val out = ArrayList<ByteArray>()
        whole.toList().chunked(3).forEach { out += a.push(it.toByteArray()) }
        assertEquals(1, out.size)
        assertArrayEquals(nal(0x65, 1, 2, 3, 4, 5, 6), out[0])
    }

    @Test
    fun findsAStartCodeSplitAcrossTwoDatagrams() {
        val a = NalAssembler()
        assertTrue(a.push(nal(0x67, 1) + byteArrayOf(0, 0)).isEmpty())
        val out = a.push(byteArrayOf(0, 1, 0x68, 2))
        assertEquals(1, out.size)
        assertArrayEquals(nal(0x67, 1), out[0])
    }

    @Test
    fun emitsSeveralUnitsFromOneDatagram() {
        val a = NalAssembler()
        val out = a.push(nal(1) + nal(2) + nal(3) + nal(4))
        assertEquals(3, out.size)
        assertArrayEquals(nal(3), out[2])
    }

    @Test
    fun resetsWhenTheAccumulatorOutgrowsItsLimit() {
        val a = NalAssembler(maxBytes = 64)
        a.push(nal(*IntArray(80) { 5 }))
        assertTrue(a.push(byteArrayOf(1)).isEmpty())
        assertEquals(1, a.overflowResets)
        val out = a.push(nal(7) + nal(8))
        assertEquals(1, out.size)
        assertArrayEquals(nal(7), out[0])
    }

    @Test
    fun honoursOffsetAndLength() {
        val a = NalAssembler()
        val data = byteArrayOf(42) + nal(1) + nal(2)
        val out = a.push(data, 1, data.size - 1)
        assertEquals(1, out.size)
        assertArrayEquals(nal(1), out[0])
    }
}
