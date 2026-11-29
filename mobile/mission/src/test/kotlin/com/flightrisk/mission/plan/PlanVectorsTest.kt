package com.flightrisk.mission.plan

import com.flightrisk.mission.MissionFixtures
import com.flightrisk.mission.machine.DroneRoute
import com.flightrisk.mission.params.PhoneParams
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.double
import kotlinx.serialization.json.doubleOrNull
import kotlinx.serialization.json.int
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import java.io.File
import org.junit.Assert
import org.junit.Test

/** Every case of `plan_vectors.json` and the `frame` cases of `plan_geometry_vectors.json`, from the Python reference. */
class PlanVectorsTest {
    private val vectors = Json.parseToJsonElement(MissionFixtures.text("plan_vectors.json")).jsonObject
    private val tol = vectors.getValue("tolerances").jsonObject
    private val tolCm = tol.getValue("cm").jsonPrimitive.double
    private val tolLatLon = tol.getValue("latlon_deg").jsonPrimitive.double
    private val tolFrameCm = tol.getValue("frame_cm").jsonPrimitive.double

    private fun assertEquals(expected: Any?, actual: Any?, message: String = "") = Assert.assertEquals(message, expected, actual)

    private fun assertTrue(condition: Boolean, message: String = "") = Assert.assertTrue(message, condition)

    private fun fail(message: String): Nothing = Assert.fail(message).let { throw AssertionError(message) }

    private fun near(label: String, expected: JsonElement?, actual: Double?, tolerance: Double) {
        if (expected == null || expected is JsonNull) {
            assertEquals(null, actual, label)
        } else {
            val e = expected.jsonPrimitive.double
            assertTrue(actual != null && Math.abs(e - actual) <= tolerance, "$label: expected $e, got $actual")
        }
    }

    private fun nums(e: JsonElement): List<Double> = e.jsonArray.map { it.jsonPrimitive.double }

    private fun optionsOf(input: JsonObject): Pair<CameraValues?, FieldOptions> {
        val camera = input["camera"]?.jsonObject?.let {
            CameraValues(
                it["hfov_deg"]?.jsonPrimitive?.doubleOrNull,
                it["width_px"]?.jsonPrimitive?.doubleOrNull?.toInt(),
                it["height_px"]?.jsonPrimitive?.doubleOrNull?.toInt(),
            )
        }
        // The reference defaults a field area to 60 x 60 m; the phone planner requires one, so the vectors supply it.
        val area = input["area_m"]?.let { nums(it) }?.let { AreaM(it[0], it[1]) }
            ?: if (input["environment"]?.jsonPrimitive?.content == "field") AreaM(60.0, 60.0) else null
        val options = FieldOptions(
            areaM = area,
            // The reference's own default slots are 15 and 20 m (`fleet_scale.py:161`); the phone follows the registry
            // instead (plan section 2.3), so a vector that leaves the slots out gets the reference's pair here.
            altSlotsM = input["alt_slots_m"]?.let { nums(it) }
                ?: if (input["environment"]?.jsonPrimitive?.content == "field") listOf(15.0, 20.0) else null,
            overlap = input["overlap"]?.jsonPrimitive?.doubleOrNull,
            geofenceM = input["geofence_m"]?.jsonPrimitive?.doubleOrNull,
            zoneGapM = input["zone_gap_m"]?.jsonPrimitive?.doubleOrNull,
        )
        return camera to options
    }

    @Test
    fun refusalIdsAreKnown() {
        val ids = vectors.getValue("refusal_ids").jsonArray.map { it.jsonPrimitive.content }.toSet()
        for (case in vectors.getValue("scale_cases").jsonArray + vectors.getValue("frame_cases").jsonArray) {
            val r = case.jsonObject.getValue("expect").jsonObject["refusal"]?.jsonObject ?: continue
            assertTrue(r.getValue("id").jsonPrimitive.content in ids, case.jsonObject.getValue("id").toString())
        }
    }

