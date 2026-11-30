package com.flightrisk.app.ui.mission

import kotlinx.coroutines.flow.StateFlow

/** The five mission screens (plan section 4). */
enum class MissionStep { DRONES, PLAN, CHECK, FLY, DONE }

/** One row of the Drones screen. [iconKey] is the type icon the drone's adapter declared. */
data class DroneRowUi(
    val id: String,
    val number: Int,
    val name: String,
    val iconKey: String,
    val linked: Boolean,
    val batteryPct: Int?,
    val videoLive: Boolean,
)

data class PlanUi(
    val widthM: Int,
    val depthM: Int,
    val heightM: Int,
    val coveragePct: Int?,
    val directionSet: Boolean,
)

/** One drone on the Check screen. The floor bounds come from the battery rules, not from the screen. */
data class CheckRowUi(
    val id: String,
    val number: Int,
    val name: String,
    val passed: Boolean,
    val reasons: List<String>,
    val floorPct: Int,
    val minFloorPct: Int,
    val maxFloorPct: Int,
)

/** The height cap row. [available] is false for drones that have no such cap on this screen. */
data class CapUi(val available: Boolean, val on: Boolean, val warningHidden: Boolean)

data class TileUi(val id: String, val number: Int, val name: String, val batteryPct: Int?, val stateText: String)

data class AlertUi(val droneId: String, val number: Int)

data class FindUi(val label: String, val mapUrl: String)

data class DoneUi(val durationS: Long, val coveragePct: Int?, val finds: List<FindUi>)

/** Land all: enabled by the runner's rule R1 alone, with a result line per drone. */
data class LandAllUi(val enabled: Boolean, val resultLines: List<String>)

/** Everything the five screens draw. The mapper builds it from the runner state; a fake can build it directly. */
data class MissionUiState(
    val phoneMode: Boolean,
    val step: MissionStep,
    val drones: List<DroneRowUi>,
    val plan: PlanUi,
    val checks: List<CheckRowUi>,
    val cap: CapUi,
    val canCheck: Boolean,
    val canFly: Boolean,
    val tiles: List<TileUi>,
    val alert: AlertUi?,
    val done: DoneUi,
    val landAll: LandAllUi,
) {
    val canNext: Boolean get() = drones.any { it.linked }
}

/** The actions the screens send. A3 implements it over the mission runner; tests use a recording fake. */
interface MissionController {
    val ui: StateFlow<MissionUiState>

    fun setPhoneMode(phone: Boolean)
    fun addTello()
    fun addMavlink(host: String)
    fun connect(id: String)
    fun next()
    fun back()
    fun setWidth(m: Int)
    fun setDepth(m: Int)
    fun setHeight(m: Int)
    fun setDirection()
    fun check()

    /** Called after the user confirmed lowering the floor. The controller re-checks the bounds. */
    fun lowerFloor(id: String, pct: Int)
    fun setCapOn(on: Boolean)
    fun neverShowCapWarning()
    fun fly()
    fun endAll()
    fun landAll()
    fun notThem(id: String)
    fun found(id: String)
    fun exportLog()
    fun newMission()
}
