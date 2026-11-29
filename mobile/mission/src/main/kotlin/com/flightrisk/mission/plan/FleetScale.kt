package com.flightrisk.mission.plan

import com.flightrisk.mission.params.PhoneParams
import java.math.BigDecimal
import java.math.RoundingMode
import kotlin.math.ceil
import kotlin.math.floor
import kotlin.math.max
import kotlin.math.min

/** A search area in metres: across the track ([widthM]) and along it ([depthM]). */
data class AreaM(val widthM: Double, val depthM: Double)

/** One stretch of the area's width no lane sees, in metres from the near-left corner. */
data class UncoveredM(val fromM: Double, val toM: Double)

/** What one zone's drone must fly with (`FleetScale.edge_settings`), in metres. */
data class EdgeSetting(val altSlotM: Double, val geofenceM: Double, val zoneXM: Double)

/**
 * The coordinator parameters of one plan scale, in centimetres (port of `fleet_scale.FleetScale`).
 *
 * [environment] is the reference's `profile` (`room` or `field`). Field scales also carry where each drone takes
 * off across the track ([takeoffXCm], from the search area's near-left corner), the camera's swath at the lowest
 * slot, the share of the width the lanes see, the reference's English coverage note and the uncovered stretches the
 * note names, so a screen can word them itself.
 */
data class FleetScale(
    val environment: String,
    val widthCm: Int,
    val depthCm: Int,
    val stripCm: Int,
    val altSlotsCm: List<Int>,
    val geofenceCm: Double,
    val zoneGapCm: Int,
    val takeoffXCm: List<Double>? = null,
    val swathCm: Double? = null,
    val coverageFraction: Double? = null,
    val coverageNote: String = "",
    val uncoveredM: List<UncoveredM> = emptyList(),
) {
    /** Width of each drone's zone, as the coordinator computes it. */
    fun zoneWidthCm(nDrones: Int): Int = Math.floorDiv(widthCm - zoneGapCm * (nDrones - 1), nDrones)

    /** What each zone's drone flies with, in zone order. */
    fun edgeSettings(nDrones: Int): List<EdgeSetting> = (0 until nDrones).map { i ->
        val zoneXCm = takeoffXCm?.get(i) ?: (i * (zoneWidthCm(nDrones) + zoneGapCm)).toDouble()
        EdgeSetting(
            altSlotM = altSlotsCm[i % altSlotsCm.size] / 100.0,
            geofenceM = geofenceCm / 100.0,
            zoneXM = zoneXCm / 100.0,
        )
    }
}

/** Optional field-scale inputs of [scaleFor]; a null value takes the phone's default. */
data class FieldOptions(
    val areaM: AreaM? = null,
    val altSlotsM: List<Double>? = null,
    val overlap: Double? = null,
    val zoneGapM: Double? = null,
    val geofenceM: Double? = null,
) {
    /** The reference's names of the options given, sorted. */
    fun givenNames(): List<String> = listOfNotNull(
        areaM?.let { "area_m" },
        altSlotsM?.let { "alt_slots_m" },
        overlap?.let { "overlap" },
        zoneGapM?.let { "zone_gap_m" },
        geofenceM?.let { "geofence_m" },
    ).sorted()
}

/** Plan-scale constants of the reference module that have no registry row. */
object ScaleLimits {
    /** Phase 1 plans areas up to this side length, in metres (`fleet_scale.MAX_FIELD_AREA_SIDE_M`). */
    const val MAX_FIELD_AREA_SIDE_M = 500.0

    /** Uncovered stretches narrower than this are lane rounding, not holes (`fleet_scale._MIN_HOLE_M`). */
    internal const val MIN_HOLE_M = 0.1

    /** Span comparisons in the coverage sweep allow this much floating-point noise (`fleet_scale._coverage`). */
    internal const val SWEEP_EPSILON_M = 1e-6
}

