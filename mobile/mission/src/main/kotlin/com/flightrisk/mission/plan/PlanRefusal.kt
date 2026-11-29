package com.flightrisk.mission.plan

/**
 * Why the planner refused an input.
 *
 * [id] is a stable refusal id: one of the ids of `tests/fixtures/mission_core/plan_vectors.json` (derived there from
 * the Python reference's `ValueError` text) or one of [PHONE_IDS]. [values] are the numbers the Python reference
 * names in its message, in the same order, so a screen can word the refusal itself. [subject] names the field or
 * fields the refusal is about when the reference names them, for example `width_px` or `height_px, width_px`.
 */
data class PlanRefusal(val id: String, val values: List<Double> = emptyList(), val subject: String? = null) {
    companion object {
        /**
         * Refusal ids the phone adds to the reference's: a field plan needs an area and an anchor, the profile must
         * be known, the fleet size is capped per profile, the ceiling must stay within the altitude limit, and a
         * scale the coordinator cannot lay out is refused rather than crashing.
         */
        val PHONE_IDS: List<String> = listOf(
            "area_missing",
            "anchor_missing",
            "profile_unknown",
            "too_many_drones",
            "ceiling_above_altitude_limit",
            "coordinator_area_not_positive",
            "coordinator_strip_not_positive",
        )
    }
}

/** Thrown by the planner functions, as the Python reference raises `ValueError`. */
class PlanRefusedException(val refusal: PlanRefusal) : IllegalArgumentException(
    "plan refused: ${refusal.id}" +
        (if (refusal.values.isEmpty()) "" else " ${refusal.values}") +
        (refusal.subject?.let { " ($it)" } ?: ""),
)

internal fun refuse(id: String, vararg values: Number, subject: String? = null): Nothing =
    throw PlanRefusedException(PlanRefusal(id, values.map { it.toDouble() }, subject))
