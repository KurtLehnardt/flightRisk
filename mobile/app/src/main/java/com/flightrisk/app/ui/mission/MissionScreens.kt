package com.flightrisk.app.ui.mission

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.Card
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.flightrisk.app.ui.exposeTestTagsAsResourceIds

/** The tag every control carries; the names are the registry in `e2e/ids/mission-android.yaml`. */
private fun Modifier.tag(name: String) = testTag(name)

/**
 * The mission flow: screens 1 to 5 with Land all pinned below them. Nothing here talks to the runner; [controller]
 * is the seam. [canvas] draws the plan canvas (zones, lanes, live positions) and [video] draws one drone's video;
 * the app injects both, so the screens work with fakes.
 */
@Composable
fun MissionFlow(
    controller: MissionController,
    modifier: Modifier = Modifier,
    canvas: @Composable (Modifier) -> Unit = {},
    video: @Composable (String, Modifier) -> Unit = { _, _ -> },
) {
    val ui by controller.ui.collectAsStateWithLifecycle()
    Column(modifier.fillMaxSize().exposeTestTagsAsResourceIds()) {
        Column(Modifier.weight(1f).fillMaxWidth().verticalScroll(rememberScrollState()).padding(16.dp)) {
            when (ui.step) {
                MissionStep.DRONES -> DronesScreen(ui, controller)
                MissionStep.PLAN -> PlanScreen(ui, controller, canvas)
                MissionStep.CHECK -> CheckScreen(ui, controller)
                MissionStep.FLY -> FlyScreen(ui, controller, canvas, video)
                MissionStep.DONE -> DoneScreen(ui, controller)
            }
        }
        LandAllBar(ui.landAll, controller::landAll)
    }
}

@Composable
private fun ScreenHeader(title: String, hint: String?) {
    Text(title, style = MaterialTheme.typography.headlineSmall, fontWeight = FontWeight.SemiBold)
    if (hint != null) Text(hint, style = MaterialTheme.typography.bodyMedium)
    Spacer(Modifier.height(12.dp))
}

/** Land all, pinned above the tab bar. Danger colour; enabled by the runner's rule only. */
@Composable
fun LandAllBar(state: LandAllUi, onLandAll: () -> Unit, modifier: Modifier = Modifier) {
    Column(modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 8.dp)) {
        Button(
            onClick = onLandAll,
            enabled = state.enabled,
            colors = ButtonDefaults.buttonColors(containerColor = MaterialTheme.colorScheme.error),
            modifier = Modifier.fillMaxWidth().tag("mission.landAll"),
        ) { Text(MissionText.LAND_ALL) }
        if (state.resultLines.isNotEmpty()) {
            Column(Modifier.tag("mission.landAllResult")) {
                state.resultLines.forEach { Text(it, style = MaterialTheme.typography.bodySmall) }
            }
        }
    }
}

@Composable
private fun NavRow(next: String?, nextTag: String, nextEnabled: Boolean, onNext: () -> Unit, onBack: (() -> Unit)?) {
    Row(Modifier.fillMaxWidth().padding(top = 16.dp), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
        if (onBack != null) OutlinedButton(onClick = onBack, modifier = Modifier.tag("mission.back")) { Text(MissionText.BACK) }
        if (next != null) {
            Button(onClick = onNext, enabled = nextEnabled, modifier = Modifier.weight(1f).tag(nextTag)) { Text(next) }
        }
    }
}

// -- Screen 1 ------------------------------------------------------------------------------------------------------

