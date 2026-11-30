package com.flightrisk.mission.plan

import kotlin.math.tan

/** A camera pointing straight down, its long image axis across the track. */
data class NadirCamera(val hfovDeg: Double, val widthPx: Int, val heightPx: Int) {
    companion object {
        /**
         * Raspberry Pi Camera Module 3 with the standard lens: 66 degrees horizontal field of view across a
         * 4608 x 2592 px frame (https://www.raspberrypi.com/documentation/accessories/camera.html). The reference's
         * default field camera (`fleet_scale.PI_CAMERA_MODULE_3`, `fleet_scale.py:73-87`).
         */
        val PI_CAMERA_MODULE_3 = NadirCamera(hfovDeg = 66.0, widthPx = 4608, heightPx = 2592)
    }
}

/** A camera given as plain values, any of which may be missing (`scale_for`'s `hfov_deg`, `width_px`, `height_px`). */
data class CameraValues(val hfovDeg: Double? = null, val widthPx: Int? = null, val heightPx: Int? = null)

/**
 * Ground width a nadir camera sees across its horizontal field of view at [altM] metres: `2 * alt * tan(HFOV / 2)`
 * (`coverage.nadir_swath_m`, `coverage.py:326-335`).
 */
fun nadirSwathM(camera: NadirCamera, altM: Double): Double {
    require(altM.isFinite() && altM > 0) { "altM must be a positive number, got $altM" }
    return 2 * altM * tan(Math.toRadians(camera.hfovDeg) / 2)
}

/**
 * The camera of a [CameraValues], or null when no value is given (`fleet_scale._camera`, `fleet_scale.py:271-311`).
 * All three values are needed; the field of view must be above 0 and below 180 degrees and the frame sides positive.
 */
internal fun cameraOf(values: CameraValues?): NadirCamera? {
    if (values == null) return null
    val named = mapOf("hfov_deg" to values.hfovDeg, "width_px" to values.widthPx, "height_px" to values.heightPx)
    val given = named.filterValues { it != null }.keys.sorted()
    if (given.isEmpty()) return null
    if (given.size < named.size) {
        refuse("camera_values_missing", subject = (named.keys - given.toSet()).sorted().joinToString(", "))
    }
    val hfov = values.hfovDeg!!
    if (!(hfov.isFinite() && hfov > 0)) refuse("camera_hfov_invalid", hfov, subject = "hfov_deg")
    if (hfov >= Math.toDegrees(Math.PI)) refuse("camera_hfov_invalid", hfov, subject = "hfov_deg")
    for ((name, value) in listOf("width_px" to values.widthPx!!, "height_px" to values.heightPx!!)) {
        if (value <= 0) refuse("camera_pixels_invalid", value, subject = name)
    }
    return NadirCamera(hfovDeg = hfov, widthPx = values.widthPx, heightPx = values.heightPx)
}
