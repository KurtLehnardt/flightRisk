package com.flightrisk.mission.machine

import com.flightrisk.mission.MissionFixtures
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.boolean
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.int
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.long
import kotlinx.serialization.json.longOrNull
import kotlinx.serialization.json.put
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import org.junit.runner.RunWith
import org.junit.runners.Parameterized

/**
 * Replays every case of `mission_scenarios.json` (spec section 9) on the reducer. Each case runs
 * its prelude's steps, then its own, on one fresh state, and every step is checked.
 */
@RunWith(Parameterized::class)
class MissionScenariosTest(private val caseId: String, private val case: JsonObject) {
    @Test
    fun replays() {
        var state = initialState()
        val steps = preludeSteps(case["prelude"]?.takeUnless { it is JsonNull }?.jsonPrimitive?.content) +
            case.getValue("steps").jsonArray.map { it.jsonObject }
        for ((index, stepJson) in steps.withIndex()) {
            val t = stepJson.getValue("t").jsonPrimitive.long
            val where = "$caseId step $index (t=$t)"
            val result = step(state, ScenarioJson.event(stepJson.getValue("event").jsonObject), t)
            state = result.state
            ScenarioJson.checkStep(where, stepJson, result)
        }
    }

    companion object {
        private val doc: JsonObject = Json.parseToJsonElement(MissionFixtures.text("mission_scenarios.json")).jsonObject

        @JvmStatic
        @Parameterized.Parameters(name = "{0}")
        fun cases(): List<Array<Any>> = doc.getValue("cases").jsonArray.map {
            val case = it.jsonObject
            arrayOf(case.getValue("id").jsonPrimitive.content, case)
        }

        private fun preludeSteps(name: String?): List<JsonObject> {
            if (name == null) return emptyList()
            val prelude = doc.getValue("preludes").jsonObject.getValue(name).jsonObject
            val parent = prelude["extends"]?.takeUnless { it is JsonNull }?.jsonPrimitive?.content
            return preludeSteps(parent) + prelude.getValue("steps").jsonArray.map { it.jsonObject }
        }

        val plans: JsonObject get() = doc.getValue("plans").jsonObject
    }
}

/** Reads the case format of spec section 9 and renders reducer output in it. */
internal object ScenarioJson {
    private val snapshotKeys = setOf(
        "airborne", "armed", "x_cm", "y_cm", "alt_cm", "battery_pct", "battery_at_ms", "mode", "commanded",
        "mission_item", "lat_e7", "lon_e7",
    )

    private fun JsonObject.str(key: String): String = getValue(key).jsonPrimitive.content

    private fun JsonObject.intOrNull(key: String): Int? = this[key]?.takeUnless { it is JsonNull }?.jsonPrimitive?.int

    fun planInput(o: JsonObject): PlanInput = PlanInput(
        mission = o.str("mission"),
        takeoffStaggerMs = o.getValue("takeoff_stagger_ms").jsonPrimitive.long,
        capAck = o.getValue("cap_ack").jsonPrimitive.boolean,
        drones = o.getValue("drones").jsonArray.map { it.jsonObject }.map { d ->
            PlanDrone(
                id = d.str("id"),
                kind = requireNotNull(DroneKind.fromWire(d.str("kind"))),
                slotCm = d.getValue("slot_cm").jsonPrimitive.int,
                ceilingCm = d.getValue("ceiling_cm").jsonPrimitive.int,
                homeXCm = d.getValue("home_x_cm").jsonPrimitive.int,
                homeYCm = d.getValue("home_y_cm").jsonPrimitive.int,
                geofenceCm = d.getValue("geofence_cm").jsonPrimitive.int,
                fenceMarginCm = d.getValue("fence_margin_cm").jsonPrimitive.int,
                floorPct = d.getValue("floor_pct").jsonPrimitive.int,
                criticalPct = d.getValue("critical_pct").jsonPrimitive.int,
                batteryStaleMs = d["battery_stale_ms"]?.jsonPrimitive?.longOrNull,
                laneItems = d.getValue("lane_items").jsonArray.map { it.jsonPrimitive.int },
                rtlItem = d.intOrNull("rtl_item"),
            )
        },
    )

