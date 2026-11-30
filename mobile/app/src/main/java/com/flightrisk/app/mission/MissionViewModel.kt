package com.flightrisk.app.mission

import android.app.Application
import androidx.lifecycle.AndroidViewModel
import com.flightrisk.app.ui.mission.MissionController

/**
 * The mission screens' view model. The runner and the controller live in [MissionHost], at application scope, so
 * this class only gives the activity a handle: it dies with the activity, the drone links do not.
 */
class MissionViewModel(app: Application) : AndroidViewModel(app), MissionController by MissionHost.get(app).controller {
    val host: MissionHost = MissionHost.get(app)

    val controller: MissionControllerImpl get() = host.controller
}
