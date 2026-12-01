package com.flightrisk.mission.runtime

import com.flightrisk.mission.checks.CheckProblem
import com.flightrisk.mission.checks.Preflight
import com.flightrisk.mission.checks.PreflightInput
import com.flightrisk.mission.diag.Diag
import com.flightrisk.mission.diag.DiagEvent
import com.flightrisk.mission.drone.mavlink.ConnectInfo
import com.flightrisk.mission.drone.mavlink.MavClock
import com.flightrisk.mission.drone.mavlink.MavConfig
import com.flightrisk.mission.drone.mavlink.MavOutcome
import com.flightrisk.mission.drone.mavlink.MavSnapshot
import com.flightrisk.mission.drone.mavlink.MavTransport
import com.flightrisk.mission.drone.mavlink.MavlinkClient
import com.flightrisk.mission.drone.tello.TelloAdapter
import com.flightrisk.mission.drone.tello.TelloConfig
import com.flightrisk.mission.drone.tello.TelloParams
import com.flightrisk.mission.log.LogEntry
import com.flightrisk.mission.log.MissionLog
import com.flightrisk.mission.log.MissionLogStore
import com.flightrisk.mission.machine.Command
import com.flightrisk.mission.machine.DroneCommand
import com.flightrisk.mission.machine.DroneKind
import com.flightrisk.mission.machine.Event
import com.flightrisk.mission.machine.Field
import com.flightrisk.mission.machine.MissionState
import com.flightrisk.mission.machine.Outcome
import com.flightrisk.mission.machine.PlanDrone
import com.flightrisk.mission.machine.ResultCommand
import com.flightrisk.mission.machine.TelemetryUpdate
import com.flightrisk.mission.machine.initialState
import com.flightrisk.mission.machine.landAllEnabled
import com.flightrisk.mission.machine.step
import com.flightrisk.mission.net.DroneNetwork
import com.flightrisk.mission.net.NoOpDroneNetwork
import com.flightrisk.mission.plan.DronePlan
import com.flightrisk.mission.plan.MissionPlan
import com.flightrisk.mission.plan.PlanAnchor
import com.flightrisk.mission.plan.latLonToFrame
import com.flightrisk.mission.video.RtpH264
import java.io.IOException
import java.net.DatagramPacket
import java.net.InetSocketAddress
import java.net.SocketTimeoutException
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CountDownLatch
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit
import kotlin.math.roundToInt
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.serialization.json.JsonObject

/** Receives each H.264 NAL unit (no start code) of a drone's video. May be called from any thread. */
fun interface VideoSink {
    fun onNal(droneId: String, nal: ByteArray, atMs: Long)

    companion object {
        val NONE: VideoSink = VideoSink { _, _, _ -> }
    }
}

/** The result of Land all for one drone, as the Ground tab's LAND ALL shows it (spec section 8). */
enum class LandStatus { SENT, ACKNOWLEDGED, NO_ANSWER }

/** What [MissionRunner.plan] did: whether the reducer took the plan, and the contract `fleet_plan` payload. */
data class PlannedMission(val accepted: Boolean, val fleetPlan: JsonObject)

/**
 * The mission runner (spec section 2): it owns the clock, the adapters and the reducer. Every adapter report becomes
 * a reducer event, every command the reducer returns is executed through the adapters, and a `Tick` goes in every
 * [tickMs] (at most 100 ms).
 *
 * Safety design. Events are applied one at a time under one lock, and the lock is held only for the pure `step` and
 * for starting each command: no command is awaited under it, and every command runs in its own coroutine. So a
 * pending command, a slow adapter or the search state can never delay Land all: [landAll] runs the reducer on the
 * caller's thread, and the reducer sends `Land` to every drone with a control link. A command that throws never
 * stops the commands after it. The adapters hold the rest of the contract: a land pre-empts any other operation.
 *
 * The runner lives at application scope, not in a screen. Call [close] when the app is done with it: that stops the
 * heartbeats (the MAVLink GCS failsafe then acts) and closes every socket. [appStop] first, on Android, lands every
 * Tello in flight.
 */