@Composable
private fun DronesScreen(ui: MissionUiState, c: MissionController) {
    ScreenHeader(MissionText.TITLE_DRONES, MissionText.HINT_DRONES)
    Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
        val modeButton = { phone: Boolean, label: String, tag: String ->
            val selected = ui.phoneMode == phone
            @Composable {
                if (selected) {
                    Button(onClick = { c.setPhoneMode(phone) }, modifier = Modifier.tag(tag)) { Text(label) }
                } else {
                    OutlinedButton(onClick = { c.setPhoneMode(phone) }, modifier = Modifier.tag(tag)) { Text(label) }
                }
            }
        }
        modeButton(true, MissionText.MODE_PHONE, "mission.mode.phone")()
        modeButton(false, MissionText.MODE_GROUND, "mission.mode.ground")()
    }
    Spacer(Modifier.height(12.dp))
    if (ui.drones.isEmpty()) Text(MissionText.NO_DRONES)
    ui.drones.forEach { d ->
        Card(Modifier.fillMaxWidth().padding(vertical = 4.dp)) {
            Row(Modifier.padding(12.dp), verticalAlignment = androidx.compose.ui.Alignment.CenterVertically) {
                Column(Modifier.weight(1f)) {
                    Text(d.name, fontWeight = FontWeight.Medium)
                    Text(
                        "${MissionText.battery(d.batteryPct)}  ${if (d.videoLive) MissionText.VIDEO_ON else MissionText.VIDEO_OFF}",
                        style = MaterialTheme.typography.bodySmall,
                    )
                }
                if (d.linked) {
                    Text(MissionText.CONNECTED)
                } else {
                    Button(onClick = { c.connect(d.id) }, modifier = Modifier.tag("mission.drone.${d.number}.connect")) {
                        Text(MissionText.CONNECT)
                    }
                }
            }
        }
    }
    AddDrone(c)
    Spacer(Modifier.height(8.dp))
    MissionText.NETWORK_HINTS.forEach { Text(it, style = MaterialTheme.typography.bodySmall) }
    NavRow(MissionText.NEXT, "mission.next", ui.canNext, c::next, null)
}

@Composable
private fun AddDrone(c: MissionController) {
    var open by remember { mutableStateOf(false) }
    var host by remember { mutableStateOf("") }
    OutlinedButton(onClick = { open = !open }, modifier = Modifier.tag("mission.drones.add")) { Text(MissionText.ADD) }
    if (!open) return
    Row(horizontalArrangement = Arrangement.spacedBy(8.dp), modifier = Modifier.padding(top = 8.dp)) {
        OutlinedButton(onClick = { c.addTello(); open = false }, modifier = Modifier.tag("mission.drones.addTello")) {
            Text(MissionText.ADD_TELLO)
        }
    }
    OutlinedTextField(
        value = host, onValueChange = { host = it }, singleLine = true,
        label = { Text(MissionText.HOST_LABEL) },
        modifier = Modifier.fillMaxWidth().padding(top = 8.dp).tag("mission.drones.host"),
    )
    OutlinedButton(
        onClick = { c.addMavlink(host.trim()); host = ""; open = false },
        enabled = host.isNotBlank(),
        modifier = Modifier.tag("mission.drones.addMavlink"),
    ) { Text(MissionText.ADD_MAVLINK) }
}

// -- Screen 2 ------------------------------------------------------------------------------------------------------

@Composable
private fun Stepper(label: String, value: Int, tag: String, onChange: (Int) -> Unit) {
    Row(Modifier.fillMaxWidth().padding(vertical = 4.dp), verticalAlignment = androidx.compose.ui.Alignment.CenterVertically) {
        Text(label, Modifier.weight(1f))
        OutlinedButton(onClick = { onChange((value - 5).coerceAtLeast(5)) }) { Text("-") }
        Text("$value", Modifier.padding(horizontal = 12.dp).tag(tag))
        OutlinedButton(onClick = { onChange(value + 5) }) { Text("+") }
    }
}

@Composable
private fun PlanScreen(ui: MissionUiState, c: MissionController, canvas: @Composable (Modifier) -> Unit) {
    ScreenHeader(MissionText.TITLE_PLAN, MissionText.HINT_PLAN)
    Stepper(MissionText.WIDTH, ui.plan.widthM, "mission.plan.width", c::setWidth)
    Stepper(MissionText.DEPTH, ui.plan.depthM, "mission.plan.depth", c::setDepth)
    Stepper(MissionText.HEIGHT, ui.plan.heightM, "mission.plan.height", c::setHeight)
    OutlinedButton(onClick = c::setDirection, modifier = Modifier.tag("mission.plan.direction")) {
        Text(if (ui.plan.directionSet) MissionText.DIRECTION_SET else MissionText.SET_DIRECTION)
    }
    canvas(Modifier.fillMaxWidth().height(240.dp).padding(vertical = 8.dp))
    Text(MissionText.coverage(ui.plan.coveragePct))
    NavRow(MissionText.CHECK_BUTTON, "mission.plan.check", ui.canCheck, c::check, c::back)
}

