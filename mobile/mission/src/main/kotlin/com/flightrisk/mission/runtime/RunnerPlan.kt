package com.flightrisk.mission.runtime

import com.flightrisk.mission.checks.BatteryRules
import com.flightrisk.mission.drone.mavlink.HomePoint
import com.flightrisk.mission.drone.tello.TelloMove
import com.flightrisk.mission.drone.tello.TelloMoves
import com.flightrisk.mission.machine.DroneKind
import com.flightrisk.mission.machine.PlanDrone
import com.flightrisk.mission.machine.PlanInput
import com.flightrisk.mission.params.PhoneParams
import com.flightrisk.mission.plan.DronePlan
import com.flightrisk.mission.plan.MavCommand
import com.flightrisk.mission.plan.MissionPlan
import com.flightrisk.mission.plan.PlanParams
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import com.flightrisk.mission.drone.mavlink.MissionItem as MavItem

/**
 * What the planner does not know and a mission needs to run: the mission id (a UUID, it names the log file), the
 * altitude limit of this mission, whether the regulatory cap is on, the cap-off acknowledgement, and any return
 * floor the user changed per drone (a drone without an entry keeps the registry default).
 */
data class MissionSetup(
    val mission: String,
    val altitudeLimitCm: Int,
    val capOn: Boolean = true,
    val capAck: Boolean = false,
    val floorPct: Map<String, Int> = emptyMap(),
    /** `plan.takeoff_stagger_s` times 1000 when null. */
    val takeoffStaggerMs: Long? = null,
)

/**
 * The bridge from the planner's output to the reducer's plan input, and from the planner's route to what each
 * adapter flies. There is one route model: the planner's [DronePlan], which the reducer carries unchanged in
 * `Upload` and `Lanes`. The adapters keep their own input types ([TelloMoves], the MAVLink client's items), and the
 * runner derives them here, at the last moment, from that one [DronePlan].
 */
object RunnerPlan {
    /** The reducer's plan input for [plan] (spec section 4.5), one entry per drone in takeoff order. */
    fun input(plan: MissionPlan, setup: MissionSetup): PlanInput {
        val profile = plan.profile
        val kind = kindOf(profile)
        val stagger = setup.takeoffStaggerMs ?: (PlanParams.num("plan.takeoff_stagger_s", profile) * 1000).toLong()
        val gps = kind == DroneKind.MAVLINK
        return PlanInput(
            mission = setup.mission,
            takeoffStaggerMs = stagger,
            capAck = setup.capAck,
            drones = plan.drones.map { d ->
                PlanDrone(
                    id = d.id,
                    kind = kind,
                    slotCm = d.slotCm,
                    ceilingCm = d.ceilingCm,
                    homeXCm = d.homeXCm,
                    homeYCm = d.homeYCm,
                    geofenceCm = d.geofenceCm,
                    fenceMarginCm = if (gps) PlanParams.num("envelope.fence_breach_margin_cm", profile).toInt() else 0,
                    floorPct = setup.floorPct[d.id] ?: BatteryRules.defaultFloorPct(profile),
                    criticalPct = BatteryRules.criticalPct(profile),
                    batteryStaleMs = if (gps) (PlanParams.num("link.drone_stale_s", profile) * 1000).toLong() else null,
                    laneItems = d.laneItems,
                    rtlItem = d.rtlItem,
                    route = d,
                )
            },
        )
    }

    fun kindOf(profile: String): DroneKind = when (profile) {
        PhoneParams.PROFILE_TELLO -> DroneKind.TELLO
        else -> DroneKind.MAVLINK
    }

    /** The moves the Tello adapter flies, from the planner's route. */
    fun telloMoves(route: DronePlan): TelloMoves = TelloMoves(
        moves = route.moves.map { TelloMove(it.direction.wire, it.distanceCm) },
        homeXCm = route.homeXCm,
        homeYCm = route.homeYCm,
        ceilingCm = route.ceilingCm,
    )

    /** The mission items the MAVLink client uploads, from the planner's route. */
    fun mavItems(route: DronePlan): List<MavItem> = route.items.map { item ->
        when (item.command) {
            MavCommand.NAV_TAKEOFF -> MavItem.Takeoff(item.latE7, item.lonE7, item.altCm)
            MavCommand.DO_CHANGE_SPEED -> MavItem.Speed(requireNotNull(item.speedCmS) { "speed item without a speed" })
            MavCommand.NAV_WAYPOINT -> MavItem.Waypoint(item.latE7, item.lonE7, item.altCm)
            MavCommand.NAV_RETURN_TO_LAUNCH -> MavItem.Return
        }
    }

    /** The home the ArduPilot placeholder takes: the mission's takeoff point. Null for a route without a takeoff item. */
    fun homePoint(route: DronePlan): HomePoint? =
        route.items.firstOrNull { it.command == MavCommand.NAV_TAKEOFF }?.let { HomePoint(it.latE7, it.lonE7) }

    /**
     * The plan as the contract's `fleet_plan` payload (plan section 2.3), so the existing canvas draws it unchanged:
     * the JSON of `coordinator.FleetPlan.to_dict()`, which the contract's `FleetPlan.fromJson` reads. The mission
     * module has no dependency on the contract module, so the app parses this object with that function.
     */
    fun fleetPlanJson(plan: MissionPlan): JsonObject {
        val zones = plan.zones
        return JsonObject(
            mapOf(
                "zones" to JsonArray(
                    zones.zones.map { z ->
                        JsonObject(
                            mapOf(
                                "drone_id" to JsonPrimitive(z.droneId),
                                "x_cm" to JsonPrimitive(z.xCm),
                                "y_cm" to JsonPrimitive(z.yCm),
                                "w_cm" to JsonPrimitive(z.wCm),
                                "h_cm" to JsonPrimitive(z.hCm),
                                "alt_cm" to JsonPrimitive(z.altCm),
                                "lanes" to JsonArray(
                                    z.lanes.map { m ->
                                        JsonObject(
                                            mapOf(
                                                "direction" to JsonPrimitive(m.direction.wire),
                                                "distance_cm" to JsonPrimitive(m.distanceCm),
                                            ),
                                        )
                                    },
                                ),
                            ),
                        )
                    },
                ),
                "grid" to JsonObject(
                    mapOf(
                        "x_cm" to JsonPrimitive(0),
                        "y_cm" to JsonPrimitive(0),
                        "w_cm" to JsonPrimitive(zones.widthCm),
                        "h_cm" to JsonPrimitive(zones.depthCm),
                    ),
                ),
                "gap_cm" to JsonPrimitive(zones.gapCm),
                "strip_cm" to JsonPrimitive(zones.stripCm),
                "uncovered" to JsonArray(emptyList()),
            ),
        )
    }
}
