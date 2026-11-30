package com.flightrisk.mission.plan

import kotlin.math.cos
import kotlin.math.roundToLong
import kotlin.math.sin

/** Mean Earth radius in metres, as the reference uses it (`geo.EARTH_RADIUS_M`). */
const val EARTH_RADIUS_M = 6_371_008.8

/** A latitude and longitude in degrees. */
data class LatLon(val lat: Double, val lon: Double) {
    /** Degrees times 10^7, as MAVLink and the mission log carry coordinates. */
    val latE7: Int get() = toE7(lat)
    val lonE7: Int get() = toE7(lon)
}

/** A plan-frame point in centimetres: [x] to the right of the heading, [y] forward along it. */
data class FramePoint(val x: Double, val y: Double)

/** Degrees to degrees times 10^7, rounded to the nearest integer. */
fun toE7(degrees: Double): Int = (degrees * 1e7).roundToLong().toInt()

/**
 * Where the plan frame's origin is on the Earth and which way its forward axis points (port of `geo.PlanAnchor`,
 * `geo.py:124-163`).
 *
 * The plan frame is the planner's centimetre grid: `x` grows to the right of the heading and `y` forward along it.
 * [headingDeg] is the compass bearing of the forward axis, normalised to [0, 360). The latitude must be within -85
 * to 85 degrees and the longitude within -180 to 180; anything else, or a value that is not finite, is refused with
 * `anchor_invalid`.
 */
class PlanAnchor(val lat: Double, val lon: Double, headingDeg: Double = 0.0) {
    val headingDeg: Double

    init {
        for ((name, value) in listOf("lat" to lat, "lon" to lon, "heading_deg" to headingDeg)) {
            if (!value.isFinite()) refuse("anchor_invalid", value, subject = name)
        }
        if (!(lat >= -MAX_LAT && lat <= MAX_LAT)) refuse("anchor_invalid", -MAX_LAT, MAX_LAT, lat, subject = "lat")
        if (!(lon >= -180.0 && lon <= 180.0)) refuse("anchor_invalid", -180.0, 180.0, lon, subject = "lon")
        this.headingDeg = pythonMod(headingDeg, 360.0)
    }

    override fun equals(other: Any?): Boolean =
        other is PlanAnchor && other.lat == lat && other.lon == lon && other.headingDeg == headingDeg

    override fun hashCode(): Int = listOf(lat, lon, headingDeg).hashCode()

    override fun toString(): String = "PlanAnchor(lat=$lat, lon=$lon, headingDeg=$headingDeg)"

    companion object {
        /** The flat-earth frame is only used away from the poles. */
        const val MAX_LAT = 85.0
    }
}

/** Python's float `%`: the result takes the sign of the divisor, and a zero result is +0.0. */
internal fun pythonMod(x: Double, m: Double): Double {
    val r = x % m
    if (r == 0.0) return 0.0
    return if ((m < 0) != (r < 0)) r + m else r
}

/**
 * The latitude and longitude of the plan-frame point ([xCm], [yCm]) (`geo.frame_to_latlon`, `geo.py:166-176`). The
 * flat-earth offset is accurate to well under a metre over a few kilometres.
 */
fun frameToLatLon(anchor: PlanAnchor, xCm: Double, yCm: Double): LatLon {
    val h = Math.toRadians(anchor.headingDeg)
    val eastM = (xCm * cos(h) + yCm * sin(h)) / 100.0
    val northM = (yCm * cos(h) - xCm * sin(h)) / 100.0
    val dLat = Math.toDegrees(northM / EARTH_RADIUS_M)
    val dLon = Math.toDegrees(eastM / (EARTH_RADIUS_M * cos(Math.toRadians(anchor.lat))))
    return LatLon(anchor.lat + dLat, anchor.lon + dLon)
}

/** The plan-frame point at [lat], [lon]; the exact inverse of [frameToLatLon] (`geo.latlon_to_frame`, `geo.py:179-185`). */
fun latLonToFrame(anchor: PlanAnchor, lat: Double, lon: Double): FramePoint {
    val northM = Math.toRadians(lat - anchor.lat) * EARTH_RADIUS_M
    val eastM = Math.toRadians(lon - anchor.lon) * EARTH_RADIUS_M * cos(Math.toRadians(anchor.lat))
    val h = Math.toRadians(anchor.headingDeg)
    val xM = eastM * cos(h) - northM * sin(h)
    val yM = eastM * sin(h) + northM * cos(h)
    return FramePoint(xM * 100.0, yM * 100.0)
}