private val GENERIC = PhoneParams.PROFILE_GENERIC
private val TELLO = PhoneParams.PROFILE_TELLO

/** The indoor plan (`fleet_scale.ROOM_SCALE`): the `tello` column of the registry's plan rows. */
val ROOM_SCALE: FleetScale by lazy {
    val area = PlanParams.nums("plan.area_cm", TELLO)
    FleetScale(
        environment = Environments.ROOM,
        widthCm = area[0].toInt(),
        depthCm = area[1].toInt(),
        stripCm = PlanParams.num("plan.strip_cm", TELLO).toInt(),
        altSlotsCm = PlanParams.nums("plan.alt_slots_cm", TELLO).map { it.toInt() },
        geofenceCm = PlanParams.num("envelope.geofence_cm", TELLO),
        zoneGapCm = PlanParams.num("plan.zone_gap_cm", TELLO).toInt(),
    )
}

/**
 * The phone's field altitude slots for [nDrones] drones, in centimetres (plan section 2.3): the registry's
 * `plan.alt_slots_cm` extended upward by `plan.min_slot_separation_cm`. With [lowestCm] (the one "Height" the user
 * sets) the slots shift so the lowest is that height; the others keep their spacing.
 */
fun fieldSlotsCm(nDrones: Int, lowestCm: Int? = null): List<Int> {
    require(nDrones >= 1) { "nDrones must be at least 1, got $nDrones" }
    val separation = PlanParams.num("plan.min_slot_separation_cm", GENERIC).toInt()
    val slots = PlanParams.nums("plan.alt_slots_cm", GENERIC).map { it.toInt() }.take(nDrones).toMutableList()
    while (slots.size < nDrones) slots += slots.last() + separation
    val shift = if (lowestCm == null) 0 else lowestCm - slots[0]
    return slots.map { it + shift }
}

/** Python's `round()` on a float: half to even, on the exact binary value. */
internal fun roundHalfEven(x: Double): Int = Math.rint(x).toInt()

private fun positive(id: String, value: Double, subject: String? = null): Double {
    if (!(value.isFinite() && value > 0)) refuse(id, value, subject = subject)
    return value
}

/**
 * An outdoor plan for [nDrones] GPS drones (port of `fleet_scale.field_scale`, `fleet_scale.py:157-258`).
 *
 * The area is split into one zone per drone across its width. In each zone the lanes are inset by half the nadir
 * swath at the lowest slot and spaced at most `swath * (1 - overlap)` apart, rounding the lane count up. Each drone
 * takes off half a swath inside its zone. The geofence, unless given, is the farthest lane point plus
 * `plan.field_fence_margin_cm`. Every refusal of the reference is a [PlanRefusedException] with the same id.
 *
 * Defaults come from the registry (`generic_multirotor` column): the slots ([fieldSlotsCm]), the overlap
 * (`search.required_overlap_pct`) and the zone gap (`plan.zone_gap_cm`). The area is per mission and has no default.
 */
