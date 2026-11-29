package com.flightrisk.mission.drone.mavlink

import com.divpundir.mavlink.api.MavBitmaskValue
import com.divpundir.mavlink.api.MavEnumValue
import com.divpundir.mavlink.api.MavMessage
import com.flightrisk.mission.MissionFixtures
import java.math.BigInteger
import java.nio.ByteBuffer
import java.nio.ByteOrder
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive

/** The `layouts` of mavlink_frames.json: wire order, offsets and CRC_EXTRA of each subset message. */
class MsgLayout(val name: String, val id: Int, val crcExtra: Int, val minLen: Int, val maxLen: Int, val fields: List<FieldLayout>)

class FieldLayout(val name: String, val type: String, val array: Int?, val offset: Int)

object MavFixtures {
    val frames: JsonObject by lazy { Json.parseToJsonElement(MissionFixtures.text("mavlink_frames.json")).jsonObject }
    val transcripts: JsonObject by lazy { Json.parseToJsonElement(MissionFixtures.text("mavlink_transcripts.json")).jsonObject }

    val layouts: Map<String, MsgLayout> by lazy {
        frames.getValue("layouts").jsonObject.mapValues { (name, v) ->
            val o = v.jsonObject
            MsgLayout(
                name,
                o.getValue("id").jsonPrimitive.content.toInt(),
                o.getValue("crc_extra").jsonPrimitive.content.toInt(),
                o.getValue("min_len").jsonPrimitive.content.toInt(),
                o.getValue("max_len").jsonPrimitive.content.toInt(),
                o.getValue("fields").jsonArray.map { f ->
                    val fo = f.jsonObject
                    FieldLayout(
                        fo.getValue("name").jsonPrimitive.content,
                        fo.getValue("type").jsonPrimitive.content,
                        fo["array"]?.takeIf { it !is JsonNull }?.jsonPrimitive?.content?.toInt(),
                        fo.getValue("offset").jsonPrimitive.content.toInt(),
                    )
                },
            )
        }
    }

    fun hex(text: String): ByteArray = ByteArray(text.length / 2) { text.substring(it * 2, it * 2 + 2).toInt(16).toByte() }

    fun toHex(bytes: ByteArray): String = bytes.joinToString("") { "%02x".format(it) }
}

/** Encodes a message from its layout and JSON field values, independently of the mavlink-kotlin library. */
object LayoutEncoder {
    fun encode(name: String, fields: JsonObject, sysid: Int, compid: Int, seq: Int, floatBits: JsonObject? = null): ByteArray {
        val layout = MavFixtures.layouts.getValue(name)
        val payload = ByteBuffer.allocate(layout.maxLen).order(ByteOrder.LITTLE_ENDIAN)
        for (f in layout.fields) {
            val value = fields[f.name] ?: continue
            val bitsElement = floatBits?.get(f.name)
            val bits = (bitsElement as? JsonPrimitive)?.content
            val count = f.array
            payload.position(f.offset)
            if (count == null) {
                put(payload, f.type, value, bits)
            } else if (f.type == "char") {
                val text = value.jsonPrimitive.content.toByteArray(Charsets.US_ASCII)
                for (i in 0 until count) payload.put(if (i < text.size) text[i] else 0)
            } else {
                val list = value.jsonArray
                val listBits = (bitsElement as? JsonArray)?.map { it.jsonPrimitive.content }
                for (i in 0 until count) put(payload, f.type, if (i < list.size) list[i] else JsonPrimitive(0), listBits?.getOrNull(i))
            }
        }
        var len = layout.maxLen
        val raw = payload.array()
        while (len > 1 && raw[len - 1] == 0.toByte()) len--
        val out = ByteArray(10 + len + 2)
        out[0] = 0xFD.toByte()
        out[1] = len.toByte()
        out[4] = seq.toByte()
        out[5] = sysid.toByte()
        out[6] = compid.toByte()
        out[7] = layout.id.toByte()
        out[8] = (layout.id shr 8).toByte()
        out[9] = (layout.id shr 16).toByte()
        System.arraycopy(raw, 0, out, 10, len)
        val crc = MavCodec.checksum(out, 1, 9 + len, layout.crcExtra)
        out[10 + len] = crc.toByte()
        out[11 + len] = (crc shr 8).toByte()
        return out
    }

