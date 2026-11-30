package com.flightrisk.app.mission

import android.content.Context
import com.flightrisk.app.ui.ground.SharedPrefsGroundSettings
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow

/**
 * The few mission settings that outlive the process: which mode the app is in, and whether the height cap warning
 * is hidden. The cap itself is never stored: it is back on for every new mission.
 */
interface MissionSettings {
    /** True for "Fly from this phone", false for "Use a ground station". */
    val phoneMode: StateFlow<Boolean>

    fun setPhoneMode(phone: Boolean)

    val capWarningHidden: Boolean

    fun hideCapWarning()
}

/**
 * [MissionSettings] over a SharedPreferences file. Until the user picks a mode, the app flies from the phone unless
 * a ground station address is already saved.
 */
class SharedPrefsMissionSettings(context: Context) : MissionSettings {
    private val app = context.applicationContext
    private val prefs = app.getSharedPreferences(FILE, Context.MODE_PRIVATE)
    private val mode = MutableStateFlow(initialMode())

    override val phoneMode: StateFlow<Boolean> = mode.asStateFlow()

    private fun initialMode(): Boolean {
        if (prefs.contains(KEY_PHONE_MODE)) return prefs.getBoolean(KEY_PHONE_MODE, true)
        return SharedPrefsGroundSettings(app).address.isNullOrBlank()
    }

    override fun setPhoneMode(phone: Boolean) {
        prefs.edit().putBoolean(KEY_PHONE_MODE, phone).apply()
        mode.value = phone
    }

    override val capWarningHidden: Boolean get() = prefs.getBoolean(KEY_CAP_WARNING_HIDDEN, false)

    override fun hideCapWarning() {
        prefs.edit().putBoolean(KEY_CAP_WARNING_HIDDEN, true).apply()
    }

    companion object {
        const val FILE = "flightrisk_mission_settings"
        const val KEY_PHONE_MODE = "phone_mode"
        const val KEY_CAP_WARNING_HIDDEN = "cap_warning_hidden"
    }
}

/** An in-memory [MissionSettings] for tests. */
class MemoryMissionSettings(phone: Boolean = true, hidden: Boolean = false) : MissionSettings {
    private val mode = MutableStateFlow(phone)
    override val phoneMode: StateFlow<Boolean> = mode.asStateFlow()

    override fun setPhoneMode(phone: Boolean) {
        mode.value = phone
    }

    override var capWarningHidden: Boolean = hidden
        private set

    override fun hideCapWarning() {
        capWarningHidden = true
    }
}