// -- Screen 3 ------------------------------------------------------------------------------------------------------

@Composable
private fun CheckScreen(ui: MissionUiState, c: MissionController) {
    var floorFor by remember { mutableStateOf<CheckRowUi?>(null) }
    var capWarning by remember { mutableStateOf(false) }
    ScreenHeader(MissionText.TITLE_CHECK, MissionText.HINT_CHECK)
    ui.checks.forEach { row ->
        Card(Modifier.fillMaxWidth().padding(vertical = 4.dp)) {
            Column(Modifier.padding(12.dp).tag("mission.check.row.${row.number}")) {
                Text(row.name, fontWeight = FontWeight.Medium)
                if (row.passed) {
                    Text(MissionText.ALL_GOOD)
                } else {
                    row.reasons.forEach { Text(it, color = MaterialTheme.colorScheme.error) }
                }
                TextButton(onClick = { floorFor = row }, modifier = Modifier.tag("mission.check.floor.${row.number}")) {
                    Text("${MissionText.FLOOR_LABEL} ${MissionText.floorValue(row.floorPct)}")
                }
            }
        }
    }
    if (ui.cap.available) {
        Row(Modifier.fillMaxWidth().padding(top = 8.dp), verticalAlignment = androidx.compose.ui.Alignment.CenterVertically) {
            Text("${MissionText.CAP_LABEL}: ${if (ui.cap.on) MissionText.CAP_ON else MissionText.CAP_OFF}", Modifier.weight(1f))
            Switch(
                checked = ui.cap.on,
                onCheckedChange = { on ->
                    c.setCapOn(on)
                    if (!on && !ui.cap.warningHidden) capWarning = true
                },
                modifier = Modifier.tag("mission.check.cap"),
            )
        }
    }
    NavRow(MissionText.FLY_BUTTON, "mission.fly", ui.canFly, c::fly, c::back)
    floorFor?.let { row ->
        FloorDialog(row, onCancel = { floorFor = null }, onLower = { pct -> c.lowerFloor(row.id, pct); floorFor = null })
    }
    if (capWarning) {
        CapWarningDialog(
            onDismiss = { capWarning = false },
            onNever = { c.neverShowCapWarning(); capWarning = false },
        )
    }
}

/** Lower the return battery: explicit confirmation, never below [CheckRowUi.minFloorPct]. */
@Composable
fun FloorDialog(row: CheckRowUi, onCancel: () -> Unit, onLower: (Int) -> Unit) {
    var text by remember { mutableStateOf((row.floorPct - 5).coerceAtLeast(row.minFloorPct).toString()) }
    val pct = text.toIntOrNull()
    val valid = pct != null && pct >= row.minFloorPct && pct < row.floorPct
    AlertDialog(
        onDismissRequest = onCancel,
        modifier = Modifier.exposeTestTagsAsResourceIds(),
        title = { Text(MissionText.floorDialogTitle(pct ?: row.floorPct)) },
        text = {
            Column {
                Text(MissionText.FLOOR_DIALOG_BODY_SUFFIX)
                OutlinedTextField(
                    value = text, onValueChange = { text = it.filter(Char::isDigit).take(3) }, singleLine = true,
                    supportingText = { Text(MissionText.floorLowest(row.minFloorPct)) },
                    modifier = Modifier.tag("mission.floor.value"),
                )
            }
        },
        confirmButton = {
            TextButton(onClick = { if (pct != null) onLower(pct) }, enabled = valid, modifier = Modifier.tag("mission.floor.confirm")) {
                Text(MissionText.LOWER)
            }
        },
        dismissButton = {
            TextButton(onClick = onCancel, modifier = Modifier.tag("mission.floor.cancel")) { Text(MissionText.CANCEL) }
        },
    )
}