    private fun <T> field(o: JsonObject, key: String, read: (JsonPrimitive) -> T?): Field<T> {
        val value = o[key] ?: return Field.Keep
        return Field.Set(if (value is JsonNull) null else read(value.jsonPrimitive))
    }

    fun update(o: JsonObject): TelemetryUpdate {
        val unknown = o.keys - snapshotKeys
        check(unknown.isEmpty()) { "Unknown snapshot keys: $unknown" }
        return TelemetryUpdate(
            airborne = field(o, "airborne") { it.booleanOrNull },
            armed = field(o, "armed") { it.booleanOrNull },
            xCm = field(o, "x_cm") { it.intOrNull },
            yCm = field(o, "y_cm") { it.intOrNull },
            altCm = field(o, "alt_cm") { it.intOrNull },
            batteryPct = field(o, "battery_pct") { it.intOrNull },
            batteryAtMs = field(o, "battery_at_ms") { it.longOrNull },
            mode = field(o, "mode") { it.content },
            commanded = field(o, "commanded") { it.booleanOrNull },
            missionItem = field(o, "mission_item") { it.intOrNull },
            latE7 = field(o, "lat_e7") { it.intOrNull },
            lonE7 = field(o, "lon_e7") { it.intOrNull },
        )
    }

    fun event(o: JsonObject): Event = when (val type = o.str("type")) {
        "LinkUp" -> Event.LinkUp(o.str("id"), requireNotNull(DroneKind.fromWire(o.str("kind"))))
        "LinkDown" -> Event.LinkDown(o.str("id"))
        "Plan" -> Event.Plan(
            planInput(
                if ("plan" in o) {
                    MissionScenariosTest.plans.getValue(o.str("plan")).jsonObject
                } else {
                    o.getValue("input").jsonObject
                },
            ),
        )
        "Check" -> Event.Check
        "PreflightResult" -> Event.PreflightResult(
            o.str("id"),
            o.getValue("problems").jsonArray.map { it.jsonPrimitive.content },
        )
        "Fly" -> Event.Fly(o.getValue("target_set").jsonPrimitive.boolean)
        "EndAll" -> Event.EndAll
        "LandAll" -> Event.LandAll
        "LandOne" -> Event.LandOne(o.str("id"))
        "Resume" -> Event.Resume(o.str("id"))
        "MatchAlert" -> Event.MatchAlert(
            o.str("id"),
            o.getValue("score_pm").jsonPrimitive.int,
            o.intOrNull("lat_e7"),
            o.intOrNull("lon_e7"),
        )
        "NotThem" -> Event.NotThem(o.str("id"))
        "Found" -> Event.Found(o.str("id"), o.intOrNull("lat_e7"), o.intOrNull("lon_e7"))
        "Telemetry" -> Event.Telemetry(o.str("id"), update(o.getValue("snapshot").jsonObject))
        "CommandResult" -> Event.CommandResult(
            o.str("id"),
            requireNotNull(ResultCommand.fromWire(o.str("cmd"))),
            requireNotNull(Outcome.fromWire(o.str("outcome"))),
        )
        "Tick" -> Event.Tick
        "AppStop" -> Event.AppStop
        else -> error("Unknown event type $type")
    }

    /** A drone command in the case form; Upload and Lanes are compared by id. */
    fun commandJson(c: DroneCommand): JsonObject = buildJsonObject {
        put("cmd", c::class.simpleName)
        put("id", c.id)
        when (c) {
            is DroneCommand.Takeoff -> put("slot_cm", c.slotCm)
            is DroneCommand.ReturnHome -> put("cause", c.cause.wire)
            is DroneCommand.Land -> put("cause", c.cause.wire)
            else -> Unit
        }
    }

    private fun value(v: Any?): JsonElement = when (v) {
        null -> JsonNull
        is Boolean -> JsonPrimitive(v)
        is Number -> JsonPrimitive(v)
        is String -> JsonPrimitive(v)
        is List<*> -> JsonArray(v.map { value(it) })
        else -> error("Unexpected log value $v")
    }

