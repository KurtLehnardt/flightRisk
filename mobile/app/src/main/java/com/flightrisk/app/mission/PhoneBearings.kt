package com.flightrisk.app.mission

import android.annotation.SuppressLint
import android.content.Context
import android.hardware.Sensor
import android.hardware.SensorEvent
import android.hardware.SensorEventListener
import android.hardware.SensorManager
import com.flightrisk.app.location.LocationProvider
import kotlin.coroutines.resume
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withTimeoutOrNull

/** A place on Earth in degrees. */
data class Spot(val lat: Double, val lon: Double)

/** Where the phone is and which way it points. A fake stands in for it in tests. */
interface PhoneBearings {
    /** The compass bearing of the direction the phone points, in [0, 360), or null without a compass. */
    suspend fun headingDeg(): Double?

    /** The phone's position, or null when none is known. */
    suspend fun position(): Spot?
}

/**
 * The phone's compass (the rotation vector sensor, with the screen's upright axis as the pointing direction) and
 * the app's [LocationProvider].
 */
class AndroidPhoneBearings(context: Context) : PhoneBearings {
    private val app = context.applicationContext
    private val sensors = app.getSystemService(Context.SENSOR_SERVICE) as? SensorManager
    private val location by lazy { LocationProvider(app) }

    @SuppressLint("MissingPermission")
    override suspend fun headingDeg(): Double? {
        val manager = sensors ?: return null
        val sensor = manager.getDefaultSensor(Sensor.TYPE_ROTATION_VECTOR) ?: return null
        return withTimeoutOrNull(HEADING_TIMEOUT_MS) {
            suspendCancellableCoroutine { cont ->
                val listener = object : SensorEventListener {
                    override fun onSensorChanged(event: SensorEvent) {
                        val rotation = FloatArray(9)
                        val remapped = FloatArray(9)
                        val angles = FloatArray(3)
                        SensorManager.getRotationMatrixFromVector(rotation, event.values)
                        // The phone is held upright, its back camera toward the search area.
                        SensorManager.remapCoordinateSystem(
                            rotation, SensorManager.AXIS_X, SensorManager.AXIS_Z, remapped,
                        )
                        SensorManager.getOrientation(remapped, angles)
                        val degrees = Math.toDegrees(angles[0].toDouble())
                        manager.unregisterListener(this)
                        if (cont.isActive) cont.resume((degrees + 360.0) % 360.0)
                    }

                    override fun onAccuracyChanged(sensor: Sensor?, accuracy: Int) = Unit
                }
                manager.registerListener(listener, sensor, SensorManager.SENSOR_DELAY_UI)
                cont.invokeOnCancellation { manager.unregisterListener(listener) }
            }
        }
    }

    override suspend fun position(): Spot? {
        val first = location.getCurrentLocation()
        if (first != null) return Spot(first.latitude, first.longitude)
        // The provider fills its cache asynchronously; give the one-shot request a moment.
        kotlinx.coroutines.delay(LOCATION_WAIT_MS)
        return location.getCurrentLocation()?.let { Spot(it.latitude, it.longitude) }
    }

    private companion object {
        const val HEADING_TIMEOUT_MS = 2_000L
        const val LOCATION_WAIT_MS = 1_000L
    }
}
