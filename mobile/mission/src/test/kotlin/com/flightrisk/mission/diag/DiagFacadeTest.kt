package com.flightrisk.mission.diag

import com.flightrisk.mission.MissionFixtures
import java.io.File
import java.io.IOException
import java.util.concurrent.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withContext
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.jsonObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Before
import org.junit.Test

class DiagFacadeTest {
    private class FakeClock : DiagClock {
        var now = 1_764_000_000_000L
        var mono = 0L

        override fun nowMs(): Long = now

        override fun monoNanos(): Long = mono
    }

    private val sink = InMemoryDiagPipeline()
    private val clock = FakeClock()
    private var counter = 0L

    private fun install(threshold: DiagLevel) {
        sink.clear()
        Diag.install(
            pipeline = sink,
            config = DiagConfig(app = "1.4.0", plat = "android", session = "a1b2c3d4e5f60718"),
            threshold = threshold,
            clock = clock,
            random = { ++counter },
        )
    }

    @Before
    fun setUp() = install(DiagLevel.DEBUG)

    @After
    fun tearDown() = Diag.uninstall()

    private fun diagFixture(name: String): File = File(MissionFixtures.dir.parentFile, "diag/$name")

    @Test
    fun disabledLevelNeverRunsTheFieldsLambda() {
        install(DiagLevel.INFO)
        var ran = false
        Diag.d(DiagEvent.DRONE_TX) {
            ran = true
            mapOf("drone" to "d1")
        }
        assertFalse(ran)
        assertTrue(sink.records.isEmpty())
    }

    @Test
    fun nothingIsLoggedBeforeInstall() {
        Diag.uninstall()
        var ran = false
        Diag.e(DiagEvent.REFUSAL) {
            ran = true
            emptyMap()
        }
        assertFalse(ran)
        assertFalse(Diag.isOn(DiagLevel.ERROR))
    }

    @Test
    fun thresholdsFilterLevels() {
        for ((threshold, expected) in listOf(
            DiagLevel.DEBUG to listOf("d", "i", "e"),
            DiagLevel.INFO to listOf("i", "e"),
            DiagLevel.ERROR to listOf("e"),
        )) {
            install(threshold)
            Diag.d(DiagEvent.RETRY)
            Diag.i(DiagEvent.MISSION_STATE)
            Diag.e(DiagEvent.REFUSAL)
            assertEquals(expected, sink.records.map { it.lvl.code })
        }
    }

    @Test
    fun levelGateMatchesTheVectors() {
        val doc = Json.parseToJsonElement(diagFixture("level_cases.json").readText()).jsonObject
        val gates = doc["gate_cases"]!! as kotlinx.serialization.json.JsonArray
        for (g in gates) {
            val o = g.jsonObject
            val threshold = DiagLevel.fromCode(o["threshold"]!!.toString().trim('"'))!!
            val lvl = DiagLevel.fromCode(o["lvl"]!!.toString().trim('"'))!!
            assertEquals(o.toString(), o["on"]!!.toString().toBoolean(), threshold.allows(lvl))
        }
        assertEquals(DiagLevel.INFO, DiagDetail.fromWire("normal")!!.threshold)
    }

    @Test
    fun setThresholdChangesTheGate() {
        install(DiagLevel.INFO)
        Diag.setThreshold(DiagLevel.ERROR)
        Diag.i(DiagEvent.MISSION_STATE)
        assertTrue(sink.records.isEmpty())
        Diag.setThreshold(DiagLevel.DEBUG)
        Diag.d(DiagEvent.RETRY)
        assertEquals(1, sink.records.size)
    }

    @Test
    fun envelopeIsStamped() {
        Diag.i(DiagEvent.MISSION_STATE) { mapOf("from" to "READY", "to" to "FLYING") }
        clock.now += 5
        Diag.e(DiagEvent.REFUSAL) { mapOf("drone" to "d1") }
        val (a, b) = sink.records
        assertEquals(1L, a.seq)
        assertEquals(2L, b.seq)
        assertEquals(1_764_000_000_000L, a.ts)
        assertEquals(1_764_000_000_005L, b.ts)
        assertEquals("a1b2c3d4e5f60718", a.sess)
        assertEquals("1.4.0", a.app)
        assertEquals("android", a.plat)
        assertEquals(1, a.v)
        assertNull(a.cid)
        assertEquals(mapOf("from" to "READY", "to" to "FLYING"), a.f)
    }

