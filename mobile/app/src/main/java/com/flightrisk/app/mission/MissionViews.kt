package com.flightrisk.app.mission

import android.graphics.Bitmap
import androidx.compose.foundation.Image
import androidx.compose.foundation.layout.Box
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.layout.ContentScale
import com.flightrisk.app.ui.ground.MissionFormat
import com.flightrisk.app.ui.ground.PlanCanvasCard
import com.flightrisk.app.ui.mission.MissionText
import com.flightrisk.contract.FleetPlan
import com.flightrisk.contract.PlanGeometry
import com.flightrisk.mission.runtime.MissionRunner

/** One drone's video tile: its newest decoded picture, or a short note while there is none. */
@Composable
fun MissionVideoView(frames: MissionFrameSource<Bitmap>, droneId: String, modifier: Modifier = Modifier) {
    val bitmap by frames.frames(droneId).collectAsState()
    val shown = bitmap
    if (shown != null) {
        Image(
            bitmap = shown.asImageBitmap(),
            contentDescription = null,
            contentScale = ContentScale.Fit,
            modifier = modifier,
        )
    } else {
        Box(modifier, contentAlignment = Alignment.Center) { Text(MissionText.VIDEO_OFF) }
    }
}

/** The plan canvas of the mission: the runner's `fleet_plan`, parsed with the contract's [FleetPlan.fromJson]. */
@Composable
fun MissionPlanView(runner: MissionRunner, modifier: Modifier = Modifier) {
    val json by runner.fleetPlan.collectAsState()
    val plan = remember(json) { json?.let { runCatching { FleetPlan.fromJson(it) }.getOrNull() } }
    val drawing = remember(plan) { plan?.let(PlanGeometry::drawing) }
    val ui = remember(drawing) { MissionFormat.planCanvas(plan, false, true, drawing) }
    PlanCanvasCard(ui, modifier)
}