    @Test
    fun scaleCases() {
        val cases = vectors.getValue("scale_cases").jsonArray
        assertTrue(cases.size >= 50)
        for (c in cases) {
            val case = c.jsonObject
            val id = case.getValue("id").jsonPrimitive.content
            val input = case.getValue("input").jsonObject
            val expect = case.getValue("expect").jsonObject
            val n = input.getValue("n_drones").jsonPrimitive.int
            val (camera, options) = optionsOf(input)
            val environment = input.getValue("environment").jsonPrimitive.content
            val refusal = expect["refusal"]?.jsonObject
            if (refusal != null) {
                val thrown = runCatching {
                    val scale = scaleFor(environment, n, camera, options)
                    ZonePlanner.plan(scale, (1..n).map { "d$it" })
                }.exceptionOrNull()
                val got = (thrown as? PlanRefusedException)?.refusal?.id
                assertEquals(refusal.getValue("id").jsonPrimitive.content, got, "$id: $thrown")
                continue
            }
            val scale = scaleFor(environment, n, camera, options)
            checkScale(id, expect.getValue("scale").jsonObject, scale)
            val edges = scale.edgeSettings(n)
            val wantEdges = expect.getValue("edge_settings").jsonArray
            assertEquals(wantEdges.size, edges.size, id)
            wantEdges.forEachIndexed { i, e ->
                near("$id edge $i slot", e.jsonObject["alt_slot_m"], edges[i].altSlotM, tolCm)
                near("$id edge $i fence", e.jsonObject["geofence_m"], edges[i].geofenceM, tolCm)
                near("$id edge $i zone x", e.jsonObject["zone_x_m"], edges[i].zoneXM, tolCm)
            }
            val coordinator = expect.getValue("coordinator").jsonObject
            val ids = (1..n).map { "d$it" }
            val coordinatorRefusal = coordinator["refusal"]?.jsonObject
            if (coordinatorRefusal != null) {
                val thrown = runCatching { ZonePlanner.plan(scale, ids) }.exceptionOrNull()
                assertEquals(coordinatorRefusal.getValue("id").jsonPrimitive.content, (thrown as? PlanRefusedException)?.refusal?.id, "$id: $thrown")
            } else {
                checkCoordinator(id, coordinator, ZonePlanner.plan(scale, ids))
            }
        }
    }

    private fun checkScale(id: String, want: JsonObject, got: FleetScale) {
        assertEquals(want.getValue("profile").jsonPrimitive.content, got.environment, id)
        val area = nums(want.getValue("area_cm"))
        assertEquals(area[0].toInt(), got.widthCm, "$id width")
        assertEquals(area[1].toInt(), got.depthCm, "$id depth")
        assertEquals(want.getValue("strip_cm").jsonPrimitive.int, got.stripCm, "$id strip")
        assertEquals(nums(want.getValue("alt_slots_cm")).map { it.toInt() }, got.altSlotsCm, "$id slots")
        near("$id geofence", want["geofence_cm"], got.geofenceCm, tolCm)
        assertEquals(want.getValue("zone_gap_cm").jsonPrimitive.int, got.zoneGapCm, "$id gap")
        val takeoff = want["takeoff_x_cm"]
        if (takeoff == null || takeoff is JsonNull) {
            assertEquals(null, got.takeoffXCm, "$id takeoff")
        } else {
            val w = nums(takeoff)
            val g = got.takeoffXCm ?: fail("$id: no takeoff x")
            assertEquals(w.size, g.size, id)
            w.indices.forEach { near("$id takeoff $it", JsonPrimitive(w[it]), g[it], tolCm) }
        }
        near("$id swath", want["swath_cm"], got.swathCm, tolCm)
        near("$id coverage", want["coverage_fraction"], got.coverageFraction, tolCm)
        assertEquals(want.getValue("coverage_note").jsonPrimitive.content, got.coverageNote, "$id note")
    }

    private fun checkCoordinator(id: String, want: JsonObject, got: ZonePlan) {
        val plan = want.getValue("plan").jsonObject
        assertEquals(plan.getValue("gap_cm").jsonPrimitive.int, got.gapCm, "$id gap")
        assertEquals(plan.getValue("strip_cm").jsonPrimitive.int, got.stripCm, "$id strip")
        val zones = plan.getValue("zones").jsonArray
        assertEquals(zones.size, got.zones.size, id)
        zones.forEachIndexed { i, zj ->
            val z = zj.jsonObject
            val g = got.zones[i]
            assertEquals(z.getValue("drone_id").jsonPrimitive.content, g.droneId, id)
            assertEquals(z.getValue("x_cm").jsonPrimitive.int, g.xCm, "$id zone $i x")
            assertEquals(z.getValue("y_cm").jsonPrimitive.int, g.yCm, "$id zone $i y")
            assertEquals(z.getValue("w_cm").jsonPrimitive.int, g.wCm, "$id zone $i w")
            assertEquals(z.getValue("h_cm").jsonPrimitive.int, g.hCm, "$id zone $i h")
            assertEquals(z.getValue("alt_cm").jsonPrimitive.int, g.altCm, "$id zone $i alt")
            val lanes = z.getValue("lanes").jsonArray.map {
                it.jsonObject.getValue("direction").jsonPrimitive.content to it.jsonObject.getValue("distance_cm").jsonPrimitive.int
            }
            assertEquals(lanes, g.lanes.map { it.direction.wire to it.distanceCm }, "$id zone $i lanes")
            val msg = want.getValue("assign_messages").jsonObject.getValue(g.droneId).jsonArray[0].jsonObject
            assertEquals(g.altCm, msg.getValue("alt_cm").jsonPrimitive.int, id)
        }
    }