    @Test
    fun recordJsonIsCompactWithSortedKeys() {
        Diag.i(DiagEvent.ALERT) { mapOf("score" to 0.5, "lat" to 47.1, "lon" to Double.NaN, "blob" to byteArrayOf(1, 2)) }
        val json = sink.records.single().toJson()
        assertEquals(
            "{\"app\":\"1.4.0\",\"cid\":null,\"ev\":\"alert\",\"f\":{\"blob\":\"[redacted:binary]\",\"lat\":47.1," +
                "\"lon\":null,\"score\":0.5},\"lvl\":\"i\",\"plat\":\"android\",\"seq\":1,\"sess\":\"a1b2c3d4e5f60718\"," +
                "\"ts\":1764000000000,\"v\":1}",
            json,
        )
    }

    @Test
    fun actionStampsEveryRecordAndLogsStartAndEnd() = runBlocking {
        val result = Diag.action("mission.start") {
            Diag.d(DiagEvent.DRONE_TX) { mapOf("drone" to "d1") }
            clock.mono += 42_000_000
            "done"
        }
        assertEquals("done", result)
        val recs = sink.records
        assertEquals(listOf("ui.action", "drone.tx", "ui.action"), recs.map { it.ev })
        val cid = recs[0].cid
        assertNotNull(cid)
        assertTrue(DiagIds.isValid(cid!!))
        assertTrue(recs.all { it.cid == cid })
        assertEquals(mapOf("name" to "mission.start", "phase" to "start"), recs[0].f)
        assertEquals(mapOf("name" to "mission.start", "phase" to "end", "dur_ms" to 42L, "outcome" to "ok"), recs[2].f)
        Diag.i(DiagEvent.MISSION_STATE)
        assertNull(sink.records.last().cid)
    }

    @Test
    fun correlationIdFollowsChildCoroutinesOnOtherThreads() = runBlocking {
        Diag.action("search.start") {
            withContext(Dispatchers.Default) { Diag.i(DiagEvent.MISSION_STATE) }
            // Children of a scope opened inside the action inherit its id.
            coroutineScope {
                val job = launch(Dispatchers.IO) { Diag.i(DiagEvent.LINK_LOST) }
                val deferred = async(Dispatchers.Default) { Diag.currentCid() }
                job.join()
                assertEquals(Diag.currentCid(), deferred.await())
            }
        }
        val recs = sink.records
        assertEquals(4, recs.size)
        assertEquals(1, recs.map { it.cid }.toSet().size)
        assertNotNull(recs[0].cid)
    }

    @Test
    fun nestedActionsCarryTheParent() = runBlocking {
        Diag.action("outer") { Diag.action("inner") { Diag.i(DiagEvent.MISSION_STATE) } }
        val recs = sink.records
        val outer = recs[0].cid!!
        val innerStart = recs[1]
        assertNotEquals(outer, innerStart.cid)
        assertEquals(outer, innerStart.f["parent_cid"])
        assertEquals(innerStart.cid, recs[2].cid)
        assertEquals(outer, recs.last().cid)
    }

    @Test
    fun actionReportsErrorsAndCancellationAndRethrows() = runBlocking {
        try {
            Diag.action("connect") { throw IOException("no route") }
            fail("expected the exception")
        } catch (e: IOException) {
            assertEquals("no route", e.message)
        }
        val end = sink.records.last()
        assertEquals("error", end.f["outcome"])
        assertEquals("java.io.IOException", end.f["error_type"])
        try {
            Diag.action("connect") { throw CancellationException("stop") }
        } catch (_: CancellationException) {
        }
        assertEquals("cancelled", sink.records.last().f["outcome"])
    }

    @Test
    fun blockingActionWorksWithoutCoroutines() {
        val cid = Diag.actionBlocking("tap.land_all") {
            Diag.i(DiagEvent.MISSION_LAND_ALL) { mapOf("reason" to "user") }
            Diag.currentCid()
        }
        assertEquals(3, sink.records.size)
        assertTrue(sink.records.all { it.cid == cid })
        assertNull(Diag.currentCid())
    }

    @Test
    fun actionWhileNotInstalledJustRuns() = runBlocking {
        Diag.uninstall()
        assertEquals(7, Diag.action("x") { 7 })
        assertEquals(8, Diag.actionBlocking("x") { 8 })
    }

