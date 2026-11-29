package com.flightrisk.app.ui.onboarding

import com.flightrisk.app.ui.exposeTestTagsAsResourceIds
import android.content.ActivityNotFoundException
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.Bitmap
import android.net.Uri
import android.util.Log
import androidx.activity.compose.BackHandler
import androidx.compose.animation.AnimatedContent
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.sizeIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.ui.platform.testTag
import com.flightrisk.app.demo.DemoText
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import com.flightrisk.app.ui.quality.QualityReport
import com.flightrisk.app.ui.target.TargetPickerScreen
import com.flightrisk.app.ui.theme.AlertRed

/** SharedPreferences key for onboarding completion. */
const val PREF_ONBOARDING_COMPLETE = "flightrisk_onboarding_complete"

/** SharedPreferences file name. Excluded from backup and device transfer. */
const val PREFS_NAME = "flightrisk_prefs"

/** The label of the action that leaves onboarding without choosing a photo. */
const val SET_UP_SEARCH_LATER = "Set up a search later"

private const val TAG = "OnboardingScreen"

/**
 * First-launch onboarding flow.
 *
 * Steps:
 * The privacy notice is shown before this flow and before any permission
 * prompt (see PrivacyNoticeScreen); this flow starts after it.
 *
 * 2. Emergency callout (call 911 if child in danger)
 * 3. "My child is missing" CTA
 * 4. Photo selection (inline TargetPickerScreen)
 * 5. Quality check with retry
 * 6. Transition to search
 *
 * Steps 3 and 4 offer "Set up a search later", which ends onboarding without a
 * photo. That lets someone who only runs the ground console reach the tabs;
 * the Search tab then says that there is no search target yet, and a photo can
 * be chosen on the Target tab at any time.
 *
 * Stores completion in SharedPreferences so the flow is only shown once.
 *
 * @param onComplete Callback when onboarding is complete. Receives the
 *   selected target bitmap.
 * @param onSkip Callback when the person chose to set up a search later.
 *   Onboarding is stored as complete, with no target photo.
 * @param onTryDemo Starts demo mode from the first screen, without a photo
 *   or a ground station. Onboarding is not marked complete, so it shows
 *   again when demo mode ends. Null hides the choice.
 */
@Composable
fun OnboardingScreen(
    onComplete: (Bitmap) -> Unit,
    onSkip: () -> Unit,
    modifier: Modifier = Modifier,
    onTryDemo: (() -> Unit)? = null,
) {
    val context = LocalContext.current
    var currentStep by remember { mutableIntStateOf(1) }
    var selectedBitmap by remember { mutableStateOf<Bitmap?>(null) }
    var qualityReport by remember { mutableStateOf<QualityReport?>(null) }
    var noDialerDialog by remember { mutableStateOf(false) }
    val skip = {
        saveOnboardingComplete(context)
        onSkip()
    }

    if (noDialerDialog) {
        AlertDialog(
            modifier = Modifier.exposeTestTagsAsResourceIds().testTag("onboarding.noDialer"),
            onDismissRequest = { noDialerDialog = false },
            title = { Text("Cannot place a call") },
            text = { Text("This device can't place calls. Call 911 from a phone now.") },
            confirmButton = {
                TextButton(
                    onClick = { noDialerDialog = false },
                    modifier = Modifier.testTag("onboarding.noDialer.ok"),
                ) { Text("OK") }
            },
        )
    }

    // Back goes to the previous step. On the first step no callback is registered,
    // so the system's predictive back-to-home gesture works as usual.
    BackHandler(enabled = currentStep > 1) { currentStep -= 1 }

    Box(
        // This flow is shown before the navigation shell, so it keeps clear of the
        // system bars itself (the window is edge-to-edge).
        modifier = modifier
            .fillMaxSize()
            .safeDrawingPadding(),
    ) {
        AnimatedContent(
            targetState = currentStep,
            label = "onboarding_step",
        ) { step ->
            when (step) {
                1 -> EmergencyCalloutStep(
                    onContinue = { currentStep = 2 },
                    onCall911 = {
                        // A tablet without telephony cannot place a call even if an app
                        // answers the dial intent, so say so instead of doing nothing.
                        if (!context.packageManager.hasSystemFeature(PackageManager.FEATURE_TELEPHONY)) {
                            noDialerDialog = true
                        } else {
                            try {
                                context.startActivity(Intent(Intent.ACTION_DIAL, Uri.parse("tel:911")))
                            } catch (e: ActivityNotFoundException) {
                                Log.w(TAG, "No app can dial 911 on this device")
                                noDialerDialog = true
                            }
                        }
                    },
                    onTryDemo = onTryDemo,
                )
                2 -> MissingChildStep(
                    onContinue = { currentStep = 3 },
                    onSkip = skip,
                )
                3 -> PhotoSelectionStep(
                    onPhotoSelected = { bitmap, report ->
                        selectedBitmap = bitmap
                        qualityReport = report
                        currentStep = 4
                    },
                    onSkip = skip,
                )
                4 -> QualityCheckStep(
                    bitmap = selectedBitmap,
                    qualityReport = qualityReport,
                    onAccept = {
                        saveOnboardingComplete(context)
                        selectedBitmap?.let { onComplete(it) }
                    },
                    onRetry = { currentStep = 3 },
                )
            }
        }
    }
}