fun fieldScale(
    nDrones: Int,
    areaM: AreaM,
    altSlotsM: List<Double> = fieldSlotsCm(max(nDrones, 1)).map { it / 100.0 },
    camera: NadirCamera = NadirCamera.PI_CAMERA_MODULE_3,
    overlap: Double = PlanParams.num("search.required_overlap_pct", GENERIC) / 100.0,
    zoneGapM: Double = PlanParams.num("plan.zone_gap_cm", GENERIC) / 100.0,
    geofenceM: Double? = null,
): FleetScale {
    if (nDrones < 1) refuse("drones_not_positive", nDrones)
    val widthM = positive("area_not_positive", areaM.widthM, subject = "width")
    val depthM = positive("area_not_positive", areaM.depthM, subject = "depth")
    if (max(widthM, depthM) > ScaleLimits.MAX_FIELD_AREA_SIDE_M) {
        refuse("area_side_too_large", ScaleLimits.MAX_FIELD_AREA_SIDE_M, widthM, depthM)
    }
    if (!(overlap >= 0 && overlap < 1)) refuse("overlap_out_of_range", 0, 1, overlap)
    val gapM = zoneGapM
    if (!gapM.isFinite() || gapM < 0) refuse("zone_gap_invalid", 0, zoneGapM)
    val given = altSlotsM.map { positive("slot_not_positive", it) }
    if (given.isEmpty()) refuse("slots_missing")
    if (given.size < nDrones) refuse("slots_fewer_than_drones", nDrones, nDrones, given.size)
    val slots = given.take(nDrones)
    val slotBound = PlanParams.bound("envelope.alt_slot_cm", GENERIC)
    for (slot in slots) {
        if (!(slotBound.lo <= slot * 100 && slot * 100 <= slotBound.hi)) {
            refuse("slot_out_of_range", slot, slotBound.lo / 100, slotBound.hi / 100)
        }
    }
    val separationM = PlanParams.num("plan.min_slot_separation_cm", GENERIC) / 100.0
    val ordered = slots.sorted()
    if (ordered.zipWithNext().any { (a, b) -> b - a < separationM }) {
        refuse("slots_too_close", separationM, *slots.toTypedArray())
    }
    val swathM = nadirSwathM(camera, ordered[0])
    val halfM = swathM / 2
    val spacingM = swathM * (1 - overlap)
    // The narrowest lane spacing a field plan accepts is the registry's lower bound of plan.strip_cm (2 m).
    val minStripM = PlanParams.bound("plan.strip_cm", GENERIC).lo / 100
    if (spacingM < minStripM) refuse("lane_spacing_too_small", spacingM, minStripM)
    val zoneWM = (widthM - gapM * (nDrones - 1)) / nDrones
    if (zoneWM < PlanParams.moveMinCm(GENERIC) / 100.0) refuse("area_too_narrow", widthM, nDrones, gapM)
    val innerM = zoneWM - 2 * halfM
    val lanes: Int
    val stripCm: Int
    val insetM: Double
    val zoneCCm: Int
    if (innerM <= 0) {
        // One centre lane sees the whole zone.
        lanes = 1
        stripCm = floor(spacingM * 100).toInt()
        insetM = zoneWM / 2
        zoneCCm = stripCm
    } else {
        lanes = ceil(innerM / spacingM).toInt() + 1
        stripCm = floor(innerM / (lanes - 1) * 100).toInt()
        insetM = halfM
        // The coordinator then lays exactly this many lanes.
        zoneCCm = lanes * stripCm
    }
    val pitchCm = roundHalfEven((zoneWM + gapM) * 100)
    val gapCCm = pitchCm - zoneCCm
    val takeoffX = (0 until nDrones).map { i -> (i * pitchCm).toDouble() + insetM * 100 }
    val spanXM = (lanes - 1) * stripCm / 100.0
    val neededM = max(spanXM, depthM) + PlanParams.num("plan.field_fence_margin_cm", GENERIC) / 100.0
    val fenceM = if (geofenceM == null) neededM else positive("geofence_not_positive", geofenceM)
    if (fenceM < max(spanXM, depthM)) refuse("geofence_smaller_than_lanes", fenceM, spanXM, depthM)
    val maxFenceCm = PlanParams.num("envelope.max_geofence_cm", GENERIC)
    if (fenceM * 100 > maxFenceCm) refuse("geofence_above_limit", fenceM, maxFenceCm / 100)
    val coverage = coverage(widthM, takeoffX, lanes, stripCm / 100.0, halfM)
    return FleetScale(
        environment = Environments.FIELD,
        widthCm = nDrones * zoneCCm + (nDrones - 1) * gapCCm,
        depthCm = roundHalfEven(depthM * 100),
        stripCm = stripCm,
        altSlotsCm = slots.map { roundHalfEven(it * 100) },
        geofenceCm = ceil(fenceM * 100),
        zoneGapCm = gapCCm,
        takeoffXCm = takeoffX,
        swathCm = swathM * 100,
        coverageFraction = coverage.fraction,
        coverageNote = coverage.note,
        uncoveredM = coverage.holes,
    )
}

