package com.flightrisk.mission.drone.tello

import com.flightrisk.mission.diag.Diag
import com.flightrisk.mission.diag.DiagEvent
import com.flightrisk.mission.machine.DroneCommand
import com.flightrisk.mission.machine.DroneKind
import com.flightrisk.mission.machine.DroneRoute
import com.flightrisk.mission.machine.Event
import com.flightrisk.mission.machine.Field
import com.flightrisk.mission.machine.Outcome
import com.flightrisk.mission.machine.ResultCommand
import com.flightrisk.mission.machine.TelemetryUpdate
import com.flightrisk.mission.net.DroneNetwork
import com.flightrisk.mission.net.NoOpDroneNetwork
import com.flightrisk.mission.params.PhoneParams
import com.flightrisk.mission.video.NalAssembler
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import java.io.IOException
import java.net.DatagramPacket
import java.net.DatagramSocket
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.SocketTimeoutException
import java.util.concurrent.atomic.AtomicInteger

/**
 * Where the Tello is. [host] is a parameter so the E2E fake and the tests run on 127.0.0.1 or 10.0.2.2.
 * A local port of 0 takes any free port, which the tests use.
 */
data class TelloConfig(
    val host: String,
    val commandPort: Int = PhoneParams.TELLO_COMMAND_PORT,
    /** The local port the state stream arrives on. */
    val statePort: Int = PhoneParams.TELLO_STATE_PORT,
    /** The local port the raw H.264 stream arrives on. */
    val videoPort: Int = PhoneParams.TELLO_VIDEO_PORT,
)

/** One Tello move of the room plan. [direction] is `forward`, `back`, `left`, `right`, `up` or `down`. */
data class TelloMove(val direction: String, val distanceCm: Int)

/**
 * The route the Tello adapter flies: the moves in order and the plan-frame point the drone takes off from
 * (the origin of its own frame by default). [homeXCm] and [homeYCm] are where the way back ends.
 */
data class TelloMoves(
    val moves: List<TelloMove>,
    val homeXCm: Int = 0,
    val homeYCm: Int = 0,
    /** The ceiling the slot move may not climb past (`envelope.ceiling_cm` of the plan). */
    val ceilingCm: Int = TelloParams.defaultCeilingCm(),
) : DroneRoute

/**
 * The Tello adapter (spec section 5.2): the SDK text protocol over UDP, the guards of [TelloGuards], the state
 * stream, the keepalive and the link watch. It reports the reducer's events through [emit], which may be called
 * from any thread. It runs one flight operation at a time plus a land, which pre-empts it.
 *
 * Every socket is opened through [network]. Every command and reply is logged through the diagnostics facade at
 * debug level, by command and reply name only: arguments (distances) and coordinates never reach a message.
 */