class MissionRunner(
    private val scope: CoroutineScope,
    private val network: DroneNetwork = NoOpDroneNetwork,
    private val logStore: MissionLogStore? = null,
    private val clock: MavClock = MavClock.SYSTEM,
    private val tickMs: Long = DEFAULT_TICK_MS,
    private val video: VideoSink = VideoSink.NONE,
) : AutoCloseable {
    init {
        require(tickMs in 1..MAX_TICK_MS) { "The tick must be at most $MAX_TICK_MS ms" }
    }

    private val lock = Any()
    private var current: MissionState = initialState()
    private val stateFlow = MutableStateFlow(current)
    private val landFlow = MutableStateFlow<Map<String, LandStatus>>(emptyMap())
    private val problemFlow = MutableStateFlow<Map<String, List<CheckProblem>>>(emptyMap())
    private val fleetPlanFlow = MutableStateFlow<JsonObject?>(null)

    private val tellos = ConcurrentHashMap<String, TelloAdapter>()
    private val mavs = ConcurrentHashMap<String, MavDrone>()
    private val videoSockets = ConcurrentHashMap<String, Job>()
    private val lastNalAt = ConcurrentHashMap<String, Long>()

    @Volatile private var anchor: PlanAnchor? = null

    @Volatile private var setup: MissionSetup? = null

    @Volatile private var closed = false

    private val logOps = LinkedBlockingQueue<LogOp>()
    private val logThread = Thread({ runLogWriter() }, "mission-log").apply { isDaemon = true; start() }
    private val ticker: Job = scope.launch(Dispatchers.Default) { tickLoop() }

    /** The reducer's state. */
    val state: StateFlow<MissionState> get() = stateFlow

    /** Per drone, how the last Land all or land went. */
    val landResults: StateFlow<Map<String, LandStatus>> get() = landFlow

    /** Per drone, the problems of its last preflight, with the numbers the UI words them with. */
    val problems: StateFlow<Map<String, List<CheckProblem>>> get() = problemFlow

    /** The contract `fleet_plan` payload of the accepted plan, or null. */
    val fleetPlan: StateFlow<JsonObject?> get() = fleetPlanFlow

    /** True when any drone has a control link: the Land all button's enabled state (`S-LANDALL`). */
    val landAllEnabled: Boolean get() = landAllEnabled(stateFlow.value)

    // -------------------------------------------------------------------------------------------------------------
    // Drones

    /**
     * Connects a Tello. Its video goes to the [VideoSink]. Returns false when the Tello did not answer `command`.
     * The adapter reports its link, telemetry and command results as events.
     */
    suspend fun addTello(
        id: String,
        config: TelloConfig,
        params: TelloParams = TelloParams.fromRegistry(),
        settlePollMs: Long = 20,
    ): Boolean {
        val adapter = TelloAdapter(
            id = id,
            config = config,
            scope = scope,
            emit = { event -> dispatch(fixTelloTelemetry(event)) },
            params = params,
            network = network,
            nowMs = { clock.nowMs() },
            settlePollMs = settlePollMs,
        )
        tellos[id] = adapter
        if (!adapter.connect()) {
            tellos.remove(id)
            adapter.close()
            return false
        }
        adapter.startVideo { nal -> onNal(id, nal) }
        adapter.startStream()
        return true
    }

    /** The local port a Tello's state stream listens on (the fake Tello of a test streams to it). */
    fun telloStatePort(id: String): Int = tellos[id]?.localStatePort ?: -1

    /** The local port a Tello's raw video listens on. */
    fun telloVideoPort(id: String): Int = tellos[id]?.localVideoPort ?: -1

    /**
     * Connects a MAVLink drone over [transport]: waits for its heartbeat, then asks for its message streams. The
     * client's link listener becomes `LinkUp` and `LinkDown`. On any failure the client is closed and nothing stays.
     */
    suspend fun addMavlink(
        id: String,
        transport: MavTransport,
        config: MavConfig = MavConfig(),
        connectTimeoutMs: Long = DEFAULT_CONNECT_TIMEOUT_MS,
    ): MavOutcome<ConnectInfo> {
        val client = MavlinkClient(id, transport, scope, clock, config) { up ->
            dispatch(if (up) Event.LinkUp(id, DroneKind.MAVLINK) else Event.LinkDown(id))
        }
        mavs[id] = MavDrone(id, client)
        val result = client.connect(connectTimeoutMs)
        if (result !is MavOutcome.Ok) {
            mavs.remove(id)
            client.close()
            return result
        }
        client.requestStreams()
        return result
    }

    /** Receives a MAVLink drone's RTP/H.264 video on UDP [port] and passes its NAL units to the [VideoSink]. */
    fun startMavlinkVideo(id: String, port: Int) {
        val socket = network.openDatagramSocket()
        socket.reuseAddress = true
        socket.bind(InetSocketAddress(port))
        videoSockets[id] = scope.launch(Dispatchers.IO) {
            val rtp = RtpH264()
            val buffer = ByteArray(VIDEO_BUFFER)
            val packet = DatagramPacket(buffer, buffer.size)
            try {
                while (isActive) {
                    try {
                        packet.length = buffer.size
                        socket.soTimeout = RECEIVE_SLICE_MS
                        socket.receive(packet)
                    } catch (_: SocketTimeoutException) {
                        continue
                    } catch (_: IOException) {
                        break
                    }
                    for (nal in rtp.push(buffer, packet.length)) onNal(id, nal.data)
                }
            } finally {
                runCatching { socket.close() }
            }
        }
    }

    /** The local port of a MAVLink drone's video socket is the one given; this reads a drone's newest-frame age. */
    fun videoAgeMs(id: String): Long? = lastNalAt[id]?.let { clock.nowMs() - it }

    /** Drones whose newest video unit is younger than [LIVE_VIDEO_MS]. */
    fun liveVideoDrones(): Int {
        val now = clock.nowMs()
        return lastNalAt.values.count { now - it <= LIVE_VIDEO_MS }
    }

    private fun onNal(id: String, nal: ByteArray) {
        val now = clock.nowMs()
        lastNalAt[id] = now
        video.onNal(id, nal, now)
    }

    // -------------------------------------------------------------------------------------------------------------
    // Operator actions

    /**
     * Plans [plan] with [setup]. The reducer takes it only before a flight starts; [PlannedMission.accepted] says
     * whether it did. The anchor of the plan frame is kept for placing MAVLink positions on the plan.
     */
    fun plan(plan: MissionPlan, setup: MissionSetup): PlannedMission {
        val input = RunnerPlan.input(plan, setup)
        val fleet = RunnerPlan.fleetPlanJson(plan)
        synchronized(lock) {
            dispatch(Event.Plan(input))
            val accepted = current.plan === input
            if (accepted) {
                this.setup = setup
                anchor = plan.anchor
                fleetPlanFlow.value = fleet
                problemFlow.value = emptyMap()
            }
            return PlannedMission(accepted, fleet)
        }
    }

    /** Runs every planned drone's preflight. */
    fun check() = dispatch(Event.Check)

    /**
     * Starts the flight. Fly needs a target photo and at least one drone with live video (spec section 5.4): the
     * returned problem says which is missing, and nothing is sent then. Null when the flight started or the
     * reducer ignored it (it accepts Fly only in `READY`).
     */
    fun fly(targetSet: Boolean): CheckProblem? {
        Preflight.videoProblem(liveVideoDrones())?.let { return it }
        dispatch(Event.Fly(targetSet))
        return null
    }

    fun endAll() = dispatch(Event.EndAll)

    /**
     * Land all (R1): from any state and any screen. It runs the reducer now, on the caller's thread, and it reads
     * neither the mission nor the search state: the reducer sends `Land` to every drone with a control link.
     */
    fun landAll() {
        landFlow.value = emptyMap()
        Diag.i(DiagEvent.MISSION_LAND_ALL) { mapOf("drones" to current.drones.count { it.controlLink }) }
        dispatch(Event.LandAll)
    }

    fun landOne(id: String) = dispatch(Event.LandOne(id))

    fun resume(id: String) = dispatch(Event.Resume(id))

    /** A match from the search pipeline: the score times 1000, rounded half up. R9 holds the drone. */
    fun matchAlert(id: String, scorePm: Int, latE7: Int?, lonE7: Int?) = dispatch(Event.MatchAlert(id, scorePm, latE7, lonE7))

    fun notThem(id: String) = dispatch(Event.NotThem(id))

    fun found(id: String, latE7: Int?, lonE7: Int?) = dispatch(Event.Found(id, latE7, lonE7))

    /** Android `onDestroy` (`S-LIFECYCLE`): every Tello in flight lands. MAVLink drones are left to their GCS failsafe. */
    fun appStop() = dispatch(Event.AppStop)

    /**
     * [appStop], then blocks until every Land it sent is acknowledged or answered with nothing, at most [timeoutMs].
     * Returns the drones whose Land had no answer yet when the wait ended (empty when all answered). Call it off any
     * thread the land answers need; the answers arrive on the adapters' own threads.
     */
    fun appStopAndWait(timeoutMs: Long = 2_000): List<String> {
        appStop()
        val waiting = landFlow.value.filterValues { it == LandStatus.SENT }.keys
        val deadline = System.nanoTime() + timeoutMs * 1_000_000
        while (true) {
            val open = waiting.filter { landFlow.value[it] == LandStatus.SENT }
            if (open.isEmpty() || closed || System.nanoTime() >= deadline) return open.sorted()
            Thread.sleep(10)
        }
    }

    // -------------------------------------------------------------------------------------------------------------
    // The event loop

    /** Applies [event] and executes the commands it yields. Thread safe; never blocks on a drone. */
    fun dispatch(event: Event) {
        synchronized(lock) {
            if (closed) return
            noteResult(event)
            val before = current
            val result = step(before, event, clock.nowMs())
            current = result.state
            stateFlow.value = result.state
            val plan = result.state.plan
            if (plan != null && plan !== before.plan) logOps.put(LogOp.Open(plan.mission))
            for (command in result.commands) {
                try {
                    when (command) {
                        is Command.Log -> logOps.put(LogOp.Append(command.entry))
                        is DroneCommand -> execute(command)
                    }
                } catch (e: CancellationException) {
                    throw e
                } catch (e: Exception) {
                    Diag.e(e) { mapOf("what" to "execute") }
                }
            }
        }
    }

    private fun noteResult(event: Event) {
        if (event is Event.CommandResult && event.cmd == ResultCommand.LAND) {
            val status = if (event.outcome == Outcome.OK) LandStatus.ACKNOWLEDGED else LandStatus.NO_ANSWER
            landFlow.value = landFlow.value + (event.id to status)
        }
    }

    private suspend fun tickLoop() {
        while (scope.isActive && !closed) {
            try {
                dispatch(Event.Tick)
                pollMavlink()
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                Diag.e(e) { mapOf("what" to "tick") }
            }
            delay(tickMs)
        }
    }

    // -------------------------------------------------------------------------------------------------------------
    // Commands

    private fun execute(command: DroneCommand) {
        if (command is DroneCommand.Land) landFlow.value = landFlow.value + (command.id to LandStatus.SENT)
        val tello = tellos[command.id]
        val mav = mavs[command.id]
        when {
            tello != null -> executeTello(tello, command)
            mav != null -> scope.launch(Dispatchers.IO) { runMavlink(mav, command) }
            else -> Diag.e(DiagEvent.REFUSAL) { mapOf("drone" to command.id, "reason" to "no_adapter") }
        }
    }

    private fun executeTello(adapter: TelloAdapter, command: DroneCommand) {
        when (command) {
            is DroneCommand.RunPreflight -> scope.launch(Dispatchers.IO) { preflightTello(command.id) }
            is DroneCommand.Lanes -> adapter.submit(
                DroneCommand.Lanes(command.id, (command.route as? DronePlan)?.let { RunnerPlan.telloMoves(it) }),
            )
            is DroneCommand.Upload -> refuse(command.id, ResultCommand.UPLOAD)
            else -> adapter.submit(command)
        }
    }

    private fun refuse(id: String, cmd: ResultCommand) {
        scope.launch(Dispatchers.IO) { dispatch(Event.CommandResult(id, cmd, Outcome.REFUSED)) }
    }

    private suspend fun runMavlink(drone: MavDrone, command: DroneCommand) {
        val client = drone.client
        val id = drone.id
        try {
            val outcome: Outcome? = when (command) {
                is DroneCommand.RunPreflight -> {
                    preflightMavlink(drone)
                    null
                }
                is DroneCommand.Upload -> {
                    val route = command.route as? DronePlan
                    if (route == null) {
                        dispatch(Event.CommandResult(id, ResultCommand.UPLOAD, Outcome.REFUSED))
                        null
                    } else {
                        report(id, ResultCommand.UPLOAD, client.uploadMission(RunnerPlan.mavItems(route), RunnerPlan.homePoint(route)))
                        null
                    }
                }
                is DroneCommand.Takeoff -> report(id, ResultCommand.TAKEOFF, client.start())
                is DroneCommand.Hold -> report(id, ResultCommand.HOLD, client.hold())
                is DroneCommand.Resume -> report(id, ResultCommand.RESUME, client.resume())
                is DroneCommand.ReturnHome -> report(id, ResultCommand.RETURN_HOME, client.returnHome())
                is DroneCommand.Land -> report(id, ResultCommand.LAND, client.land())
                is DroneCommand.Lanes -> {
                    dispatch(Event.CommandResult(id, ResultCommand.LANES, Outcome.REFUSED))
                    null
                }
                is DroneCommand.StartLanes -> {
                    dispatch(Event.CommandResult(id, ResultCommand.START_LANES, Outcome.REFUSED))
                    null
                }
            }
            check(outcome == null || outcome in Outcome.entries)
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            Diag.e(e) { mapOf("drone" to id, "what" to "mavlink_command") }
            resultFor(command)?.let { dispatch(Event.CommandResult(id, it, Outcome.REFUSED)) }
        }
    }

    /** The adapter's [MavOutcome] becomes the reducer's `CommandResult`. */
    private fun report(id: String, cmd: ResultCommand, result: MavOutcome<*>): Outcome {
        dispatch(Event.CommandResult(id, cmd, result.outcome))
        return result.outcome
    }

    private fun resultFor(command: DroneCommand): ResultCommand? = when (command) {
        is DroneCommand.Upload -> ResultCommand.UPLOAD
        is DroneCommand.Takeoff -> ResultCommand.TAKEOFF
        is DroneCommand.Hold -> ResultCommand.HOLD
        is DroneCommand.Resume -> ResultCommand.RESUME
        is DroneCommand.ReturnHome -> ResultCommand.RETURN_HOME
        is DroneCommand.Land -> ResultCommand.LAND
        else -> null
    }

    // -------------------------------------------------------------------------------------------------------------
    // Preflight

    private fun planOf(id: String): Pair<PlanDrone, MissionSetup>? {
        val drone = current.drone(id)?.plan ?: return null
        val s = setup ?: return null
        return drone to s
    }

    private fun finishPreflight(id: String, problems: List<CheckProblem>) {
        problemFlow.value = problemFlow.value + (id to problems)
        dispatch(Event.PreflightResult(id, problems.map { it.code }))
    }

    private fun preflightTello(id: String) {
        val (drone, s) = planOf(id) ?: return finishPreflight(id, listOf(CheckProblem("not_planned")))
        val temperature = tellos[id]?.boardTempHighC
        val input = PreflightInput(
            profile = com.flightrisk.mission.params.PhoneParams.PROFILE_TELLO,
            floorPct = drone.floorPct,
            slotCm = drone.slotCm,
            ceilingCm = drone.ceilingCm,
            geofenceCm = drone.geofenceCm,
            altitudeLimitCm = s.altitudeLimitCm,
            capOn = s.capOn,
            fleetSize = current.plan?.drones?.size ?: 1,
            batteryPct = current.drone(id)?.snapshot?.batteryPct,
            boardTempHighC = temperature,
        )
        val problems = Preflight.problems(input).toMutableList()
        // Fail closed: a Tello that has not reported its board temperature is not cleared to take off.
        if (temperature == null) problems += CheckProblem(com.flightrisk.mission.checks.ProblemCodes.TEMPERATURE_UNKNOWN)
        finishPreflight(id, problems)
    }

    private suspend fun preflightMavlink(drone: MavDrone) {
        val id = drone.id
        val (planned, s) = planOf(id) ?: return finishPreflight(id, listOf(CheckProblem("not_planned")))
        val client = drone.client
        val snap = client.snapshot()
        val autopilot = snap.autopilot?.wire
        val home = (client.requestHome() as? MavOutcome.Ok)?.value
        val values: Map<String, Double> = scopeRead(client, Preflight.paramNames(autopilot))
        val frame = anchor
        val offset = if (home != null && frame != null) {
            val at = latLonToFrame(frame, home.latE7 / 1e7, home.lonE7 / 1e7)
            Pair((planned.homeXCm - at.x).roundToInt(), (planned.homeYCm - at.y).roundToInt())
        } else {
            null
        }
        val input = PreflightInput(
            profile = com.flightrisk.mission.params.PhoneParams.PROFILE_GENERIC,
            floorPct = planned.floorPct,
            slotCm = planned.slotCm,
            ceilingCm = planned.ceilingCm,
            geofenceCm = planned.geofenceCm,
            altitudeLimitCm = s.altitudeLimitCm,
            capOn = s.capOn,
            fleetSize = current.plan?.drones?.size ?: 1,
            batteryPct = snap.batteryPct,
            gpsFixType = snap.gpsFix,
            satellites = snap.satellites,
            homeSet = home != null,
            homeOffsetXCm = offset?.first,
            homeOffsetYCm = offset?.second,
            autopilot = autopilot,
            sysid = snap.sysid,
            readParam = { name -> values[name] },
        )
        finishPreflight(id, Preflight.problems(input))
    }

    /** Reads [names] in parallel; a name the vehicle does not know (a renamed parameter) is simply absent. */
    private suspend fun scopeRead(client: MavlinkClient, names: List<String>): Map<String, Double> =
        kotlinx.coroutines.coroutineScope {
            names.map { name ->
                async {
                    val reading = (client.readParam(name) as? MavOutcome.Ok)?.value
                    if (reading == null) null else name to reading.value
                }
            }.awaitAll().filterNotNull().toMap()
        }

    // -------------------------------------------------------------------------------------------------------------
    // Telemetry

    /**
     * A Tello's motors run exactly when it flies, so `armed` follows `airborne`, as spec section 4.6 says. The
     * reducer declares touchdown only when the drone is both not airborne and not armed.
     */
    private fun fixTelloTelemetry(event: Event): Event {
        if (event !is Event.Telemetry) return event
        val update = event.update
        if (update.airborne !is Field.Set || update.armed !is Field.Keep) return event
        return event.copy(update = update.copy(armed = update.airborne))
    }

    private fun pollMavlink() {
        val now = clock.nowMs()
        for (drone in mavs.values) {
            val snap = drone.client.snapshot()
            if (!snap.linkUp) continue
            val update = telemetryOf(snap, anchor)
            if (update == drone.lastUpdate && now - drone.lastAt < TELEMETRY_REPEAT_MS) continue
            drone.lastUpdate = update
            drone.lastAt = now
            dispatch(Event.Telemetry(drone.id, update))
        }
    }

    /** The reducer's telemetry of a MAVLink snapshot (spec section 4.6). */
    internal fun telemetryOf(snap: MavSnapshot, anchor: PlanAnchor?): TelemetryUpdate {
        val lat = snap.latE7
        val lon = snap.lonE7
        val point = if (anchor != null && lat != null && lon != null) latLonToFrame(anchor, lat / 1e7, lon / 1e7) else null
        return TelemetryUpdate(
            airborne = Field.Set(snap.landed?.let { it != "on_ground" }),
            armed = Field.Set(snap.armed),
            xCm = Field.Set(point?.x?.roundToInt()),
            yCm = Field.Set(point?.y?.roundToInt()),
            altCm = Field.Set(snap.relAltMm?.let { Math.floorDiv(it, 10) }),
            batteryPct = Field.Set(snap.batteryPct),
            batteryAtMs = Field.Set(snap.batteryAtMs),
            mode = Field.Set(snap.mode),
            commanded = Field.Set(snap.commanded),
            missionItem = Field.Set(snap.missionItem),
            latE7 = Field.Set(lat),
            lonE7 = Field.Set(lon),
        )
    }

    // -------------------------------------------------------------------------------------------------------------
    // Log

    private sealed interface LogOp {
        data class Open(val mission: String) : LogOp

        data class Append(val entry: LogEntry) : LogOp

        data class Flush(val done: CountDownLatch) : LogOp

        data object Stop : LogOp
    }

    private fun runLogWriter() {
        var log: MissionLog? = null
        val pending = ArrayDeque<LogEntry>()
        while (true) {
            when (val op = logOps.take()) {
                LogOp.Stop -> return
                is LogOp.Flush -> op.done.countDown()
                is LogOp.Open -> {
                    log = open(op.mission)
                    if (log != null) while (pending.isNotEmpty()) log.append(pending.removeFirst())
                }
                is LogOp.Append -> {
                    val entry = op.entry
                    // Entries before the first plan wait for it. A land is never lost: it opens a log of its own.
                    if (log == null && logStore != null && entry.kind in OPENS_LOG) {
                        log = open(UUID.randomUUID().toString())
                        if (log != null) while (pending.isNotEmpty()) log.append(pending.removeFirst())
                    }
                    if (log != null) {
                        log.append(entry)
                    } else {
                        if (pending.size >= MAX_PENDING_LOG) pending.removeFirst()
                        pending.addLast(entry)
                    }
                }
            }
        }
    }

    private fun open(mission: String): MissionLog? = try {
        logStore?.open(mission)
    } catch (e: Exception) {
        Diag.e(e) { mapOf("what" to "open_log") }
        null
    }

    /** Waits until every log line decided so far is written (the log is written by its own thread). */
    fun flushLog(timeoutMs: Long = 5_000): Boolean {
        val done = CountDownLatch(1)
        logOps.put(LogOp.Flush(done))
        return done.await(timeoutMs, TimeUnit.MILLISECONDS)
    }

    // -------------------------------------------------------------------------------------------------------------

    override fun close() {
        synchronized(lock) {
            if (closed) return
            closed = true
        }
        ticker.cancel()
        videoSockets.values.forEach { it.cancel() }
        tellos.values.forEach { runCatching { it.close() } }
        mavs.values.forEach { runCatching { it.client.close() } }
        flushLog(1_000)
        logOps.put(LogOp.Stop)
        logThread.join(1_000)
    }

    private class MavDrone(val id: String, val client: MavlinkClient) {
        @Volatile var lastUpdate: TelemetryUpdate? = null

        @Volatile var lastAt: Long = 0
    }

    companion object {
        /** The reducer wants a tick at least every 100 ms. */
        const val MAX_TICK_MS = 100L
        const val DEFAULT_TICK_MS = 50L
        const val LIVE_VIDEO_MS = 2_000L
        private const val DEFAULT_CONNECT_TIMEOUT_MS = 10_000L
        private const val TELEMETRY_REPEAT_MS = 1_000L
        private const val RECEIVE_SLICE_MS = 50
        private const val VIDEO_BUFFER = 4096
        private const val MAX_PENDING_LOG = 200
        private val OPENS_LOG = setOf("land_all", "land", "external")
    }
}
