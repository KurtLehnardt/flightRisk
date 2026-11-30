package com.flightrisk.mission.log

import com.flightrisk.mission.MissionFixtures
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.int
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.long
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File

/** Runs `log_vectors.json` (spec section 7) on the writer and the retention rule. */
class MissionLogVectorsTest {
    private val doc = Json.parseToJsonElement(MissionFixtures.text("log_vectors.json")).jsonObject

    /** A JSON value as a Kotlin value: integers as Long, other numbers as Double. */
    private fun kotlinValue(e: JsonElement): Any? = when (e) {
        is JsonNull -> null
        is JsonArray -> e.map { kotlinValue(it) }
        is JsonObject -> e.mapValues { kotlinValue(it.value) }
        is JsonPrimitive -> when {
            e.isString -> e.content
            e.content == "true" -> true
            e.content == "false" -> false
            else -> e.content.toLongOrNull() ?: e.content.toDouble()
        }
    }

    @Test
    fun limitsMatchTheFixture() {
        val limits = doc.getValue("limits").jsonObject
        assertEquals(limits.getValue("max_string").jsonPrimitive.int, MissionLogFormat.MAX_STRING)
        assertEquals(limits.getValue("max_list").jsonPrimitive.int, MissionLogFormat.MAX_LIST)
    }

    @Test
    fun kindsMatchTheFixture() {
        val expected = doc.getValue("kinds").jsonObject.mapValues { (_, fields) ->
            fields.jsonObject.mapValues { it.value.jsonPrimitive.content }
        }
        val actual = MissionLogFormat.kinds.mapValues { (_, fields) -> fields.mapValues { it.value.wire } }
        assertEquals(expected, actual)
    }

    @Test
    fun everyLineCaseMatches() {
        val cases = doc.getValue("lines").jsonArray.map { it.jsonObject }
        assertTrue(cases.isNotEmpty())
        for (case in cases) {
            val id = case.getValue("id").jsonPrimitive.content
            val writer = MissionLogWriter(case.getValue("mission").jsonPrimitive.content)
            val entries = case.getValue("entries").jsonArray.map { it.jsonObject }
            val lines = case.getValue("lines").jsonArray
            assertEquals(id, entries.size, lines.size)
            entries.zip(lines).forEachIndexed { index, (entry, line) ->
                @Suppress("UNCHECKED_CAST")
                val data = kotlinValue(entry.getValue("data")) as Map<String, Any?>
                val drone = entry.getValue("drone").takeUnless { it is JsonNull }?.jsonPrimitive?.content
                val actual = writer.line(
                    entry.getValue("t").jsonPrimitive.long,
                    entry.getValue("kind").jsonPrimitive.content,
                    drone,
                    data,
                )
                val expected = if (line is JsonNull) null else line.jsonPrimitive.content
                assertEquals("$id entry $index", expected, actual)
                if (actual != null) Json.parseToJsonElement(actual)
            }
        }
    }

    @Test
    fun everyRetentionCaseMatches() {
        val cases = doc.getValue("retention").jsonArray.map { it.jsonObject }
        assertTrue(cases.isNotEmpty())
        for (case in cases) {
            val files = case.getValue("files").jsonArray.map {
                val f = it.jsonObject
                LogFileInfo(f.getValue("name").jsonPrimitive.content, f.getValue("first_t").jsonPrimitive.long)
            }
            val expected = case.getValue("delete").jsonArray.map { it.jsonPrimitive.content }
            assertEquals(
                case.getValue("id").jsonPrimitive.content,
                expected,
                MissionLogRetention.toDelete(files, case.getValue("keep").jsonPrimitive.int),
            )
        }
    }

    @Test
    fun cutCountsCodePointsNotUtf16Units() {
        val emoji = "🚁" // one code point, two UTF-16 units
        val text = emoji.repeat(70)
        val cut = MissionLogFormat.cut(text)
        assertEquals(64, cut.codePointCount(0, cut.length))
        assertEquals(128, cut.length)
    }
}

/** The file store: one JSON Lines file per mission, retention on creation, erase. */
class MissionLogStoreTest {
    @get:Rule
    val tmp = TemporaryFolder()

    private fun uuid(n: Int) = "00000000-0000-4000-8000-%012d".format(n)