class TelloAdapter(
    val id: String,
    private val config: TelloConfig,
    private val scope: CoroutineScope,
    private val emit: (Event) -> Unit,
    private val params: TelloParams = TelloParams.fromRegistry(),
    private val network: DroneNetwork = NoOpDroneNetwork,
    private val nowMs: () -> Long = { System.nanoTime() / 1_000_000 },
    private val tickMs: Long = 100,
    private val settlePollMs: Long = 20,
) {
    private val commandMutex = Mutex()
    private val landMutex = Mutex()
    private val txSeq = AtomicInteger(0)
    private val lock = Any()

    private var commandSocket: DatagramSocket? = null
    private var stateSocket: DatagramSocket? = null
    private var videoSocket: DatagramSocket? = null
    private var hostAddress: InetAddress? = null
    private var stateJob: Job? = null
    private var tickJob: Job? = null
    private var videoJob: Job? = null
    private var opJob: Job? = null
    private var laneJob: Job? = null

    @Volatile private var connected = false
    @Volatile private var lastSentAtMs = 0L
    @Volatile private var lastPacketAtMs = 0L
    @Volatile private var linkUp = false
    @Volatile private var lastTelemetryAtMs = 0L

    // Flight bookkeeping.
    @Volatile private var flying = false
    @Volatile private var landedOk = false
    @Volatile private var paused = false
    @Volatile private var stopMoves = false
    @Volatile private var flightRefusals = 0
    @Volatile private var route = TelloMoves(emptyList())
    @Volatile private var nextMove = 0
    @Volatile private var xCm = 0
    @Volatile private var yCm = 0

    private val readings = ArrayDeque<StateReading>()
    private var heightCm: Int? = null
    private var batteryPct: Int? = null
    @Volatile private var tempHighC: Int? = null
    private var lastSentTelemetry: List<Any?>? = null

    /** The board temperature (`temph` of the state packet, degrees C), or null until the drone has reported one. */
    val boardTempHighC: Int? get() = tempHighC

    /** The local port the state stream listens on once connected (differs from the config only for port 0). */
    val localStatePort: Int get() = stateSocket?.localPort ?: -1

    /** The local port the video stream listens on once [startVideo] ran. */
    val localVideoPort: Int get() = videoSocket?.localPort ?: -1

    /** The raw video NAL assembler's drop counter, for tests and the diagnostics screen. */
    @Volatile var videoOverflowResets: Int = 0
        private set

    // ---------------------------------------------------------------------------------------------
    // Connection

    /** Opens the sockets, enters SDK mode and starts the state reader, the keepalive and the link watch. */
    suspend fun connect(): Boolean = withContext(Dispatchers.IO) {
        if (connected) return@withContext true
        try {
            hostAddress = InetAddress.getByName(config.host)
            val command = network.openDatagramSocket()
            command.bind(InetSocketAddress(0))
            val state = network.openDatagramSocket()
            state.reuseAddress = true
            state.bind(InetSocketAddress(config.statePort))
            commandSocket = command
            stateSocket = state
        } catch (e: IOException) {
            Diag.e(e) { mapOf("drone" to id, "what" to "connect") }
            closeSockets()
            return@withContext false
        }
        stateJob = scope.launch(Dispatchers.IO) { stateLoop(stateSocket!!) }
        val reply = commandMutex.withLock { exchange("command", params.commandReplyTimeoutMs) }
        if (!TelloGuards.isOk(reply)) {
            stateJob?.cancel()
            closeSockets()
            return@withContext false
        }
        connected = true
        lastPacketAtMs = nowMs()
        tickJob = scope.launch(Dispatchers.IO) { tickLoop() }
        true
    }

    /** Turns the video stream on (`streamon`). */
    suspend fun startStream(): Boolean = TelloGuards.isOk(commandMutex.withLock { exchange("streamon", params.commandReplyTimeoutMs) })

    /**
     * Receives the raw H.264 stream and hands each complete NAL unit to [onNal]. The sender must be the Tello's
     * host; anything else is ignored. Decoding stays in the app.
     */
    fun startVideo(onNal: (ByteArray) -> Unit) {
        val socket = network.openDatagramSocket()
        socket.reuseAddress = true
        socket.bind(InetSocketAddress(config.videoPort))
        videoSocket = socket
        videoJob = scope.launch(Dispatchers.IO) {
            val assembler = NalAssembler()
            val buffer = ByteArray(VIDEO_BUFFER)
            val packet = DatagramPacket(buffer, buffer.size)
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
                if (packet.address != hostAddress) continue
                assembler.push(packet.data, packet.offset, packet.length).forEach(onNal)
                videoOverflowResets = assembler.overflowResets
            }
        }
    }

    /** Stops every loop and closes every socket. */
    fun close() {
        connected = false
        listOf(stateJob, tickJob, videoJob, opJob, laneJob).forEach { it?.cancel() }
        closeSockets()
    }

    private fun closeSockets() {
        listOf(commandSocket, stateSocket, videoSocket).forEach { runCatching { it?.close() } }
        commandSocket = null
        stateSocket = null
        videoSocket = null
    }

    /** Sends `emergency` at once, without waiting for the command channel. Only for a flyaway or entanglement. */
    fun emergency(): Boolean = sendRaw("emergency")

    // ---------------------------------------------------------------------------------------------
    // Commands from the reducer

    /** Starts [command] and returns its job. Results arrive as events. */
    fun submit(command: DroneCommand): Job {
        require(command.id == id) { "Command for another drone" }
        return when (command) {
            is DroneCommand.Land -> launchLand()
            is DroneCommand.Lanes -> scope.launch(Dispatchers.IO) { storeLanes(command.route) }
            is DroneCommand.Takeoff -> launchOp(ResultCommand.TAKEOFF) { takeoff(command.slotCm) }
            is DroneCommand.StartLanes -> launchLanes()
            is DroneCommand.Hold -> scope.launch { hold() }
            is DroneCommand.Resume -> scope.launch { resume() }
            is DroneCommand.ReturnHome -> launchReturn()
            is DroneCommand.RunPreflight, is DroneCommand.Upload -> scope.launch {
                Diag.d(DiagEvent.REFUSAL) { mapOf("drone" to id, "cmd" to "unsupported", "reason" to "not_tello") }
            }
        }
    }

    private fun result(cmd: ResultCommand, outcome: Outcome) = emit(Event.CommandResult(id, cmd, outcome))

    private fun storeLanes(raw: DroneRoute?) {
        val moves = raw as? TelloMoves
        if (moves == null || moves.moves.any { !validMove(it) }) {
            Diag.e(DiagEvent.REFUSAL) { mapOf("drone" to id, "cmd" to "lanes", "reason" to "bad_route") }
            result(ResultCommand.LANES, Outcome.REFUSED)
            return
        }
        route = moves
        nextMove = 0
        xCm = moves.homeXCm
        yCm = moves.homeYCm
        result(ResultCommand.LANES, Outcome.OK)
    }

    private fun validMove(move: TelloMove) =
        move.direction in DIRECTIONS && move.distanceCm in params.moveMinCm..params.moveMaxCm

    private fun hold() {
        paused = true
        result(ResultCommand.HOLD, Outcome.OK)
    }

    private fun resume() {
        paused = false
        result(ResultCommand.RESUME, Outcome.OK)
    }

    private fun launchOp(cmd: ResultCommand, block: suspend () -> Outcome): Job = synchronized(lock) {
        val job = scope.launch(Dispatchers.IO) {
            val outcome = try {
                block()
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                Diag.e(e) { mapOf("drone" to id, "what" to cmd.wire) }
                Outcome.REFUSED
            }
            result(cmd, outcome)
        }
        opJob = job
        job
    }

    private fun launchLanes(): Job = synchronized(lock) {
        stopMoves = false
        val job = scope.launch(Dispatchers.IO) {
            val outcome = flyLanes() ?: return@launch
            result(ResultCommand.START_LANES, outcome)
        }
        laneJob = job
        job
    }

    private fun launchReturn(): Job = synchronized(lock) {
        stopMoves = true
        val pending = laneJob
        val job = scope.launch(Dispatchers.IO) {
            // The move in the air finishes, so the dead-reckoned position stays right.
            pending?.join()
            result(ResultCommand.RETURN_HOME, returnHome())
        }
        opJob = job
        job
    }

    private fun launchLand(): Job = synchronized(lock) {
        val running = listOf(opJob, laneJob)
        val job = scope.launch(Dispatchers.IO) {
            running.forEach { it?.cancelAndJoin() }
            result(ResultCommand.LAND, land())
        }
        job
    }

    // ---------------------------------------------------------------------------------------------
    // Operations

    private suspend fun takeoff(slotCm: Int): Outcome {
        flightRefusals = 0
        landedOk = false
        val sentAt = nowMs()
        val reply = commandMutex.withLock { exchange("takeoff", params.takeoffReplyTimeoutMs) }
        val replyAt = nowMs()
        when (val decision = TelloGuards.takeoffReply(reply, replyAt - sentAt, params.takeoffLateMs)) {
            is TakeoffReplyDecision.Land -> {
                if (TelloGuards.isOk(reply)) flying = true
                return guardLand(decision.reason, "takeoff")
            }
            TakeoffReplyDecision.Settle -> flying = true
        }
        var since = replyAt
        var retriesDone = 0
        while (true) {
            val settled = awaitSettled(since) ?: return guardLand("unsettled", "takeoff")
            val move = TelloGuards.slotMove(
                h = settled.h,
                tof = settled.tof,
                slotCm = slotCm,
                ceilingCm = route.ceilingCm,
                minMoveCm = params.moveMinCm,
                maxMoveCm = params.moveMaxCm,
                clearanceCm = params.descentClearanceCm,
                tofOutOfRangeCm = params.tofOutOfRangeCm,
            )
            when (move) {
                SlotDecision.None -> return Outcome.OK
                is SlotDecision.Land -> return guardLand(move.reason, "slot")
                is SlotDecision.Move -> {
                    val moveReply = commandMutex.withLock { exchange("${move.direction} ${move.distanceCm}", params.commandReplyTimeoutMs) }
                    if (TelloGuards.isOk(moveReply)) return Outcome.OK
                    if (moveReply == null) return guardLand("no_reply", "slot", Outcome.TIMEOUT)
                    val verdict = TelloGuards.refusal(
                        reply = moveReply,
                        step = RefusalStep.SLOT,
                        retriesDone = retriesDone,
                        flightRefusalsBefore = flightRefusals,
                        refusalRetries = params.refusalRetries,
                        refusalsPerFlight = params.refusalsPerFlight,
                        refusalHoldMs = params.refusalHoldMs,
                    )
                    flightRefusals = verdict.flightRefusals
                    when (verdict) {
                        is RefusalDecision.Land -> return guardLand(verdict.reason, "slot")
                        is RefusalDecision.Retry -> {
                            Diag.d(DiagEvent.RETRY) {
                                mapOf("what" to "slot_move", "attempt" to retriesDone + 1, "delay_ms" to verdict.holdMs, "reason" to "transient_refusal")
                            }
                            delay(verdict.holdMs)
                            retriesDone++
                            since = nowMs()
                        }
                    }
                }
            }
        }
    }

    private suspend fun awaitSettled(since: Long): SettleDecision.Settled? {
        val settle = params.settle
        while (true) {
            currentCoroutineContext().ensureActive()
            val snapshot = synchronized(readings) { readings.toList() }
            when (val d = TelloGuards.settle(settle, since, nowMs(), snapshot)) {
                is SettleDecision.Settled -> return d
                is SettleDecision.Land -> return null
                is SettleDecision.Wait -> delay(settlePollMs)
            }
        }
    }

    /** Flies the stored moves from the next one on. Null when [stopMoves] ended it early. */
    private suspend fun flyLanes(): Outcome? {
        while (nextMove < route.moves.size) {
            while (paused && !stopMoves) delay(settlePollMs)
            if (stopMoves) return null
            val move = route.moves[nextMove]
            val reply = commandMutex.withLock { exchange("${move.direction} ${move.distanceCm}", params.commandReplyTimeoutMs) }
            if (TelloGuards.isOk(reply)) {
                applyMove(move.direction, move.distanceCm)
                nextMove++
                continue
            }
            if (reply == null) return Outcome.TIMEOUT
            val verdict = TelloGuards.refusal(
                reply = reply,
                step = RefusalStep.LANE,
                retriesDone = 0,
                flightRefusalsBefore = flightRefusals,
                refusalRetries = params.refusalRetries,
                refusalsPerFlight = params.refusalsPerFlight,
                refusalHoldMs = params.refusalHoldMs,
            )
            flightRefusals = verdict.flightRefusals
            return guardLand((verdict as RefusalDecision.Land).reason, "lane")
        }
        return Outcome.OK
    }

    private suspend fun returnHome(): Outcome {
        val steps = TelloGuards.returnMoves(
            xCm, yCm, route.homeXCm, route.homeYCm, params.moveMinCm, params.moveMaxCm,
        )
        for (step in steps) {
            when (step) {
                ReturnStep.Land -> return land()
                is ReturnStep.Move -> {
                    val reply = commandMutex.withLock { exchange("${step.direction} ${step.distanceCm}", params.commandReplyTimeoutMs) }
                    if (TelloGuards.isOk(reply)) {
                        applyMove(step.direction, step.distanceCm)
                        continue
                    }
                    if (reply == null) return guardLand("no_reply", "return", Outcome.TIMEOUT)
                    val verdict = TelloGuards.refusal(
                        reply, RefusalStep.RETURN, 0, flightRefusals,
                        params.refusalRetries, params.refusalsPerFlight, params.refusalHoldMs,
                    )
                    flightRefusals = verdict.flightRefusals
                    return guardLand((verdict as RefusalDecision.Land).reason, "return")
                }
            }
        }
        return land()
    }

    /** A guard decided to land: log it, land, and end the operation as [outcome]. */
    private suspend fun guardLand(reason: String, cmd: String, outcome: Outcome = Outcome.REFUSED): Outcome {
        Diag.e(DiagEvent.REFUSAL) { mapOf("drone" to id, "cmd" to cmd, "reason" to reason) }
        land()
        return outcome
    }

    /** `land` up to [TelloParams.landAttempts] times until `ok`. A land that already succeeded is not sent again. */
    private suspend fun land(): Outcome = landMutex.withLock {
        if (landedOk) return@withLock Outcome.OK
        var last: String? = null
        repeat(params.landAttempts) {
            last = commandMutex.withLock { exchange("land", params.commandReplyTimeoutMs) }
            if (TelloGuards.isOk(last)) {
                landedOk = true
                flying = false
                return@withLock Outcome.OK
            }
        }
        if (last == null) Outcome.TIMEOUT else Outcome.REFUSED
    }

    private fun applyMove(direction: String, distanceCm: Int) {
        when (direction) {
            "right" -> xCm += distanceCm
            "left" -> xCm -= distanceCm
            "forward" -> yCm += distanceCm
            "back" -> yCm -= distanceCm
        }
    }

    // ---------------------------------------------------------------------------------------------
    // Wire

    /**
     * Sends [command] and waits for `ok` or `error ...`. The caller holds [commandMutex]. Late answers to read
     * commands and "unknown command" replies are skipped. Returns null when nothing answered in time.
     */
    private suspend fun exchange(command: String, timeoutMs: Long): String? {
        val socket = commandSocket ?: return null
        val address = hostAddress ?: return null
        val verb = command.substringBefore(' ')
        val seq = txSeq.incrementAndGet()
        val sentAt = nowMs()
        Diag.d(DiagEvent.DRONE_TX) { mapOf("drone" to id, "proto" to PROTO, "cmd" to verb, "seq" to seq) }
        try {
            val data = command.toByteArray(Charsets.UTF_8)
            socket.send(DatagramPacket(data, data.size, address, config.commandPort))
        } catch (e: IOException) {
            Diag.e(e) { mapOf("drone" to id, "what" to "send") }
            return null
        }
        lastSentAtMs = sentAt
        val buffer = ByteArray(REPLY_BUFFER)
        val packet = DatagramPacket(buffer, buffer.size)
        while (true) {
            currentCoroutineContext().ensureActive()
            val remaining = timeoutMs - (nowMs() - sentAt)
            if (remaining <= 0) break
            try {
                packet.length = buffer.size
                socket.soTimeout = minOf(remaining, RECEIVE_SLICE_MS.toLong()).toInt().coerceAtLeast(1)
                socket.receive(packet)
            } catch (_: SocketTimeoutException) {
                continue
            } catch (_: IOException) {
                break
            }
            if (packet.address != address) continue
            noteTraffic()
            val reply = String(packet.data, 0, packet.length, Charsets.UTF_8)
            if (TelloGuards.isStrayReply(reply)) {
                logRx("stray", seq, sentAt, "stray")
                continue
            }
            val ok = TelloGuards.isOk(reply)
            logRx(reply.trim().lowercase().substringBefore(' ').take(MAX_NAME), seq, sentAt, if (ok) "ok" else "error")
            return reply.trim()
        }
        logRx("none", seq, sentAt, "timeout")
        return null
    }

    private fun logRx(name: String, seq: Int, sentAt: Long, result: String) {
        Diag.d(DiagEvent.DRONE_RX) {
            mapOf(
                "drone" to id, "proto" to PROTO, "msg" to name, "seq" to seq,
                "latency_ms" to (nowMs() - sentAt), "result" to result,
            )
        }
    }

    /** Sends a command that gets no reply (`rc`, `emergency`), without taking the command channel. */
    private fun sendRaw(command: String): Boolean {
        val socket = commandSocket ?: return false
        val address = hostAddress ?: return false
        val seq = txSeq.incrementAndGet()
        Diag.d(DiagEvent.DRONE_TX) { mapOf("drone" to id, "proto" to PROTO, "cmd" to command.substringBefore(' '), "seq" to seq) }
        return try {
            val data = command.toByteArray(Charsets.UTF_8)
            socket.send(DatagramPacket(data, data.size, address, config.commandPort))
            lastSentAtMs = nowMs()
            true
        } catch (e: IOException) {
            Diag.e(e) { mapOf("drone" to id, "what" to "send") }
            false
        }
    }

    private suspend fun stateLoop(socket: DatagramSocket) {
        val buffer = ByteArray(REPLY_BUFFER)
        val packet = DatagramPacket(buffer, buffer.size)
        while (currentCoroutineContext().isActive) {
            try {
                packet.length = buffer.size
                socket.soTimeout = RECEIVE_SLICE_MS
                socket.receive(packet)
            } catch (_: SocketTimeoutException) {
                continue
            } catch (_: IOException) {
                break
            }
            if (packet.address != hostAddress) continue
            val now = nowMs()
            noteTraffic()
            onState(String(packet.data, 0, packet.length, Charsets.UTF_8), now)
        }
    }

    private fun onState(text: String, now: Long) {
        val fields = text.trim().split(';').mapNotNull {
            val i = it.indexOf(':')
            if (i <= 0) null else it.substring(0, i) to it.substring(i + 1)
        }.toMap()
        val h = fields["h"]?.toIntOrNull()
        val tof = fields["tof"]?.toIntOrNull()
        val bat = fields["bat"]?.toIntOrNull()
        if (h != null) {
            synchronized(readings) {
                readings.addLast(StateReading(now, h, tof))
                while (readings.size > MAX_READINGS) readings.removeFirst()
            }
            heightCm = h
        }
        if (bat != null) batteryPct = bat
        fields["temph"]?.toIntOrNull()?.let { tempHighC = it }
        telemetry(now, force = false)
    }

    /** A packet from the Tello arrived: the link is up, and the loss timer restarts. */
    private fun noteTraffic() {
        lastPacketAtMs = nowMs()
        if (!linkUp) {
            linkUp = true
            emit(Event.LinkUp(id, DroneKind.TELLO))
        }
    }

    private fun telemetry(now: Long, force: Boolean) {
        val snapshot = listOf(flying, heightCm, batteryPct, xCm, yCm, nextMove)
        val changed = snapshot != lastSentTelemetry
        if (!force && !changed) return
        lastSentTelemetry = snapshot
        lastTelemetryAtMs = now
        emit(
            Event.Telemetry(
                id,
                TelemetryUpdate(
                    airborne = Field.Set(flying),
                    xCm = Field.Set(xCm),
                    yCm = Field.Set(yCm),
                    altCm = heightCm?.let { Field.Set(it) } ?: Field.Keep,
                    batteryPct = batteryPct?.let { Field.Set(it) } ?: Field.Keep,
                    batteryAtMs = if (batteryPct != null) Field.Set(now) else Field.Keep,
                    missionItem = Field.Set(nextMove),
                ),
            ),
        )
    }

    private suspend fun tickLoop() {
        while (currentCoroutineContext().isActive) {
            delay(tickMs)
            val now = nowMs()
            if (linkUp && now - lastPacketAtMs > params.linkLossMs) {
                linkUp = false
                Diag.d(DiagEvent.LINK_LOST) { mapOf("drone" to id) }
                emit(Event.LinkDown(id))
            }
            if (linkUp && now - lastTelemetryAtMs >= TELEMETRY_REPEAT_MS) telemetry(now, force = true)
            if (TelloGuards.keepaliveDue(now, lastSentAtMs, params.keepaliveIntervalMs, commandMutex.isLocked)) {
                sendRaw("rc 0 0 0 0")
            }
        }
    }

    private companion object {
        const val PROTO = "tello"
        const val RECEIVE_SLICE_MS = 50
        const val REPLY_BUFFER = 1024
        const val VIDEO_BUFFER = 2048
        const val MAX_READINGS = 100
        const val MAX_NAME = 24
        const val TELEMETRY_REPEAT_MS = 1_000L
        val DIRECTIONS = setOf("forward", "back", "left", "right", "up", "down")
    }
}