/** Warning only: removing the cap already took effect. Dismiss, or never show this again. */
@Composable
fun CapWarningDialog(onDismiss: () -> Unit, onNever: () -> Unit) {
    AlertDialog(
        onDismissRequest = onDismiss,
        modifier = Modifier.exposeTestTagsAsResourceIds(),
        title = { Text(MissionText.CAP_WARNING_TITLE) },
        text = { Text(MissionText.CAP_WARNING_BODY) },
        confirmButton = {
            TextButton(onClick = onDismiss, modifier = Modifier.tag("mission.cap.dismiss")) { Text(MissionText.DISMISS) }
        },
        dismissButton = {
            TextButton(onClick = onNever, modifier = Modifier.tag("mission.cap.never")) { Text(MissionText.NEVER_SHOW) }
        },
    )
}

// -- Screen 4 ------------------------------------------------------------------------------------------------------

@Composable
private fun FlyScreen(
    ui: MissionUiState,
    c: MissionController,
    canvas: @Composable (Modifier) -> Unit,
    video: @Composable (String, Modifier) -> Unit,
) {
    ScreenHeader(MissionText.TITLE_FLY, MissionText.HINT_FLY)
    ui.alert?.let { alert ->
        Card(Modifier.fillMaxWidth().padding(bottom = 8.dp)) {
            Column(Modifier.padding(12.dp)) {
                Text("${MissionText.ALERT_TITLE}: ${MissionText.droneName(alert.number)}", fontWeight = FontWeight.Medium)
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp), modifier = Modifier.padding(top = 8.dp)) {
                    OutlinedButton(onClick = { c.notThem(alert.droneId) }, modifier = Modifier.tag("mission.alert.notThem")) {
                        Text(MissionText.NOT_THEM)
                    }
                    Button(onClick = { c.found(alert.droneId) }, modifier = Modifier.tag("mission.alert.found")) {
                        Text(MissionText.FOUND)
                    }
                }
            }
        }
    }
    ui.tiles.forEach { t ->
        Card(Modifier.fillMaxWidth().padding(vertical = 4.dp).tag("mission.tile.${t.number}")) {
            Column(Modifier.padding(8.dp)) {
                video(t.id, Modifier.fillMaxWidth().height(160.dp))
                Text("${t.name}  ${MissionText.battery(t.batteryPct)}  ${t.stateText}", style = MaterialTheme.typography.bodySmall)
            }
        }
    }
    canvas(Modifier.fillMaxWidth().height(200.dp).padding(vertical = 8.dp))
    Spacer(Modifier.height(24.dp))
    Button(onClick = c::endAll, modifier = Modifier.fillMaxWidth().tag("mission.end")) { Text(MissionText.END) }
    // Land all sits in the bar below, never next to End.
    Spacer(Modifier.height(48.dp))
}

// -- Screen 5 ------------------------------------------------------------------------------------------------------

@Composable
private fun DoneScreen(ui: MissionUiState, c: MissionController) {
    ScreenHeader(MissionText.TITLE_DONE, null)
    Text(MissionText.doneDuration(ui.done.durationS))
    Text(MissionText.doneCoverage(ui.done.coveragePct))
    if (ui.done.finds.isEmpty()) Text(MissionText.NO_FINDS)
    ui.done.finds.forEach { Text("${it.label}  ${it.mapUrl}", style = MaterialTheme.typography.bodySmall) }
    Row(Modifier.padding(top = 16.dp), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
        OutlinedButton(onClick = c::exportLog, modifier = Modifier.tag("mission.done.export")) { Text(MissionText.EXPORT_LOG) }
        Button(onClick = c::newMission, modifier = Modifier.tag("mission.done.new")) { Text(MissionText.NEW_MISSION) }
    }
}