    private fun anchorOf(a: JsonObject) = PlanAnchor(
        a.getValue("lat").jsonPrimitive.double,
        a.getValue("lon").jsonPrimitive.double,
        a["heading_deg"]?.jsonPrimitive?.let { if (it is JsonNull) Double.NaN else it.double } ?: 0.0,
    )

    @Test
    fun frameCases() {
        val cases = vectors.getValue("frame_cases").jsonArray
        assertTrue(cases.size >= 100)
        for (c in cases) {
            val case = c.jsonObject
            val id = case.getValue("id").jsonPrimitive.content
            val input = case.getValue("input").jsonObject
            val expect = case.getValue("expect").jsonObject
            val refusal = expect["refusal"]?.jsonObject
            if (input.containsKey("lat")) {
                val anchor = anchorOf(input.getValue("anchor").jsonObject)
                val p = latLonToFrame(anchor, input.getValue("lat").jsonPrimitive.double, input.getValue("lon").jsonPrimitive.double)
                near("$id x", expect["x_cm"], p.x, tolFrameCm)
                near("$id y", expect["y_cm"], p.y, tolFrameCm)
                continue
            }
            val x = input.getValue("x_cm").jsonPrimitive.double
            val y = input.getValue("y_cm").jsonPrimitive.double
            if (refusal != null) {
                val thrown = runCatching { frameToLatLon(anchorOf(input.getValue("anchor").jsonObject), x, y) }.exceptionOrNull()
                assertEquals(refusal.getValue("id").jsonPrimitive.content, (thrown as? PlanRefusedException)?.refusal?.id, "$id: $thrown")
                continue
            }
            val anchor = anchorOf(input.getValue("anchor").jsonObject)
            val ll = frameToLatLon(anchor, x, y)
            near("$id lat", expect["lat"], ll.lat, tolLatLon)
            near("$id lon", expect["lon"], ll.lon, tolLatLon)
            val back = latLonToFrame(anchor, ll.lat, ll.lon)
            near("$id back x", expect["back_x_cm"], back.x, tolFrameCm)
            near("$id back y", expect["back_y_cm"], back.y, tolFrameCm)
        }
    }

    @Test
    fun geometryFileFrameCases() {
        val file = File(MissionFixtures.dir.parentFile, "plan_geometry_vectors.json")
        val cases = Json.parseToJsonElement(file.readText()).jsonObject.getValue("frame").jsonArray
        assertTrue(cases.size >= 20)
        for (c in cases) {
            val o = c.jsonObject
            val anchor = anchorOf(o.getValue("anchor").jsonObject)
            val ll = frameToLatLon(anchor, o.getValue("x_cm").jsonPrimitive.double, o.getValue("y_cm").jsonPrimitive.double)
            near("$o lat", o["lat"], ll.lat, tolLatLon)
            near("$o lon", o["lon"], ll.lon, tolLatLon)
        }
    }

    @Test
    fun plannedDronesAreRoutesWithLaneAndReturnIndices() {
        val anchor = PlanAnchor(40.6894, -111.731, 90.0)
        val plan = MissionPlanner.plan(
            MissionPlanRequest(
                profile = PhoneParams.PROFILE_GENERIC, droneIds = listOf("d1", "d2"), altitudeLimitCm = 12_000,
                anchor = anchor, areaM = AreaM(80.0, 50.0),
            ),
        )
        assertEquals(2, plan.drones.size)
        for (d in plan.drones) {
            val route: DroneRoute = d
            assertTrue(route is DronePlan)
            assertTrue(d.laneItems.isNotEmpty())
            assertEquals(d.items.lastIndex, d.rtlItem)
            assertEquals(MavCommand.NAV_RETURN_TO_LAUNCH, d.items.last().command)
            assertEquals(MavCommand.NAV_TAKEOFF, d.items.first().command)
            assertTrue(d.laneItems.all { d.items[it].command == MavCommand.NAV_WAYPOINT })
        }
        assertTrue(plan.drones[0].slotCm < plan.drones[1].slotCm)
    }

    @Test
    fun roomPlanHasMovesAndNoReturnItem() {
        val plan = MissionPlanner.plan(
            MissionPlanRequest(profile = PhoneParams.PROFILE_TELLO, droneIds = listOf("d1"), altitudeLimitCm = 1000),
        )
        val d = plan.drones.single()
        assertTrue(d.items.isEmpty())
        assertEquals(null, d.rtlItem)
        assertTrue(d.laneItems.isNotEmpty())
        assertTrue(d.moves.size > d.laneItems.size)
    }
}
