package com.flightrisk.app.ui

import androidx.compose.ui.ExperimentalComposeUiApi
import androidx.compose.ui.Modifier
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.testTagsAsResourceId

/**
 * Exposes every test tag below this node as an Android resource id, so UiAutomator and Maestro
 * can select by `id:`. The root of `setContent` sets it once; a Dialog or AlertDialog is its own
 * window and does not inherit it, so a dialog's content sets it again with this modifier.
 */
@OptIn(ExperimentalComposeUiApi::class)
fun Modifier.exposeTestTagsAsResourceIds(): Modifier = semantics { testTagsAsResourceId = true }
