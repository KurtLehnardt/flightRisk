package com.flightrisk.mission.plan

import com.flightrisk.mission.params.PhoneParams

/** A horizontal move direction relative to the plan heading; [wire] is the fleet protocol's name. */
enum class MoveDirection(val wire: String, val dxSign: Int, val dySign: Int) {
    FORWARD("forward", 0, 1),
    BACK("back", 0, -1),
    RIGHT("right", 1, 0),
    LEFT("left", -1, 0),
}

/** One relative move of a lane plan, in centimetres. */
data class Move(val direction: MoveDirection, val distanceCm: Int)

/** One drone's zone on the shared grid, its altitude slot and its lanes (`coordinator.ZoneAssignment`). */
data class Zone(
    val droneId: String,
    val xCm: Int,
    val yCm: Int,
    val wCm: Int,
    val hCm: Int,
    val altCm: Int,
    val lanes: List<Move>,
)

/** The zone split of a scale (`coordinator.FleetPlan` of `FleetCoordinator.plan()`), in centimetres. */
data class ZonePlan(val zones: List<Zone>, val widthCm: Int, val depthCm: Int, val gapCm: Int, val stripCm: Int)

/**
 * The coordinator's zone and lane generation (port of `FleetCoordinator.plan()`, `coordinator.py:1090-1140`, with
 * `split_parallel_track_zones`, `generate_parallel_track` and `_split_long_move` of `search.py`).
 *
 * Zones lie side by side across the width, separated by the scale's gap; each takes the next altitude slot in turn.
 * Every zone flies the same parallel track from its own near-left corner: strips along the depth, stepping right,
 * each leg split into moves of the room move range.
 */
object ZonePlanner {
    fun plan(scale: FleetScale, droneIds: List<String>): ZonePlan {
        require(droneIds.isNotEmpty()) { "the plan needs at least one drone" }
        require(droneIds.toSet().size == droneIds.size) { "drone ids must be unique, got $droneIds" }
        require(scale.altSlotsCm.isNotEmpty()) { "the scale has no altitude slot" }
        require(scale.geofenceCm.isFinite() && scale.geofenceCm > 0) { "the scale's geofence must be positive" }
        if (scale.widthCm <= 0 || scale.depthCm <= 0) {
            refuse("coordinator_area_not_positive", scale.widthCm, scale.depthCm)
        }
        if (scale.stripCm <= 0) refuse("coordinator_strip_not_positive", scale.stripCm)
        if (scale.zoneGapCm < 0) refuse("coordinator_zone_gap_negative", scale.zoneGapCm)
        val n = droneIds.size
        val zoneW = Math.floorDiv(scale.widthCm - scale.zoneGapCm * (n - 1), n)
        if (zoneW < PlanParams.moveMinCm(PhoneParams.PROFILE_TELLO)) {
            refuse("coordinator_area_too_narrow", scale.widthCm, n, scale.zoneGapCm)
        }
        // Each drone takes off at its own zone corner, so the sideways offset the reference's splitter adds for a
        // shared launch point is dropped and every zone flies the same pattern.
        val pattern = parallelTrack(zoneW, scale.depthCm, scale.stripCm)
        val zones = droneIds.mapIndexed { i, id ->
            Zone(
                droneId = id,
                xCm = i * (zoneW + scale.zoneGapCm),
                yCm = 0,
                wCm = zoneW,
                hCm = scale.depthCm,
                altCm = scale.altSlotsCm[i % scale.altSlotsCm.size],
                lanes = pattern,
            )
        }
        return ZonePlan(zones, scale.widthCm, scale.depthCm, scale.zoneGapCm, scale.stripCm)
    }

    /** The parallel track (lawnmower) of one zone (`search.generate_parallel_track`, `search.py:139-173`). */
    internal fun parallelTrack(widthCm: Int, depthCm: Int, stripCm: Int): List<Move> {
        val strips = maxOf(1, Math.floorDiv(widthCm, stripCm))
        val moves = mutableListOf<Move>()
        var forward = true
        for (i in 0 until strips) {
            moves += splitLongMove(if (forward) MoveDirection.FORWARD else MoveDirection.BACK, depthCm)
            if (i < strips - 1) moves += splitLongMove(MoveDirection.RIGHT, stripCm)
            forward = !forward
        }
        return moves
    }

    /**
     * A leg as moves of at most the longest room move, as long as possible; a remainder shorter than the shortest
     * move is lengthened to it (`search._split_long_move`, `search.py:59-73`).
     */
    internal fun splitLongMove(direction: MoveDirection, totalCm: Int): List<Move> {
        val shortest = PlanParams.moveMinCm(PhoneParams.PROFILE_TELLO)
        val longest = PlanParams.roomMoveMaxCm()
        val moves = mutableListOf<Move>()
        var remaining = totalCm
        while (remaining > 0) {
            val segment = maxOf(shortest, minOf(remaining, longest))
            moves += Move(direction, segment)
            remaining -= segment
        }
        return moves
    }
}
