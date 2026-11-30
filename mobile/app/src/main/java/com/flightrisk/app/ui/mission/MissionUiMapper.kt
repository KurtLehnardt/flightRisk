package com.flightrisk.app.ui.mission

import com.flightrisk.mission.checks.BatteryRules
import com.flightrisk.mission.checks.CheckProblem
import com.flightrisk.mission.machine.DroneState
import com.flightrisk.mission.machine.DroneStatus
import com.flightrisk.mission.machine.MissionPhase
import com.flightrisk.mission.machine.MissionState
import com.flightrisk.mission.runtime.LandStatus

/** What the app knows about a drone beyond the runner state. [profile] is the registry profile its adapter declared. */
data class DroneInfo(val name: String, val iconKey: String, val profile: String, val videoLive: Boolean = false)

/** Screen-held inputs the runner state does not carry. */
data class MissionInputs(
    val phoneMode: Boolean = true,
    val userStep: MissionStep = MissionStep.DRONES,
    val widthM: Int = 20,
    val depthM: Int = 20,
    val heightM: Int = 10,
    val directionSet: Boolean = false,
    val coveragePct: Int? = null,
    val targetSet: Boolean = false,
    val capAvailable: Boolean = false,
    val capOn: Boolean = true,
    val capWarningHidden: Boolean = false,
    val info: Map<String, DroneInfo> = emptyMap(),
    val durationS: Long = 0,
    val flownPct: Int? = null,
    val finds: List<FindUi> = emptyList(),
)

/** Builds [MissionUiState] from the runner's state, problems and land results. Pure, so tests need no runner. */
object MissionUiMapper {
    fun stepFor(phase: MissionPhase, userStep: MissionStep): MissionStep = when (phase) {
        MissionPhase.FLYING, MissionPhase.RETURNING, MissionPhase.LANDING_ALL -> MissionStep.FLY
        MissionPhase.DONE -> MissionStep.DONE
        MissionPhase.CHECKING, MissionPhase.READY -> MissionStep.CHECK
        MissionPhase.IDLE, MissionPhase.PLANNED ->
            if (userStep == MissionStep.PLAN) MissionStep.PLAN else MissionStep.DRONES
    }

    fun build(
        state: MissionState,
        problems: Map<String, List<CheckProblem>>,
        landResults: Map<String, LandStatus>,
        inputs: MissionInputs,
    ): MissionUiState {
        val numbered = state.drones.mapIndexed { index, d -> (index + 1) to d }
        fun nameOf(n: Int, d: DroneStatus) = inputs.info[d.id]?.name ?: MissionText.droneName(n)
        val drones = numbered.map { (n, d) ->
            DroneRowUi(
                id = d.id, number = n, name = nameOf(n, d), iconKey = inputs.info[d.id]?.iconKey ?: "",
                linked = d.linkUp, batteryPct = d.snapshot.batteryPct,
                videoLive = inputs.info[d.id]?.videoLive ?: false,
            )
        }
        val planned = numbered.filter { (_, d) -> d.plan != null }
        val checks = planned.map { (n, d) ->
            val profile = inputs.info[d.id]?.profile
            val critical = profile?.let { BatteryRules.criticalPct(it) } ?: 15
            val reasons = (problems[d.id].orEmpty()).map { MissionText.problemText(it, n) }
            CheckRowUi(
                id = d.id, number = n, name = nameOf(n, d),
                passed = d.state is DroneState.Ready && reasons.isEmpty(),
                reasons = reasons,
                floorPct = d.plan?.floorPct ?: 0,
                minFloorPct = BatteryRules.lowestFloorPct(d.plan?.criticalPct ?: critical),
                maxFloorPct = profile?.let { BatteryRules.highestFloorPct(it) } ?: 100,
            )
        }
        val flyingStates = planned.filter { (_, d) -> d.state !is DroneState.Landed }
        val tiles = (if (flyingStates.isEmpty()) planned else flyingStates).map { (n, d) ->
            TileUi(d.id, n, nameOf(n, d), d.snapshot.batteryPct, MissionText.stateText(d.state))
        }
        val holding = numbered.firstOrNull { (_, d) -> d.state is DroneState.Holding }
        val canFly = state.phase == MissionPhase.READY && checks.isNotEmpty() && checks.all { it.passed } &&
            inputs.targetSet
        val lines = numbered.filter { (_, d) -> d.id in landResults }
            .map { (n, d) -> MissionText.landResult(nameOf(n, d), landResults[d.id]) }
        return MissionUiState(
            phoneMode = inputs.phoneMode,
            step = stepFor(state.phase, inputs.userStep),
            drones = drones,
            plan = PlanUi(inputs.widthM, inputs.depthM, inputs.heightM, inputs.coveragePct, inputs.directionSet),
            checks = checks,
            cap = CapUi(inputs.capAvailable, inputs.capOn, inputs.capWarningHidden),
            canCheck = inputs.directionSet && state.drones.any { it.linkUp },
            canFly = canFly,
            tiles = tiles,
            alert = holding?.let { (n, d) -> AlertUi(d.id, n) },
            done = DoneUi(inputs.durationS, inputs.flownPct, inputs.finds),
            landAll = LandAllUi(com.flightrisk.mission.machine.landAllEnabled(state), lines),
        )
    }
}
