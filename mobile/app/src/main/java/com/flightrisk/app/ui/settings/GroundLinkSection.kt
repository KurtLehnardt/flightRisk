package com.flightrisk.app.ui.settings

import com.flightrisk.app.ui.exposeTestTagsAsResourceIds
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.sizeIn
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalInspectionMode
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.flightrisk.app.transport.DisclosureAccepted
import com.flightrisk.app.transport.GroundLink
import com.flightrisk.app.transport.GroundLinkController
import com.flightrisk.app.transport.GroundLinkIndicator
import com.flightrisk.app.transport.GroundLinkText
import com.flightrisk.app.transport.GroundLinkUiState
import com.flightrisk.app.ui.theme.AlertOrange
import com.flightrisk.app.ui.theme.AlertRed
import com.flightrisk.app.ui.theme.MatchGreen

/**
 * Settings: the ground station link. Off by default. Turning it on shows what
 * is sent and where, and only the dialog's confirm button turns it on. The
 * edge token is typed into a hidden field, cleared after Save and never shown
 * again; "Remove saved token" is always available.
 */
@Composable
fun GroundLinkSection(modifier: Modifier = Modifier) {
    if (LocalInspectionMode.current) return
    val controller = GroundLink.controller(LocalContext.current)
    val state by controller.state.collectAsStateWithLifecycle()
    GroundLinkSectionContent(state = state, controller = controller, modifier = modifier)
}

