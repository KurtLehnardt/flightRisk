package com.flightrisk.app.mission

import com.flightrisk.app.ui.mission.CapUi
import com.flightrisk.app.ui.mission.DroneInfo
import com.flightrisk.app.ui.mission.DroneRowUi
import com.flightrisk.app.ui.mission.FindUi
import com.flightrisk.app.ui.mission.MissionController
import com.flightrisk.app.ui.mission.MissionInputs
import com.flightrisk.app.ui.mission.MissionStep
import com.flightrisk.app.ui.mission.MissionUiMapper
import com.flightrisk.app.ui.mission.MissionUiState
import com.flightrisk.mission.checks.AltitudeLimit
import com.flightrisk.mission.checks.BatteryRules
import com.flightrisk.mission.checks.FloorResult
import com.flightrisk.mission.diag.Diag
import com.flightrisk.mission.diag.DiagEvent
import com.flightrisk.mission.machine.MissionPhase
import com.flightrisk.mission.params.ParamValue
import com.flightrisk.mission.params.PhoneParams
import com.flightrisk.mission.plan.AreaM
import com.flightrisk.mission.plan.MissionPlan
import com.flightrisk.mission.plan.MissionPlanRequest
import com.flightrisk.mission.plan.MissionPlanner
import com.flightrisk.mission.plan.PlanAnchor
import com.flightrisk.mission.plan.PlanRefusedException
import com.flightrisk.mission.runtime.MissionRunner
import com.flightrisk.mission.runtime.MissionSetup
import java.util.UUID
import kotlin.math.roundToInt
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharedFlow
import kotlinx.coroutines.flow.SharingStarted
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asSharedFlow
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.stateIn
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch

/** What the user decided about a match, so the app can resume its search pipeline. */
sealed interface SearchSignal {
    data class NotThem(val droneId: String) : SearchSignal

    data class Found(val droneId: String) : SearchSignal
}

/**
 * The mission screens' controller over the [MissionRunner] (plan section 4). It owns what the runner state does not
 * carry: the drones the user added, the width, depth and height of the area, the anchor, the per-drone return floor
 * and the cap switch. It supplies [MissionInputs] and [DroneInfo] to [MissionUiMapper] and sends every action to the
 * runner. It never decides a safety rule: the preflight, the floor bounds and Land all stay in the mission core.
 *
 * Owner rules: the height cap is on for every new mission; turning it off passes `capAck = true` to the runner and
 * asks for nothing else. Land all is enabled by the runner's own rule, never by this class.
 */
