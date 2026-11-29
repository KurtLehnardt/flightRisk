package com.flightrisk.mission.plan

import com.flightrisk.mission.machine.DroneRoute
import com.flightrisk.mission.params.PhoneParams

/** The MAVLink commands a phone mission uses, with their `MAV_CMD` numbers (https://mavlink.io/en/messages/common.html). */
enum class MavCommand(val id: Int) {
    NAV_WAYPOINT(16),
    NAV_RETURN_TO_LAUNCH(20),
    NAV_TAKEOFF(22),
    DO_CHANGE_SPEED(178),
}

/**
 * One item of a drone's GPS mission, in plan order (no home placeholder: the ArduPilot adapter adds one at sequence 0).
 * Every item is flown in `MAV_FRAME_GLOBAL_RELATIVE_ALT_INT` ([FRAME]). [latE7], [lonE7] and [altCm] are 0 for items
 * without a position; [speedCmS] is set only on `DO_CHANGE_SPEED` (a ground speed).
 */
data class MissionItem(
    val command: MavCommand,
    val latE7: Int = 0,
    val lonE7: Int = 0,
    val altCm: Int = 0,
    val speedCmS: Int? = null,
) {
    companion object {
        /** `MAV_FRAME_GLOBAL_RELATIVE_ALT_INT`: latitude and longitude times 10^7, altitude above home. */
        const val FRAME = 6
    }
}

/**
 * One drone's part of a mission plan.
 *
 * [homeXCm] and [homeYCm] are its takeoff point in the plan frame (drone 1's home is the origin). [moves] are its
 * zone's relative moves (what a room drone flies); [path] is the plan-frame points they reach, starting at the home.
 * [items] is its GPS mission (empty on the room scale). [laneItems] is the index of the first item (GPS) or move
 * (room) of each lane, and [rtlItem] the index of the final return item (GPS only), as the reducer's plan input wants
 * them (spec section 4.5).
 */
data class DronePlan(
    val id: String,
    val slotCm: Int,
    val ceilingCm: Int,
    val homeXCm: Int,
    val homeYCm: Int,
    val geofenceCm: Int,
    val moves: List<Move>,
    val path: List<FramePoint>,
    val items: List<MissionItem>,
    val laneItems: List<Int>,
    val rtlItem: Int?,
) : DroneRoute

/**
 * A planned mission. [ceilingNeedsConfirmation] is true when the derived ceiling is above the registry's default
 * ceiling, which the registry only allows after the less-safe confirmation (plan section 2.4).
 */
data class MissionPlan(
    val profile: String,
    val environment: String,
    val anchor: PlanAnchor?,
    val scale: FleetScale,
    val zones: ZonePlan,
    val drones: List<DronePlan>,
    val ceilingCm: Int,
    val ceilingNeedsConfirmation: Boolean,
)

/**
 * What the user asked for. [profile] is the registry profile the adapters declare. [droneIds] are in takeoff order.
 * [altitudeLimitCm] is the mission's altitude limit (spec section 6.3). A field plan needs [areaM] and [anchor]
 * (drone 1's home and the search heading); [heightCm] is the lowest slot (null: the registry's), and [camera],
 * [overlap] and [geofenceM] are optional. A room plan takes none of the field inputs.
 */
data class MissionPlanRequest(
    val profile: String,
    val droneIds: List<String>,
    val altitudeLimitCm: Int,
    val anchor: PlanAnchor? = null,
    val areaM: AreaM? = null,
    val heightCm: Int? = null,
    val camera: CameraValues? = null,
    val overlap: Double? = null,
    val geofenceM: Double? = null,
)

/**
 * The phone's lane planner (plan section 2.3, spec section 3): the ported scale and zone split, plus the phone's
 * rules on top: registry field slots, one takeoff point per zone, the ceiling check, and each drone's GPS mission or
 * room moves with the reducer's lane and return indices.
 */