@Composable
private fun GroundLinkSectionContent(
    state: GroundLinkUiState,
    controller: GroundLinkController,
    modifier: Modifier = Modifier,
) {
    var addressInput by remember { mutableStateOf("") }
    var tokenInput by remember { mutableStateOf("") }
    var showDisclosure by remember { mutableStateOf(false) }
    var showNotice by remember { mutableStateOf(false) }
    // Show the saved address once it is known; later edits stay in the field.
    LaunchedEffect(state.address) { if (addressInput.isEmpty()) addressInput = state.address }

    if (showDisclosure) {
        AlertDialog(
            modifier = Modifier.exposeTestTagsAsResourceIds().testTag("settings.ground.disclosure"),
            onDismissRequest = { showDisclosure = false },
            title = { Text(GroundLinkText.DISCLOSURE_TITLE) },
            text = {
                Column {
                    Text(GroundLinkText.DISCLOSURE)
                    Spacer(modifier = Modifier.height(8.dp))
                    Text("Address: ${addressInput.trim()}", fontWeight = FontWeight.Bold)
                }
            },
            confirmButton = {
                TextButton(
                    onClick = {
                        showDisclosure = false
                        controller.enable(addressInput, DisclosureAccepted(addressInput))
                    },
                    modifier = Modifier.testTag("settings.ground.disclosure.accept"),
                ) { Text("Send detections") }
            },
            dismissButton = {
                TextButton(
                    onClick = { showDisclosure = false },
                    modifier = Modifier.testTag("settings.ground.disclosure.cancel"),
                ) { Text("Cancel") }
            },
        )
    }

    // The full notice is shown when the link is turned on; afterwards it is one tap away.
    if (showNotice) {
        AlertDialog(
            modifier = Modifier.exposeTestTagsAsResourceIds().testTag("settings.ground.notice"),
            onDismissRequest = { showNotice = false },
            title = { Text(GroundLinkText.DISCLOSURE_TITLE) },
            text = { Text(GroundLinkText.DISCLOSURE) },
            confirmButton = {
                TextButton(
                    onClick = { showNotice = false },
                    modifier = Modifier.testTag("settings.ground.notice.close"),
                ) { Text("Close") }
            },
        )
    }

    Column(modifier = modifier.fillMaxWidth()) {
        Text(
            text = "Ground link",
            style = MaterialTheme.typography.titleLarge,
            fontWeight = FontWeight.Bold,
            modifier = Modifier.semantics { heading() },
        )
        Spacer(modifier = Modifier.height(8.dp))
        Text(
            text = "Optional. Off by default.",
            style = MaterialTheme.typography.bodyMedium,
            color = MaterialTheme.colorScheme.onSurfaceVariant,
        )
        Spacer(modifier = Modifier.height(12.dp))

        Row(
            modifier = Modifier.fillMaxWidth().sizeIn(minHeight = 48.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.SpaceBetween,
        ) {
            Text(
                text = "Send detections",
                style = MaterialTheme.typography.bodyLarge,
                modifier = Modifier.weight(1f),
            )
            Switch(
                checked = state.enabled,
                onCheckedChange = { on ->
                    if (on) {
                        // Validate first so a bad address shows its reason instead of a dialog.
                        if (com.flightrisk.app.transport.EdgeEndpoint.parse(addressInput) is com.flightrisk.app.ground.EndpointParseResult.Ok) {
                            showDisclosure = true
                        } else {
                            // Refused by the parser: show its reason (no consent is involved).
                            controller.checkAddress(addressInput)
                        }
                    } else {
                        controller.disable()
                    }
                },
                modifier = Modifier
                    .testTag("settings.ground.enabled")
                    .semantics {
                        contentDescription = "Send detections to the ground station: ${if (state.enabled) "on" else "off"}"
                    },
            )
        }

        OutlinedTextField(
            value = addressInput,
            onValueChange = { addressInput = it },
            label = { Text("Ground station address") },
            placeholder = { Text("192.168.1.20:9000") },
            singleLine = true,
            isError = state.addressProblem != null,
            supportingText = {
                Text(
                    state.addressProblem
                        ?: if (addressInput.trim().endsWith(":5555")) GroundLinkText.PORT_HINT
                        else "Port defaults to 9000.",
                )
            },
            keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Uri),
            modifier = Modifier.fillMaxWidth().sizeIn(minHeight = 48.dp).testTag("settings.ground.host"),
        )
        TextButton(
            onClick = { controller.changeAddress(addressInput) },
            enabled = addressInput.isNotBlank(),
            modifier = Modifier.sizeIn(minHeight = 48.dp).testTag("settings.ground.saveHost"),
        ) { Text("Save") }

        Spacer(modifier = Modifier.height(8.dp))
        OutlinedTextField(
            value = tokenInput,
            onValueChange = { tokenInput = it },
            label = { Text("Edge token") },
            placeholder = { Text(if (state.hasToken) "Replace saved token" else "Token from the ground station") },
            singleLine = true,
            visualTransformation = PasswordVisualTransformation(),
            keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Password),
            modifier = Modifier.fillMaxWidth().sizeIn(minHeight = 48.dp).testTag("settings.ground.key"),
        )
        Row(verticalAlignment = Alignment.CenterVertically) {
            TextButton(
                onClick = {
                    val token = tokenInput
                    tokenInput = ""
                    controller.saveToken(token)
                },
                enabled = tokenInput.isNotBlank(),
                modifier = Modifier.sizeIn(minHeight = 48.dp).testTag("settings.ground.saveKey"),
            ) { Text("Save token") }
            Spacer(modifier = Modifier.width(8.dp))
            TextButton(
                onClick = { controller.removeToken() },
                modifier = Modifier.sizeIn(minHeight = 48.dp).testTag("settings.ground.removeKey"),
            ) { Text("Remove token") }
        }
        Text(
            text = if (state.hasToken) "Token saved." else "No token saved.",
            style = MaterialTheme.typography.bodySmall,
            color = if (state.hasToken) MatchGreen else MaterialTheme.colorScheme.onSurfaceVariant,
        )
        state.tokenMessage?.let {
            Text(
                text = it,
                style = MaterialTheme.typography.bodySmall,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
                modifier = Modifier.testTag("settings.ground.keyMessage"),
            )
        }

        Spacer(modifier = Modifier.height(12.dp))
        val problem = state.enabled && (state.status is com.flightrisk.app.transport.EdgeLinkStatus.TokenRejected ||
            state.status is com.flightrisk.app.transport.EdgeLinkStatus.AddressRefused ||
            state.status is com.flightrisk.app.transport.EdgeLinkStatus.NeedsToken ||
            state.status is com.flightrisk.app.transport.EdgeLinkStatus.StorageUnavailable)
        Text(
            text = GroundLinkText.statusLine(state),
            style = MaterialTheme.typography.bodyMedium,
            color = if (problem) AlertRed else MaterialTheme.colorScheme.onSurface,
            modifier = Modifier
                .testTag("settings.ground.status")
                .semantics { contentDescription = "Ground station link status: ${GroundLinkText.statusLine(state)}" },
        )
        TextButton(onClick = { showNotice = true }, modifier = Modifier.testTag("settings.ground.whatIsSent")) { Text("What is sent") }
    }
}

/**
 * The Search screen's indicator for the ground station link: "Sending
 * detections to <host>" while detections go out, and the reason when the
 * ground rejected the token or the address was refused. Shows nothing when
 * the link is off.
 */
@Composable
fun GroundLinkIndicatorBanner(modifier: Modifier = Modifier) {
    if (LocalInspectionMode.current) return
    val controller = GroundLink.controller(LocalContext.current)
    val state by controller.state.collectAsStateWithLifecycle()
    val indicator: GroundLinkIndicator = GroundLinkText.indicator(state) ?: return
    Text(
        text = indicator.text,
        style = MaterialTheme.typography.bodySmall,
        color = Color.White,
        modifier = modifier
            .fillMaxWidth()
            .background(
                (if (indicator.sending) AlertOrange else AlertRed).copy(alpha = 0.85f),
                RoundedCornerShape(8.dp),
            )
            .padding(horizontal = 12.dp, vertical = 8.dp)
            .semantics { contentDescription = indicator.text },
    )
}