    fun logJson(c: Command.Log): JsonObject = buildJsonObject {
        put("kind", c.entry.kind)
        put("drone", c.entry.drone?.let { JsonPrimitive(it) } ?: JsonNull)
        put("data", JsonObject(c.entry.data.mapValues { value(it.value) }))
    }

    fun checkStep(where: String, expected: JsonObject, result: Step) {
        val commands = result.commands.filterIsInstance<DroneCommand>().map { commandJson(it) }
        val logs = result.commands.filterIsInstance<Command.Log>().map { logJson(it) }
        assertEquals("every command is a drone command or a log", result.commands.size, commands.size + logs.size)
        assertEquals("$where: commands", expected["commands"]?.jsonArray?.toList() ?: emptyList<JsonElement>(), commands)
        expected["logs"]?.let { assertEquals("$where: logs", it.jsonArray.toList(), logs) }
        expected["mission"]?.let { assertEquals("$where: mission state", it.jsonPrimitive.content, result.state.phase.name) }
        expected["drones"]?.jsonObject?.forEach { (id, label) ->
            val drone = result.state.drone(id) ?: return@forEach fail("$where: drone $id is not registered")
            assertEquals("$where: drone $id", label.jsonPrimitive.content, drone.state.label)
        }
        expected["land_all_enabled"]?.let {
            assertEquals("$where: land_all_enabled", it.jsonPrimitive.boolean, landAllEnabled(result.state))
        }
        expected["cap_ack"]?.let { assertEquals("$where: cap_ack", it.jsonPrimitive.boolean, result.state.capAck) }
    }
}

/** Reducer properties beyond the case file. */
class MissionReducerTest {
    private fun plan(name: String) = ScenarioJson.planInput(MissionScenariosTest.plans.getValue(name).jsonObject)

    private fun registered(plan: PlanInput): MissionState {
        var state = initialState()
        for (d in plan.drones) state = step(state, Event.LinkUp(d.id, d.kind), 0).state
        return step(state, Event.Plan(plan), 0).state
    }

    @Test
    fun theCaseFileHasCases() {
        assertTrue(MissionScenariosTest.cases().size >= 50)
    }

    /** Spec 4.7 `M-QUIET`: telemetry, ticks and alerts alone never command a drone on the ground before Fly. */
    @Test
    fun neverCommandsWithoutATrigger() {
        val plan = plan("mav2")
        var state = registered(plan)
        val noisy = TelemetryUpdate(
            batteryPct = Field.Set(1), batteryAtMs = Field.Set(0L), altCm = Field.Set(99999), xCm = Field.Set(99999),
            yCm = Field.Set(-99999), commanded = Field.Set(false), airborne = Field.Set(true), armed = Field.Set(true),
            missionItem = Field.Set(3),
        )
        plan.drones.forEachIndexed { index, d ->
            val t = (index + 1) * 10_000L
            for (event in listOf(
                Event.Telemetry(d.id, noisy),
                Event.Tick,
                Event.MatchAlert(d.id, 990, 1, 2),
                Event.NotThem(d.id),
                Event.Found(d.id, 1, 2),
                Event.EndAll,
                Event.Fly(true),
            )) {
                val result = step(state, event, t)
                state = result.state
                assertEquals("$event", emptyList<Command>(), result.commands.filterIsInstance<DroneCommand>())
            }
        }
    }

    /** Upload and Lanes carry the planner's route unchanged. */
    @Test
    fun uploadCarriesTheRouteUnchanged() {
        val route = object : DroneRoute {}
        val base = plan("mav1")
        val plan = base.copy(drones = base.drones.map { it.copy(route = route) })
        var state = registered(plan)
        state = step(state, Event.Check, 1).state
        state = step(state, Event.PreflightResult("d1", emptyList()), 2).state
        val fly = step(state, Event.Fly(true), 3)
        val upload = fly.commands.filterIsInstance<DroneCommand.Upload>().single()
        assertTrue(upload.route === route)
    }

    /** The step never mutates its input state. */
    @Test
    fun stepLeavesTheInputUnchanged() {
        val before = registered(plan("mav1"))
        val copy = before.copy()
        step(before, Event.LandAll, 5)
        assertEquals(copy, before)
        assertEquals(MissionPhase.PLANNED, before.phase)
    }
}