object MissionPlanner {
    fun plan(request: MissionPlanRequest): MissionPlan {
        val profile = request.profile
        val environment = Environments.environmentOf(profile)
        val ids = request.droneIds
        val n = ids.size
        if (n < 1) refuse("drones_not_positive", n)
        val maxDrones = if (environment == Environments.ROOM) PhoneParams.MAX_TELLO_DRONES else PhoneParams.MAX_MAVLINK_DRONES
        if (n > maxDrones) refuse("too_many_drones", n, maxDrones)
        val scale = if (environment == Environments.ROOM) {
            val given = FieldOptions(
                areaM = request.areaM,
                altSlotsM = request.heightCm?.let { listOf(it / 100.0) },
                overlap = request.overlap,
                geofenceM = request.geofenceM,
            )
            scaleFor(environment, n, request.camera, given)
        } else {
            val slots = fieldSlotsCm(n, request.heightCm).map { it / 100.0 }
            val options = FieldOptions(
                areaM = request.areaM,
                altSlotsM = slots,
                overlap = request.overlap,
                geofenceM = request.geofenceM,
            )
            scaleFor(environment, n, request.camera, options)
        }
        val anchor = request.anchor
        if (environment == Environments.FIELD && anchor == null) refuse("anchor_missing")
        val zones = ZonePlanner.plan(scale, ids)

        val ceilingCm = zones.zones.maxOf { it.altCm } + PlanParams.num("envelope.ceiling_margin_cm", profile).toInt()
        if (ceilingCm > request.altitudeLimitCm) {
            refuse("ceiling_above_altitude_limit", ceilingCm, request.altitudeLimitCm)
        }
        val ceilingNeedsConfirmation = ceilingCm > PlanParams.num("envelope.ceiling_cm", profile)
        val geofenceCm = minOf(
            kotlin.math.ceil(scale.geofenceCm),
            PlanParams.num("envelope.max_geofence_cm", profile),
        ).toInt()
        val origin = zones.zones[0]
        val drones = zones.zones.map { zone ->
            val homeX = zone.xCm - origin.xCm
            val homeY = zone.yCm - origin.yCm
            val path = pathOf(zone.lanes)
            val laneStarts = laneStarts(zone.lanes)
            if (environment == Environments.FIELD) {
                val items = gpsItems(anchor!!, homeX, homeY, zone, path, laneStarts, profile)
                DronePlan(
                    id = zone.droneId, slotCm = zone.altCm, ceilingCm = ceilingCm, homeXCm = homeX, homeYCm = homeY,
                    geofenceCm = geofenceCm, moves = zone.lanes, path = path, items = items.items,
                    laneItems = items.laneItems, rtlItem = items.items.lastIndex,
                )
            } else {
                DronePlan(
                    id = zone.droneId, slotCm = zone.altCm, ceilingCm = ceilingCm, homeXCm = homeX, homeYCm = homeY,
                    geofenceCm = geofenceCm, moves = zone.lanes, path = path, items = emptyList(),
                    laneItems = laneStarts.map { it.first }, rtlItem = null,
                )
            }
        }
        return MissionPlan(profile, environment, anchor, scale, zones, drones, ceilingCm, ceilingNeedsConfirmation)
    }

    /** The points the moves reach from the home, the home first. */
    internal fun pathOf(moves: List<Move>): List<FramePoint> {
        var x = 0.0
        var y = 0.0
        val points = mutableListOf(FramePoint(x, y))
        for (m in moves) {
            x += m.direction.dxSign * m.distanceCm
            y += m.direction.dySign * m.distanceCm
            points += FramePoint(x, y)
        }
        return points
    }

    /**
     * The lanes of a move list as (first move, last move) index pairs: a lane is a maximal run of along-track moves
     * in one direction; the sideways moves between lanes are connectors.
     */
    internal fun laneStarts(moves: List<Move>): List<Pair<Int, Int>> {
        val lanes = mutableListOf<Pair<Int, Int>>()
        var i = 0
        while (i < moves.size) {
            val d = moves[i].direction
            if (d == MoveDirection.FORWARD || d == MoveDirection.BACK) {
                var j = i
                while (j + 1 < moves.size && moves[j + 1].direction == d) j++
                lanes += Pair(i, j)
                i = j + 1
            } else {
                i++
            }
        }
        return lanes
    }

    private class GpsMission(val items: List<MissionItem>, val laneItems: List<Int>)

    /**
     * A drone's GPS mission: `NAV_TAKEOFF` to its slot over its home, `DO_CHANGE_SPEED` to `move.speed_cm_s`, a
     * waypoint at both ends of every lane (the collinear moves of a lane merged), and `NAV_RETURN_TO_LAUNCH`.
     */
    private fun gpsItems(
        anchor: PlanAnchor,
        homeX: Int,
        homeY: Int,
        zone: Zone,
        path: List<FramePoint>,
        lanes: List<Pair<Int, Int>>,
        profile: String,
    ): GpsMission {
        fun at(p: FramePoint): LatLon = frameToLatLon(anchor, homeX + p.x, homeY + p.y)
        val home = at(path[0])
        val items = mutableListOf(
            MissionItem(MavCommand.NAV_TAKEOFF, home.latE7, home.lonE7, zone.altCm),
            MissionItem(MavCommand.DO_CHANGE_SPEED, speedCmS = PlanParams.num("move.speed_cm_s", profile).toInt()),
        )
        val laneItems = mutableListOf<Int>()
        for ((first, last) in lanes) {
            laneItems += items.size
            for (p in listOf(path[first], path[last + 1])) {
                val ll = at(p)
                items += MissionItem(MavCommand.NAV_WAYPOINT, ll.latE7, ll.lonE7, zone.altCm)
            }
        }
        items += MissionItem(MavCommand.NAV_RETURN_TO_LAUNCH)
        return GpsMission(items, laneItems)
    }
}
