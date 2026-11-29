package com.flightrisk.mission.checks

import java.math.BigDecimal
import java.math.MathContext
import java.math.RoundingMode
import kotlin.math.abs

/**
 * Python's text forms of numbers and values, so that ported checks produce the same operator text as the
 * Python code the golden vectors come from (`failsafe_vectors.json`, `altitude_vectors.json`).
 *
 * Every function rounds the exact binary value of a double with round-half-even, as CPython does.
 */
internal object PyText {
    /** `format(value, "g")`: six significant digits, trailing zeros removed, exponent form outside 1e-4 to 1e6. */
    fun g(value: Double): String {
        if (value.isNaN()) return "nan"
        if (value.isInfinite()) return if (value > 0) "inf" else "-inf"
        if (value == 0.0) return if (1.0 / value < 0) "-0" else "0"
        val rounded = BigDecimal(value).round(MathContext(6, RoundingMode.HALF_EVEN))
        val exponent = rounded.precision() - rounded.scale() - 1
        val stripped = rounded.stripTrailingZeros()
        return if (exponent < -4 || exponent >= 6) {
            withExponent(stripped.movePointLeft(exponent).toPlainString(), exponent)
        } else {
            stripped.toPlainString()
        }
    }

    /** `format(value, ".0f")`: the value rounded to a whole number. */
    fun fixed0(value: Double): String {
        if (value.isNaN()) return "nan"
        if (value.isInfinite()) return if (value > 0) "inf" else "-inf"
        val text = BigDecimal(value).setScale(0, RoundingMode.HALF_EVEN).toPlainString()
        return if (text == "0" && (value < 0 || 1.0 / value < 0)) "-0" else text
    }

    /** `repr(value)` for the values a JSON document or a check can hold. */
    fun repr(value: Any?): String = when (value) {
        null -> "None"
        is Boolean -> if (value) "True" else "False"
        is String -> reprString(value)
        is Byte, is Short, is Int, is Long, is java.math.BigInteger -> value.toString()
        is Float -> reprFloat(value.toDouble())
        is Double -> reprFloat(value)
        is List<*> -> value.joinToString(", ", "[", "]") { repr(it) }
        is Map<*, *> -> value.entries.joinToString(", ", "{", "}") { "${repr(it.key)}: ${repr(it.value)}" }
        else -> value.toString()
    }

    /** `str(sorted(values))` for a set of whole numbers, for example `[1, 2, 3]`. */
    fun sortedList(values: Collection<Int>): String = values.sorted().joinToString(", ", "[", "]")

    private fun withExponent(mantissa: String, exponent: Int): String {
        val sign = if (exponent < 0) "-" else "+"
        return mantissa + "e" + sign + abs(exponent).toString().padStart(2, '0')
    }

    private fun reprFloat(value: Double): String {
        if (value.isNaN()) return "nan"
        if (value.isInfinite()) return if (value > 0) "inf" else "-inf"
        if (value == 0.0) return if (1.0 / value < 0) "-0.0" else "0.0"
        // Double.toString gives the shortest digits that read back as the same double.
        val digits = BigDecimal(value.toString()).stripTrailingZeros()
        val exponent = digits.precision() - digits.scale() - 1
        if (exponent < -4 || exponent >= 16) {
            return withExponent(digits.movePointLeft(exponent).toPlainString(), exponent)
        }
        val plain = digits.toPlainString()
        return if ('.' in plain) plain else "$plain.0"
    }

    private fun reprString(value: String): String {
        val quote = if ('\'' in value && '"' !in value) '"' else '\''
        val out = StringBuilder().append(quote)
        for (ch in value) {
            when {
                ch == quote || ch == '\\' -> out.append('\\').append(ch)
                ch == '\n' -> out.append("\\n")
                ch == '\r' -> out.append("\\r")
                ch == '\t' -> out.append("\\t")
                ch.code < 0x20 || ch.code == 0x7f -> out.append("\\x").append(ch.code.toString(16).padStart(2, '0'))
                else -> out.append(ch)
            }
        }
        return out.append(quote).toString()
    }
}
