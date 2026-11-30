package com.flightrisk.mission.plan

import com.flightrisk.mission.params.ParamBound
import com.flightrisk.mission.params.ParamValue
import com.flightrisk.mission.params.PhoneParams

/** The two plan scales, named as the reference's envelope profiles (`safety.ROOM_LIMITS`, `safety.FIELD_LIMITS`). */
object Environments {
    const val ROOM = "room"
    const val FIELD = "field"

    /** The registry profile column whose values a scale uses (`safety._registry_profile`). */
    fun profileOf(environment: String): String = when (environment) {
        ROOM -> PhoneParams.PROFILE_TELLO
        FIELD -> PhoneParams.PROFILE_GENERIC
        else -> refuse("environment_unknown")
    }

    /** The scale a unit flies, from the profile its adapter declares. */
    fun environmentOf(profile: String): String = when (profile) {
        PhoneParams.PROFILE_TELLO -> ROOM
        PhoneParams.PROFILE_GENERIC -> FIELD
        else -> refuse("profile_unknown", subject = profile)
    }
}

/** Registry reads for the planner. Every number comes from the generated [PhoneParams]. */
internal object PlanParams {
    private fun row(id: String) = PhoneParams.rowsById[id] ?: error("PhoneParams has no row $id")

    fun num(id: String, profile: String): Double = when (val v = row(id).defaults[profile]) {
        is ParamValue.Num -> v.value
        else -> error("registry row $id has no number for $profile: $v")
    }

    fun nums(id: String, profile: String): List<Double> = when (val v = row(id).defaults[profile]) {
        is ParamValue.Nums -> v.values
        else -> error("registry row $id has no number list for $profile: $v")
    }

    fun bound(id: String, profile: String): ParamBound =
        row(id).bounds[profile] ?: error("registry row $id has no bound for $profile")

    private fun numOrNull(id: String, profile: String): Double? =
        (PhoneParams.rowsById[id]?.defaults?.get(profile) as? ParamValue.Num)?.value

    /**
     * The shortest single move (registry row `move.min_cm`). The generated [PhoneParams] does not export that row
     * yet; until it does, the registry value (20 cm in both columns, `table.py:300-301`) stands here, and the
     * exported value replaces it as soon as the row is added to the export.
     */
    fun moveMinCm(profile: String): Int = (numOrNull("move.min_cm", profile) ?: 20.0).toInt()

    /**
     * The longest single move of the room scale (registry row `move.max_cm`, `tello` column), with the same interim
     * rule as [moveMinCm]: 500 cm (`table.py:302-303`). Only the room value is needed: the coordinator segments
     * every zone's lanes with the room move range (`search.py:59-73`, called without limits by `coordinator.py:1113`).
     */
    fun roomMoveMaxCm(): Int = (numOrNull("move.max_cm", PhoneParams.PROFILE_TELLO) ?: 500.0).toInt()
}