    private fun put(buf: ByteBuffer, type: String, value: JsonElement, bits: String?) {
        val p = value.jsonPrimitive
        when (type) {
            "uint8_t", "int8_t" -> buf.put(p.content.toLong().toByte())
            "uint16_t", "int16_t" -> buf.putShort(p.content.toLong().toShort())
            "uint32_t", "int32_t" -> buf.putInt(p.content.toLong().toInt())
            "uint64_t" -> buf.putLong(BigInteger(p.content).toLong())
            "float" -> buf.putInt(
                when {
                    bits != null -> java.lang.Long.parseLong(bits, 16).toInt()
                    p.content == "NaN" -> Float.NaN.toRawBits()
                    else -> p.content.toDouble().toFloat().toRawBits()
                },
            )
            else -> error("unsupported field type $type")
        }
    }
}

/** Reads and normalizes message fields by reflection on the mavlink-kotlin getters. */
object MsgFields {
    private fun camel(snake: String) = snake.split('_').joinToString("") { it.replaceFirstChar(Char::uppercaseChar) }

    fun read(message: MavMessage<*>, field: String): Any? {
        val getter = "get" + camel(field)
        val method = message.javaClass.methods.firstOrNull { (it.name == getter || it.name.startsWith("$getter-")) && it.parameterCount == 0 }
            ?: error("${message.javaClass.simpleName} has no getter $getter")
        return method.invoke(message)
    }

    /** The field as a comparable value: integers as BigInteger, floats as their raw bits (Int), strings, and lists of those. */
    fun normalized(message: MavMessage<*>, layoutField: FieldLayout): Any? = normalize(read(message, layoutField.name), layoutField.type)

    private fun normalize(v: Any?, type: String): Any? = when (v) {
        is MavEnumValue<*> -> BigInteger.valueOf(v.value.toLong())
        is MavBitmaskValue<*> -> BigInteger.valueOf(v.value.toLong())
        is UByte -> BigInteger.valueOf(v.toLong())
        is UShort -> BigInteger.valueOf(v.toLong())
        is UInt -> BigInteger.valueOf(v.toLong())
        is ULong -> BigInteger(v.toString())
        is Byte -> BigInteger.valueOf(if (type.startsWith("uint")) (v.toInt() and 0xFF).toLong() else v.toLong())
        is Short -> BigInteger.valueOf(if (type.startsWith("uint")) (v.toInt() and 0xFFFF).toLong() else v.toLong())
        is Int -> BigInteger.valueOf(if (type.startsWith("uint")) v.toLong() and 0xFFFFFFFFL else v.toLong())
        is Long -> if (type.startsWith("uint")) BigInteger(java.lang.Long.toUnsignedString(v)) else BigInteger.valueOf(v)
        is Float -> v.toRawBits()
        is String -> v.trimEnd('\u0000')
        is List<*> -> v.map { normalize(it, type) }
        else -> v
    }

    /** The expected value of [field] from JSON, in the same normal form. */
    fun expected(value: JsonElement, layoutField: FieldLayout, bits: JsonElement?): Any? {
        if (layoutField.array != null && layoutField.type != "char") {
            val listBits = (bits as? JsonArray)?.map { it.jsonPrimitive.content }
            return value.jsonArray.mapIndexed { i, e -> expectedScalar(e, layoutField.type, listBits?.getOrNull(i)) }
        }
        return expectedScalar(value, layoutField.type, (bits as? JsonPrimitive)?.content)
    }

    private fun expectedScalar(value: JsonElement, type: String, bits: String?): Any? {
        val p = value.jsonPrimitive
        return when (type) {
            "float" -> when {
                bits != null -> java.lang.Long.parseLong(bits, 16).toInt()
                p.content == "NaN" -> Float.NaN.toRawBits()
                else -> p.content.toDouble().toFloat().toRawBits()
            }
            "char" -> p.content
            else -> BigInteger(p.content)
        }
    }

    /** True for a field value that is zero, empty or a list of zeros (NaN floats are not zero). */
    fun isZero(v: Any?): Boolean = when (v) {
        null -> true
        is BigInteger -> v.signum() == 0
        is Int -> v == 0
        is String -> v.isEmpty()
        is List<*> -> v.all { isZero(it) }
        else -> false
    }

    fun floatIsNaN(bits: Int): Boolean = Float.fromBits(bits).isNaN()

    /** Equality of two normalized values, where any NaN float equals any other. */
    fun same(expected: Any?, actual: Any?): Boolean = when {
        expected is Int && actual is Int -> if (floatIsNaN(expected)) floatIsNaN(actual) else expected == actual
        expected is List<*> && actual is List<*> -> expected.size == actual.size && expected.indices.all { same(expected[it], actual[it]) }
        else -> expected == actual
    }
}