// -----------------------------------------------------------------------
// Step 2: Emergency callout
// -----------------------------------------------------------------------

@Composable
private fun EmergencyCalloutStep(
    onContinue: () -> Unit,
    onCall911: () -> Unit,
    modifier: Modifier = Modifier,
    onTryDemo: (() -> Unit)? = null,
) {
    Column(
        modifier = modifier
            .fillMaxSize()
            .padding(24.dp),
        verticalArrangement = Arrangement.Center,
        horizontalAlignment = Alignment.CenterHorizontally,
    ) {
        Text(
            text = "Important",
            style = MaterialTheme.typography.headlineMedium,
            fontWeight = FontWeight.Bold,
            color = AlertRed,
            modifier = Modifier.semantics { heading() },
        )

        Spacer(modifier = Modifier.height(24.dp))

        Text(
            text = "If your child is in immediate danger, call 911 first.",
            style = MaterialTheme.typography.titleLarge,
            textAlign = TextAlign.Center,
            fontWeight = FontWeight.Bold,
        )

        Spacer(modifier = Modifier.height(32.dp))

        // Large 911 button
        Button(
            onClick = onCall911,
            colors = ButtonDefaults.buttonColors(
                containerColor = AlertRed,
                contentColor = Color.White,
            ),
            modifier = Modifier
                .size(120.dp)
                .semantics { contentDescription = "Call 911 emergency services" }
                .testTag("onboarding.call"),
            shape = CircleShape,
        ) {
            Text(
                text = "911",
                style = MaterialTheme.typography.headlineLarge,
                fontWeight = FontWeight.ExtraBold,
            )
        }

        Spacer(modifier = Modifier.height(48.dp))

        OutlinedButton(
            onClick = onContinue,
            modifier = Modifier
                .fillMaxWidth()
                .sizeIn(minHeight = 56.dp)
                .testTag("onboarding.continue"),
        ) {
            Text(
                text = "Continue to FlightRisk",
                style = MaterialTheme.typography.titleMedium,
            )
        }

        if (onTryDemo != null) {
            Spacer(modifier = Modifier.height(16.dp))
            TextButton(
                onClick = onTryDemo,
                modifier = Modifier
                    .fillMaxWidth()
                    .sizeIn(minHeight = 48.dp)
                    .testTag("onboarding.tryDemo"),
            ) {
                Text(text = DemoText.TRY_DEMO, style = MaterialTheme.typography.titleMedium)
            }
            Text(
                text = DemoText.TRY_DEMO_DETAIL,
                style = MaterialTheme.typography.bodySmall,
                textAlign = TextAlign.Center,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
        }
    }
}

// -----------------------------------------------------------------------
// Step 3: "My child is missing"
// -----------------------------------------------------------------------

@Composable
private fun MissingChildStep(
    onContinue: () -> Unit,
    onSkip: () -> Unit,
    modifier: Modifier = Modifier,
) {
    Column(
        modifier = modifier
            .fillMaxSize()
            .padding(24.dp),
        verticalArrangement = Arrangement.Center,
        horizontalAlignment = Alignment.CenterHorizontally,
    ) {
        Spacer(modifier = Modifier.weight(1f))

        Text(
            text = "FlightRisk",
            style = MaterialTheme.typography.headlineLarge,
            fontWeight = FontWeight.Bold,
            modifier = Modifier.semantics { heading() },
        )

        Spacer(modifier = Modifier.height(8.dp))

        Text(
            text = "AI-powered lost child finder",
            style = MaterialTheme.typography.bodyLarge,
            color = MaterialTheme.colorScheme.onSurfaceVariant,
        )

        Spacer(modifier = Modifier.weight(1f))

        Button(
            onClick = onContinue,
            modifier = Modifier
                .fillMaxWidth()
                .sizeIn(minHeight = 72.dp)
                .testTag("onboarding.continue"),
            colors = ButtonDefaults.buttonColors(
                containerColor = MaterialTheme.colorScheme.primary,
                contentColor = MaterialTheme.colorScheme.onPrimary,
            ),
            shape = RoundedCornerShape(16.dp),
        ) {
            Text(
                text = "My child is missing",
                style = MaterialTheme.typography.headlineSmall,
                fontWeight = FontWeight.Bold,
            )
        }

        Spacer(modifier = Modifier.height(12.dp))

        SetUpLaterButton(onClick = onSkip)

        Spacer(modifier = Modifier.weight(0.5f))
    }
}

// -----------------------------------------------------------------------
// Step 4: Photo selection (inline TargetPicker)
// -----------------------------------------------------------------------

@Composable
private fun PhotoSelectionStep(
    onPhotoSelected: (Bitmap, QualityReport) -> Unit,
    onSkip: () -> Unit,
    modifier: Modifier = Modifier,
) {
    Column(
        modifier = modifier.fillMaxSize(),
        horizontalAlignment = Alignment.CenterHorizontally,
    ) {
        TargetPickerScreen(
            onPhotoSelected = onPhotoSelected,
            inline = true,
            modifier = Modifier.weight(1f),
        )
        SetUpLaterButton(
            onClick = onSkip,
            modifier = Modifier.padding(bottom = 16.dp),
        )
    }
}

/** Leaves onboarding without a photo; the Target tab can add one later. */
@Composable
private fun SetUpLaterButton(
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
) {
    TextButton(
        onClick = onClick,
        modifier = modifier.sizeIn(minHeight = 48.dp).testTag("onboarding.later"),
    ) {
        Text(
            text = SET_UP_SEARCH_LATER,
            style = MaterialTheme.typography.titleMedium,
        )
    }
}

// -----------------------------------------------------------------------
// Step 5: Quality check
// -----------------------------------------------------------------------

@Composable
private fun QualityCheckStep(
    bitmap: Bitmap?,
    qualityReport: QualityReport?,
    onAccept: () -> Unit,
    onRetry: () -> Unit,
    modifier: Modifier = Modifier,
) {
    Column(
        modifier = modifier
            .fillMaxSize()
            .padding(24.dp),
        verticalArrangement = Arrangement.Center,
        horizontalAlignment = Alignment.CenterHorizontally,
    ) {
        if (qualityReport?.isAcceptable == true) {
            Text(
                text = "Photo accepted",
                style = MaterialTheme.typography.headlineMedium,
                fontWeight = FontWeight.Bold,
                modifier = Modifier.semantics { heading() }.testTag("onboarding.quality.accepted"),
            )

            Spacer(modifier = Modifier.height(8.dp))

            Text(
                text = "Quality grade: ${qualityReport.grade} " +
                    "(${(qualityReport.overallScore * 100).toInt()}%)",
                style = MaterialTheme.typography.bodyLarge,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )

            Spacer(modifier = Modifier.height(32.dp))

            Button(
                onClick = onAccept,
                modifier = Modifier
                    .fillMaxWidth()
                    .sizeIn(minHeight = 56.dp)
                    .testTag("onboarding.start"),
            ) {
                Text(
                    text = "Start Searching",
                    style = MaterialTheme.typography.titleMedium,
                    fontWeight = FontWeight.Bold,
                )
            }
        } else {
            Text(
                text = "Photo quality is too low",
                style = MaterialTheme.typography.headlineMedium,
                fontWeight = FontWeight.Bold,
                color = AlertRed,
                modifier = Modifier.semantics { heading() }.testTag("onboarding.quality.rejected"),
            )

            Spacer(modifier = Modifier.height(8.dp))

            if (qualityReport != null) {
                Text(
                    text = "Issues: ${qualityReport.issues.joinToString(", ")}",
                    style = MaterialTheme.typography.bodyMedium,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                    textAlign = TextAlign.Center,
                )

                Spacer(modifier = Modifier.height(8.dp))

                for (suggestion in qualityReport.suggestions) {
                    Text(
                        text = "- $suggestion",
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                }
            }

            Spacer(modifier = Modifier.height(32.dp))

            Button(
                onClick = onRetry,
                modifier = Modifier
                    .fillMaxWidth()
                    .sizeIn(minHeight = 56.dp)
                    .testTag("target.retry"),
            ) {
                Text(
                    text = "Try Another Photo",
                    style = MaterialTheme.typography.titleMedium,
                    fontWeight = FontWeight.Bold,
                )
            }
        }
    }
}

// -----------------------------------------------------------------------
// SharedPreferences helpers
// -----------------------------------------------------------------------

private fun saveOnboardingComplete(context: Context) {
    context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        .edit()
        .putBoolean(PREF_ONBOARDING_COMPLETE, true)
        .apply()
}

/**
 * Check whether onboarding has been completed previously.
 */
fun isOnboardingComplete(context: Context): Boolean {
    return context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        .getBoolean(PREF_ONBOARDING_COMPLETE, false)
}
