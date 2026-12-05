package com.flightrisk.app.mission

import android.content.Context
import android.graphics.Bitmap
import com.flightrisk.app.video.H264Decoder
import com.flightrisk.mission.log.MissionLogStore
import com.flightrisk.mission.net.NoOpDroneNetwork
import com.flightrisk.mission.runtime.MissionRunner
import java.io.File
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.flow

/**
 * Everything the phone mission needs, held at application scope: the runner outlives the activity, so a rotation or
 * a screen change never drops a drone link. [get] builds it on first use. The runner is closed only when the process
 * ends; [appStopped] is the activity's `onDestroy` hook (spec `S-LIFECYCLE`).
 */
class MissionHost private constructor(context: Context) {
    private val app = context.applicationContext
    val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    val settings: MissionSettings = SharedPrefsMissionSettings(app)
    val logStore = MissionLogStore(app.filesDir)
    private val network = AndroidDroneNetwork.create(app)

    /** The decoded video of every drone. */
    val frames = MissionFrameSource<Bitmap>(System::currentTimeMillis, ::decoderFor)

    val runner = MissionRunner(
        scope = scope,
        network = network ?: NoOpDroneNetwork,
        logStore = logStore,
        video = frames,
    )

    private val linker = AndroidDroneLinker(network)

    val controller = MissionControllerImpl(
        scope = scope,
        runner = runner,
        settings = settings,
        profiles = FileDroneProfileStore(File(logStore.dir, PROFILES_FILE)),
        linker = linker,
        bearings = AndroidPhoneBearings(app),
        exporter = ShareLogExporter(app, logStore),
        liveVideo = liveVideo(),
    )

    private fun liveVideo(): Flow<Set<String>> = flow {
        while (true) {
            emit(frames.liveDrones())
            delay(LIVE_POLL_MS)
        }
    }

    /** The activity is going away for good: every Tello in flight lands (MAVLink drones keep their own failsafe). */
    fun appStopped(timeoutMs: Long = LAND_WAIT_MS): List<String> = runner.appStopAndWait(timeoutMs)

    private fun decoderFor(id: String, onFrame: (Bitmap) -> Unit): NalDecoder {
        val decoder = H264Decoder(NATIVE_W, NATIVE_H, TARGET_W, TARGET_H, "mission-$id", onFrame)
        try {
            decoder.start()
        } catch (_: Exception) {
            return NalDecoder.NONE
        }
        return object : NalDecoder {
            override fun submit(nal: ByteArray) = decoder.submit(START_CODE + nal)

            override fun stop() = decoder.stop()
        }
    }

    companion object {
        const val PROFILES_FILE = "drone-profiles.json"
        private const val LIVE_POLL_MS = 500L
        private const val LAND_WAIT_MS = 2_000L
        private const val NATIVE_W = 960
        private const val NATIVE_H = 720
        private const val TARGET_W = 640
        private const val TARGET_H = 480
        private val START_CODE = byteArrayOf(0, 0, 0, 1)

        @Volatile private var instance: MissionHost? = null

        fun get(context: Context): MissionHost = instance ?: synchronized(this) {
            instance ?: MissionHost(context).also { instance = it }
        }

        /** The host if it was ever built, without building it. */
        fun peek(): MissionHost? = instance
    }
}