/**
 * The plan scale of one environment for [nDrones] drones (port of `fleet_scale.scale_for`, `fleet_scale.py:314-351`).
 *
 * `room` gives [ROOM_SCALE] whatever camera is given and refuses any field option. `field` gives [fieldScale] with
 * the camera given (or the Pi Camera Module 3) and the options given (or the registry defaults); a field plan needs
 * an area (`area_missing`). The camera values are validated for either environment.
 */
fun scaleFor(environment: String, nDrones: Int, camera: CameraValues? = null, options: FieldOptions = FieldOptions()): FleetScale {
    if (environment != Environments.ROOM && environment != Environments.FIELD) {
        refuse("environment_unknown", subject = environment)
    }
    if (nDrones <= 0) refuse("drones_not_positive", nDrones)
    val model = cameraOf(camera)
    if (environment == Environments.ROOM) {
        val given = options.givenNames()
        if (given.isNotEmpty()) refuse("room_takes_no_options", subject = given.joinToString(", "))
        return ROOM_SCALE
    }
    val area = options.areaM ?: refuse("area_missing")
    return fieldScale(
        nDrones = nDrones,
        areaM = area,
        altSlotsM = options.altSlotsM ?: fieldSlotsCm(nDrones).map { it / 100.0 },
        camera = model ?: NadirCamera.PI_CAMERA_MODULE_3,
        overlap = options.overlap ?: (PlanParams.num("search.required_overlap_pct", GENERIC) / 100.0),
        zoneGapM = options.zoneGapM ?: (PlanParams.num("plan.zone_gap_cm", GENERIC) / 100.0),
        geofenceM = options.geofenceM,
    )
}

internal data class Coverage(val fraction: Double, val note: String, val holes: List<UncoveredM>)

/** Python's `format(x, ".<n>f")`: half to even on the exact binary value. */
internal fun fixed(x: Double, decimals: Int): String =
    BigDecimal(x).setScale(decimals, RoundingMode.HALF_EVEN).toPlainString()

/**
 * Share of the area's width the lanes see at the lowest slot, and the stretches not seen (`fleet_scale._coverage`,
 * `fleet_scale.py:354-376`).
 */
internal fun coverage(widthM: Double, takeoffXCm: List<Double>, lanes: Int, stripM: Double, halfM: Double): Coverage {
    val spans = takeoffXCm.flatMap { x ->
        (0 until lanes).map { k -> Pair(max(0.0, x / 100 + k * stripM - halfM), min(widthM, x / 100 + k * stripM + halfM)) }
    }.sortedWith(compareBy<Pair<Double, Double>>({ it.first }, { it.second }))
    var covered = 0.0
    var edge = 0.0
    val holes = mutableListOf<UncoveredM>()
    for ((lo, hi) in spans) {
        if (lo > edge + ScaleLimits.SWEEP_EPSILON_M) holes += UncoveredM(edge, lo)
        if (hi > edge) {
            covered += hi - max(lo, edge)
            edge = hi
        }
    }
    if (edge < widthM - ScaleLimits.SWEEP_EPSILON_M) holes += UncoveredM(edge, widthM)
    val fraction = min(1.0, covered / widthM)
    val shown = holes.filter { it.toM - it.fromM >= ScaleLimits.MIN_HOLE_M }
    if (shown.isEmpty()) return Coverage(fraction, "the lanes cover the whole area at the lowest slot", shown)
    val text = shown.joinToString(", ") { "${fixed(it.fromM, 1)}-${fixed(it.toM, 1)} m" }
    return Coverage(
        fraction,
        "${fixed(fraction * 100, 0)}% of the width is covered; not seen: $text across from the near-left corner",
        shown,
    )
}