    @Test
    fun writesLinesToTheMissionFile() {
        var clock = 1_795_000_000_000L
        val store = MissionLogStore(tmp.root, clock = { clock++ })
        val log = store.open(uuid(1))
        assertTrue(log.append(LogKind.PLAN, null, mapOf("drones" to 1, "cap_ack" to false)))
        assertTrue(log.append(LogEntry(LogKind.LINK, "d1", mapOf("up" to true))))
        val file = File(tmp.root, "missions/${uuid(1)}.jsonl")
        assertEquals(file, log.file)
        assertEquals(
            "{\"v\":1,\"t\":1795000000000,\"mission\":\"${uuid(1)}\",\"seq\":0,\"kind\":\"plan\",\"drone\":null," +
                "\"data\":{\"cap_ack\":false,\"drones\":1}}\n" +
                "{\"v\":1,\"t\":1795000000001,\"mission\":\"${uuid(1)}\",\"seq\":1,\"kind\":\"link\",\"drone\":\"d1\"," +
                "\"data\":{\"up\":true}}\n",
            file.readText(),
        )
    }

    @Test
    fun anUnknownKindWritesNothingAndCreatesNoFile() {
        val store = MissionLogStore(tmp.root, clock = { 1L })
        val log = store.open(uuid(2))
        assertFalse(log.append("photo", "d1", mapOf("data" to "AAAA")))
        assertFalse(log.file.exists())
    }

    @Test
    fun reopeningContinuesTheSequence() {
        val store = MissionLogStore(tmp.root, clock = { 5L })
        store.open(uuid(3)).append(LogKind.LINK, "d1", mapOf("up" to true))
        store.open(uuid(3)).append(LogKind.LINK, "d1", mapOf("up" to false))
        val lines = File(tmp.root, "missions/${uuid(3)}.jsonl").readLines()
        assertEquals(2, lines.size)
        assertTrue(lines[1].contains("\"seq\":1,"))
    }

    @Test
    fun aTwentyFirstMissionDeletesTheOldest() {
        var clock = 1_000L
        val store = MissionLogStore(tmp.root, clock = { clock })
        for (n in 0 until 21) {
            clock = 1_000L + n
            store.open(uuid(n)).append(LogKind.LINK, "d1", mapOf("up" to true))
        }
        val names = store.files().map { it.name }
        assertEquals(20, names.size)
        assertFalse("${uuid(0)}.jsonl" in names)
        assertEquals("${uuid(20)}.jsonl", names.first())
        // Appending to an existing file does not run retention again.
        store.open(uuid(20)).append(LogKind.LINK, "d1", mapOf("up" to false))
        assertEquals(20, store.files().size)
    }

    @Test
    fun aDamagedFileIsTheOldest() {
        val store = MissionLogStore(tmp.root, keep = 2, clock = { 10L })
        store.dir.mkdirs()
        File(store.dir, "${uuid(9)}.jsonl").writeText("not a log line\n")
        store.open(uuid(1)).append(LogKind.LINK, "d1", mapOf("up" to true))
        store.open(uuid(2)).append(LogKind.LINK, "d1", mapOf("up" to true))
        assertEquals(listOf("${uuid(2)}.jsonl", "${uuid(1)}.jsonl"), store.files().map { it.name })
    }

    @Test
    fun aMissionIdThatIsNotAUuidIsRefused() {
        val store = MissionLogStore(tmp.root)
        for (bad in listOf("../escape", "", "6f1c2a4e-0000-4000-8000-00000000000/", "x".repeat(36))) {
            val refused = runCatching { store.open(bad) }.exceptionOrNull()
            assertTrue(bad, refused is IllegalArgumentException)
        }
    }

    @Test
    fun eraseAllDeletesEveryLog() {
        val store = MissionLogStore(tmp.root, clock = { 1L })
        store.open(uuid(1)).append(LogKind.LINK, "d1", mapOf("up" to true))
        store.open(uuid(2)).append(LogKind.LINK, "d1", mapOf("up" to true))
        assertEquals(2, store.eraseAll())
        assertTrue(store.files().isEmpty())
        assertNull(store.dir.listFiles()?.firstOrNull())
    }
}