    @Test
    fun traceLogsEnterAndExit() {
        val r = Diag.trace("onConnectClicked") {
            clock.mono += 3_000_000
            5
        }
        assertEquals(5, r)
        assertEquals(listOf("fn.enter", "fn.exit"), sink.records.map { it.ev })
        assertEquals(mapOf("fn" to "onConnectClicked", "dur_ms" to 3L, "outcome" to "ok"), sink.records[1].f)
        install(DiagLevel.INFO)
        assertEquals(6, Diag.trace("quiet") { 6 })
        assertTrue(sink.records.isEmpty())
    }

    @Test
    fun errorRecordsCarryTypeMessageAndAppFramesOnly() {
        val error = IllegalStateException("boom", IOException("socket closed"))
        error.stackTrace = arrayOf(
            StackTraceElement("java.net.Socket", "connect", "Socket.java", 10),
            StackTraceElement("com.flightrisk.mission.drone.Link", "open", "Link.kt", 42),
        ) + Array(40) { StackTraceElement("com.flightrisk.app.X", "m$it", "X.kt", it) }
        Diag.e(error) { mapOf("where" to "link.open") }
        val f = sink.records.single().f
        assertEquals("error", sink.records.single().ev)
        assertEquals("java.lang.IllegalStateException", f["type"])
        assertEquals("boom | caused by java.io.IOException: socket closed", f["msg"])
        assertEquals("link.open", f["where"])
        @Suppress("UNCHECKED_CAST")
        val stack = f["stack"] as List<String>
        assertEquals(30, stack.size)
        assertEquals("com.flightrisk.mission.drone.Link.open:42", stack[0])
        assertTrue(stack.all { it.startsWith("com.flightrisk.") })
    }

    @Test
    fun aThrowingFieldsLambdaStillLogsWithoutFields() {
        Diag.i(DiagEvent.MISSION_STATE) { error("bad field") }
        assertEquals(emptyMap<String, Any?>(), sink.records.single().f)
        assertEquals(1L, Diag.fieldErrors)
    }

    @Test
    fun aThrowingPipelineNeverReachesTheCaller() {
        Diag.install(DiagPipeline { throw IllegalStateException("disk full") }, DiagConfig(app = "t"), DiagLevel.DEBUG, clock)
        Diag.e(DiagEvent.REFUSAL)
    }

    @Test
    fun eventConstantsMatchTheCatalogue() {
        val doc = Json.parseToJsonElement(diagFixture("events.json").readText()).jsonObject
        val names = doc["events"]!!.jsonObject.keys
        assertEquals(names, DiagEvent.ALL)
    }

    @Test
    fun idsAre64BitHex() {
        assertEquals("000000000000002a", DiagIds.newId { 42L })
        assertEquals("ffffffffffffffff", DiagIds.newId { -1L })
        assertTrue(DiagIds.isValid(DiagIds.newId()))
        assertFalse(DiagIds.isValid("ABC"))
    }

    @Test
    fun sinkAndPosterInterfacesCompose() = runBlocking {
        val sent = ArrayList<DiagPostRequest>()
        val poster = DiagPoster { req ->
            sent.add(req)
            DiagPostResponse(429, mapOf("Retry-After" to "120"))
        }
        val loki = object : LogSink {
            override val name = "grafana"
            var disabled = false

            override suspend fun accept(batch: DiagBatch): SinkResult {
                val res = poster.post(DiagPostRequest("https://127.0.0.1/loki/api/v1/push", emptyMap(), batch.jsonLines().toByteArray()))
                return when (res.status) {
                    in 200..299 -> SinkResult.Accepted
                    429, 503 -> SinkResult.Retry(res.status, res.header("retry-after"))
                    else -> SinkResult.Rejected(res.status)
                }
            }

            override suspend fun flush() {}

            override suspend fun disable(purge: Boolean) {
                disabled = purge
            }
        }
        Diag.i(DiagEvent.MISSION_STATE)
        val result = loki.accept(DiagBatch("b1", sink.records, "0123456789abcdef"))
        assertEquals(SinkResult.Retry(429, "120"), result)
        assertTrue(String(sent.single().body).endsWith("\n"))
        loki.enable()
        loki.disable(purge = true)
        assertTrue(loki.disabled)
    }
}
