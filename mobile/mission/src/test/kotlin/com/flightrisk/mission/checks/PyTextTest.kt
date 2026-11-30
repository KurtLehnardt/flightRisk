package com.flightrisk.mission.checks

import org.junit.Assert.assertEquals
import org.junit.Test

/** Python's number and value text, checked against values CPython 3.13 prints. */
class PyTextTest {
    @Test
    fun generalFormat() {
        val cases = mapOf(
            0.0 to "0", -0.0 to "-0", 1.0 to "1", 1.5 to "1.5", 47.0 to "47", 150.0 to "150", 0.0001 to "0.0001",
            0.00001 to "1e-05", 123456.0 to "123456", 1234567.0 to "1.23457e+06", 999999.5 to "1e+06",
            10.5 to "10.5", -2.25 to "-2.25", 0.1 + 0.2 to "0.3", 1e100 to "1e+100", 2.5e-7 to "2.5e-07",
        )
        for ((value, text) in cases) assertEquals("g($value)", text, PyText.g(value))
    }

    @Test
    fun fixedFormat() {
        assertEquals("47", PyText.fixed0(47.42640687119285))
        assertEquals("90", PyText.fixed0(89.8528137423857))
        assertEquals("2", PyText.fixed0(2.5))
        assertEquals("4", PyText.fixed0(3.5))
    }

    @Test
    fun repr() {
        assertEquals("None", PyText.repr(null))
        assertEquals("True", PyText.repr(true))
        assertEquals("'betaflight'", PyText.repr("betaflight"))
        assertEquals("\"it's\"", PyText.repr("it's"))
        assertEquals("1", PyText.repr(1L))
        assertEquals("1.0", PyText.repr(1.0))
        assertEquals("999.9", PyText.repr(999.9))
        assertEquals("1e+16", PyText.repr(1e16))
        assertEquals("[1, 'a']", PyText.repr(listOf(1L, "a")))
        assertEquals("[1, 2, 3]", PyText.sortedList(setOf(3, 1, 2)))
    }
}