class MissionControllerImpl(
    private val scope: CoroutineScope,
    private val runner: MissionRunner,
    private val settings: MissionSettings,
    private val profiles: DroneProfileStore,
    private val linker: DroneLinker,
    private val bearings: PhoneBearings,
    private val exporter: LogExporter,
    liveVideo: Flow<Set<String>>,
    private val nowMs: () -> Long = System::currentTimeMillis,
    private val newMissionId: () -> String = { UUID.randomUUID().toString() },
) : MissionController {
    private data class Extra(val inputs: MissionInputs, val drones: List<DroneProfile>, val live: Set<String>, val nowMs: Long)

    private val registered = MutableStateFlow(profiles.load())
    private val inputs = MutableStateFlow(
        MissionInputs(phoneMode = settings.phoneMode.value, capWarningHidden = settings.capWarningHidden),
    )
    private val floors = HashMap<String, Int>()
    private val connecting = HashSet<String>()
    private val searchSignals = MutableSharedFlow<SearchSignal>(extraBufferCapacity = 8)
    private var missionId = newMissionId()
    private var anchor: PlanAnchor? = null
    private var startedAtMs = 0L
    private var endedAtMs = 0L
    private var live: Set<String> = emptySet()

    /** The user's answers to a match, for the search pipeline. */
    val searchEvents: SharedFlow<SearchSignal> = searchSignals.asSharedFlow()

    /** True while the target photo is set: Fly needs it. */
    fun setTargetSet(set: Boolean) = inputs.update { it.copy(targetSet = set) }

    private val extra: Flow<Extra> = combine(inputs, registered, liveVideo) { i, d, l -> Extra(i, d, l, nowMs()) }

    override val ui: StateFlow<MissionUiState> = combine(
        runner.state, runner.problems, runner.landResults, extra,
    ) { state, problems, land, x ->
        live = x.live
        if (state.phase == MissionPhase.DONE && endedAtMs == 0L) endedAtMs = x.nowMs
        build(state, problems, land, x)
    }.stateIn(scope, SharingStarted.Eagerly, build(runner.state.value, runner.problems.value, runner.landResults.value, Extra(inputs.value, registered.value, emptySet(), nowMs())))

    private fun build(
        state: com.flightrisk.mission.machine.MissionState,
        problems: Map<String, List<com.flightrisk.mission.checks.CheckProblem>>,
        land: Map<String, com.flightrisk.mission.runtime.LandStatus>,
        x: Extra,
    ): MissionUiState {
        val saved = x.drones
        val info = saved.associate { it.id to DroneInfo(it.name, it.type.iconKey, it.type.profile, it.id in x.live) }
        val flownEnd = if (endedAtMs > 0) endedAtMs else x.nowMs
        val durationS = if (startedAtMs > 0) ((flownEnd - startedAtMs) / 1000).coerceAtLeast(0) else 0
        val capAvailable = saved.any { it.type == DroneType.MAVLINK }
        val base = MissionUiMapper.build(
            state, problems, land,
            x.inputs.copy(
                info = info,
                capAvailable = capAvailable,
                durationS = durationS,
                flownPct = x.inputs.coveragePct,
            ),
        )
        val rows = saved.mapIndexed { index, profile ->
            val status = state.drone(profile.id)
            DroneRowUi(
                id = profile.id,
                number = index + 1,
                name = profile.name,
                iconKey = profile.type.iconKey,
                linked = status?.linkUp == true,
                batteryPct = status?.snapshot?.batteryPct,
                videoLive = profile.id in x.live,
            )
        }
        // Before a flight the screen follows the user's own step, so Back works from Check, and a failed check
        // (the mission falls back to PLANNED) keeps showing the Check screen.
        val beforeFlight = state.phase in BEFORE_FLIGHT
        val step = if (beforeFlight) x.inputs.userStep else base.step
        return base.copy(
            drones = rows,
            step = step,
            cap = CapUi(capAvailable, x.inputs.capOn, x.inputs.capWarningHidden),
            canFly = base.canFly && x.live.isNotEmpty(),
        )
    }

    // -- mode and drones ---------------------------------------------------------------------------------------------

    override fun setPhoneMode(phone: Boolean) {
        settings.setPhoneMode(phone)
        inputs.update { it.copy(phoneMode = phone) }
    }

    override fun addTello() {
        if (registered.value.any { it.type == DroneType.TELLO }) return
        add(DroneType.TELLO, "Tello", "")
    }

    override fun addMavlink(host: String) {
        val text = host.trim()
        if (text.isEmpty() || registered.value.any { it.address == text }) return
        val count = registered.value.count { it.type == DroneType.MAVLINK }
        if (count >= PhoneParams.MAX_MAVLINK_DRONES) return
        add(DroneType.MAVLINK, "Drone ${count + 1}", text)
    }

    private fun add(type: DroneType, name: String, address: String) {
        val next = registered.value + DroneProfile("drone-${registered.value.size + 1}-${type.wire}", type, name, address)
        registered.value = next
        profiles.save(next)
    }

    override fun connect(id: String) {
        val profile = registered.value.firstOrNull { it.id == id } ?: return
        synchronized(connecting) { if (!connecting.add(id)) return }
        scope.launch(Dispatchers.IO) {
            try {
                val port = mavlinkVideoPort(registered.value.filter { it.type == DroneType.MAVLINK }.indexOf(profile))
                val ok = linker.connect(runner, profile, port)
                if (!ok) Diag.e(DiagEvent.REFUSAL) { mapOf("what" to "connect_failed", "drone" to id) }
            } finally {
                synchronized(connecting) { connecting.remove(id) }
            }
        }
    }

    // -- plan --------------------------------------------------------------------------------------------------------

    override fun next() {
        inputs.update { it.copy(userStep = MissionStep.PLAN) }
        replan()
    }

    override fun back() {
        inputs.update {
            it.copy(userStep = if (it.userStep == MissionStep.CHECK) MissionStep.PLAN else MissionStep.DRONES)
        }
    }

    override fun setWidth(m: Int) = trySize(m, inputs.value.depthM, inputs.value.heightM)

    override fun setDepth(m: Int) = trySize(inputs.value.widthM, m, inputs.value.heightM)

    override fun setHeight(m: Int) = trySize(inputs.value.widthM, inputs.value.depthM, m)

    /** Takes new area values only when the planner accepts them (for example, a height above the limit is refused). */
    private fun trySize(width: Int, depth: Int, height: Int) {
        val before = inputs.value
        inputs.update { it.copy(widthM = width, depthM = depth, heightM = height) }
        if (replan() == null && canPlanNow()) inputs.value = before
    }

    override fun setDirection() {
        scope.launch {
            val heading = bearings.headingDeg() ?: return@launch
            val spot = bearings.position() ?: firstMavlinkPosition()
            val needsAnchor = registered.value.any { it.type == DroneType.MAVLINK }
            if (needsAnchor && spot == null) return@launch
            anchor = spot?.let { runCatching { PlanAnchor(it.lat, it.lon, heading) }.getOrNull() }
            inputs.update { it.copy(directionSet = true) }
            replan()
        }
    }

    private fun firstMavlinkPosition(): Spot? {
        val state = runner.state.value
        for (profile in registered.value.filter { it.type == DroneType.MAVLINK }) {
            val snap = state.drone(profile.id)?.snapshot ?: continue
            val lat = snap.latE7
            val lon = snap.lonE7
            if (lat != null && lon != null) return Spot(lat / 1e7, lon / 1e7)
        }
        return null
    }

    private fun canPlanNow(): Boolean {
        val linked = linkedProfiles()
        if (linked.isEmpty()) return false
        return linked.first().type == DroneType.TELLO || anchor != null
    }

    private fun linkedProfiles(): List<DroneProfile> {
        val state = runner.state.value
        val linked = registered.value.filter { state.drone(it.id)?.linkUp == true }
        // One plan flies one kind of drone: the kind of the first linked drone.
        val kind = linked.firstOrNull()?.type ?: return emptyList()
        return linked.filter { it.type == kind }
    }

    /** The cap value of the registry for [profile]. */
    private fun capCm(profile: String): Int =
        (PhoneParams.rowsById[AltitudeLimit.CAP_ID]?.defaults?.get(profile) as? ParamValue.Num)?.value?.toInt() ?: DEFAULT_CAP_CM

    private fun airframeMaxCm(profile: String, capOn: Boolean): Int? {
        val row = PhoneParams.rowsById[AltitudeLimit.AIRFRAME_MAX_ID]
        val known = (row?.defaults?.get(profile) as? ParamValue.Num)?.value?.toInt()
        if (known != null || capOn) return known
        // The cap is off for a drone with no known airframe maximum: the registry's highest allowed value limits it.
        return row?.bounds?.get(profile)?.hi?.toInt()
    }

    /** Plans the mission for the linked drones and gives it to the runner. Returns the plan, or null when none. */
    private fun replan(): MissionPlan? {
        val linked = linkedProfiles()
        if (linked.isEmpty()) return null
        val first = linked.first()
        val profile = first.type.profile
        val i = inputs.value
        val capOn = if (first.type == DroneType.MAVLINK) i.capOn else true
        val limit = AltitudeLimit.limitCm(capOn, capCm(profile), airframeMaxCm(profile, capOn))
        val ids = linked.map { it.id }
        val request = if (first.type == DroneType.TELLO) {
            MissionPlanRequest(profile = profile, droneIds = ids, altitudeLimitCm = limit)
        } else {
            val at = anchor ?: return null
            MissionPlanRequest(
                profile = profile, droneIds = ids, altitudeLimitCm = limit, anchor = at,
                areaM = AreaM(i.widthM.toDouble(), i.depthM.toDouble()), heightCm = i.heightM * 100,
            )
        }
        val plan = try {
            MissionPlanner.plan(request)
        } catch (e: PlanRefusedException) {
            Diag.e(e) { mapOf("what" to "plan_refused", "id" to e.refusal.id) }
            return null
        }
        val setup = MissionSetup(
            mission = missionId,
            altitudeLimitCm = limit,
            capOn = capOn,
            capAck = !capOn,
            floorPct = floors.toMap(),
        )
        val planned = runner.plan(plan, setup)
        if (!planned.accepted) return null
        val pct = plan.scale.coverageFraction?.let { (it * 100).roundToInt().coerceIn(0, 100) }
        inputs.update { it.copy(coveragePct = pct) }
        return plan
    }

    // -- check -------------------------------------------------------------------------------------------------------

    override fun check() {
        if (replan() == null) return
        inputs.update { it.copy(userStep = MissionStep.CHECK) }
        runner.check()
    }

    override fun lowerFloor(id: String, pct: Int) {
        val drone = runner.state.value.drone(id) ?: return
        val profile = registered.value.firstOrNull { it.id == id }?.type?.profile ?: return
        val current = drone.plan?.floorPct ?: BatteryRules.defaultFloorPct(profile)
        val change = BatteryRules.floorChange(profile, current, pct, confirmed = true)
        if (change.result != FloorResult.OK) return
        floors[id] = pct
        recheck()
    }

    override fun setCapOn(on: Boolean) {
        inputs.update { it.copy(capOn = on) }
        recheck()
    }

    override fun neverShowCapWarning() {
        settings.hideCapWarning()
        inputs.update { it.copy(capWarningHidden = true) }
    }

    /** A changed setting re-plans and checks again; a plan the runner refuses leaves the old one. */
    private fun recheck() {
        if (replan() != null) runner.check()
    }

    // -- fly ---------------------------------------------------------------------------------------------------------

    override fun fly() {
        val problem = runner.fly(inputs.value.targetSet)
        if (problem != null) {
            Diag.e(DiagEvent.REFUSAL) { mapOf("what" to "fly_refused", "code" to problem.code) }
            return
        }
        startedAtMs = nowMs()
        endedAtMs = 0L
        inputs.update { it.copy(finds = emptyList()) }
    }

    override fun endAll() = runner.endAll()

    override fun landAll() = runner.landAll()

    /** The search pipeline found a possible match in the video of [droneId]. */
    fun matchAlert(droneId: String, score: Float, latE7: Int?, lonE7: Int?) {
        val pm = Math.floor(score * 1000.0 + 0.5).toInt().coerceIn(0, 1000)
        runner.matchAlert(droneId, pm, latE7, lonE7)
    }

    override fun notThem(id: String) {
        runner.notThem(id)
        searchSignals.tryEmit(SearchSignal.NotThem(id))
    }

    override fun found(id: String) {
        val snap = runner.state.value.drone(id)?.snapshot
        val lat = snap?.latE7
        val lon = snap?.lonE7
        runner.found(id, lat, lon)
        val number = inputs.value.finds.size + 1
        val url = if (lat != null && lon != null) "geo:${lat / 1e7},${lon / 1e7}?q=${lat / 1e7},${lon / 1e7}" else ""
        inputs.update { it.copy(finds = it.finds + FindUi("Find $number", url)) }
        searchSignals.tryEmit(SearchSignal.Found(id))
    }

    // -- done --------------------------------------------------------------------------------------------------------

    override fun exportLog() {
        runner.flushLog()
        exporter.export()
    }

    override fun newMission() {
        missionId = newMissionId()
        floors.clear()
        startedAtMs = 0L
        endedAtMs = 0L
        inputs.update {
            it.copy(userStep = MissionStep.PLAN, capOn = true, finds = emptyList(), coveragePct = null)
        }
        replan()
    }

    /** The newest picture of every live drone, for the search pipeline's drone attribution. */
    fun liveDrones(): Set<String> = live

    private companion object {
        val BEFORE_FLIGHT = setOf(MissionPhase.IDLE, MissionPhase.PLANNED, MissionPhase.CHECKING, MissionPhase.READY)
        const val DEFAULT_CAP_CM = 12_000
    }
}
