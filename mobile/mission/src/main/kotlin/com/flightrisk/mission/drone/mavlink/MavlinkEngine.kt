package com.flightrisk.mission.drone.mavlink

import com.divpundir.mavlink.api.MavMessage
import com.divpundir.mavlink.definitions.common.BatteryStatus
import com.divpundir.mavlink.definitions.common.CommandAck
import com.divpundir.mavlink.definitions.common.ExtendedSysState
import com.divpundir.mavlink.definitions.common.GpsRawInt
import com.divpundir.mavlink.definitions.common.HomePosition as MavHomePosition
import com.divpundir.mavlink.definitions.common.MissionAck
import com.divpundir.mavlink.definitions.common.MissionCurrent
import com.divpundir.mavlink.definitions.common.MissionItemInt
import com.divpundir.mavlink.definitions.common.MissionRequest
import com.divpundir.mavlink.definitions.common.MissionRequestInt
import com.divpundir.mavlink.definitions.common.ParamError
import com.divpundir.mavlink.definitions.common.ParamValue
import com.divpundir.mavlink.definitions.common.Statustext
import com.divpundir.mavlink.definitions.common.SysStatus
import com.divpundir.mavlink.definitions.minimal.Heartbeat
import com.divpundir.mavlink.definitions.standard.AutopilotVersion
import com.divpundir.mavlink.definitions.standard.GlobalPositionInt
import com.flightrisk.mission.diag.Diag
import com.flightrisk.mission.diag.DiagEvent

/** A running operation of the engine. [result] is set once, at [doneAtMs] on the engine clock. */
class MavOp<T> internal constructor() {
    @Volatile
    var result: MavOutcome<T>? = null
        private set

    @Volatile
    var doneAtMs: Long = -1
        private set

    private var callback: ((MavOutcome<T>) -> Unit)? = null

    val isDone: Boolean get() = result != null

    /** Runs [block] with the result: now when the operation is done, otherwise once, when it completes. */
    @Synchronized
    fun onComplete(block: (MavOutcome<T>) -> Unit) {
        val done = result
        if (done != null) block(done) else callback = block
    }

    internal fun complete(outcome: MavOutcome<T>, now: Long) {
        val cb: ((MavOutcome<T>) -> Unit)?
        synchronized(this) {
            if (result != null) return
            result = outcome
            doneAtMs = now
            cb = callback
            callback = null
        }
        cb?.invoke(outcome)
    }
}

/**
 * The MAVLink client with no I/O and no clock (spec section 5.3). The caller feeds it received frames with
 * [onFrame] and the time with [advance], and it hands every frame it wants sent to `transmit`. All times are
 * milliseconds on one monotonic clock chosen by the caller. It is not thread safe: the caller serializes calls.
 *
 * Commands share one lane with one command outstanding. A command is sent up to `tries` times, `retryMs`
 * apart, with the confirmation raised each time, and ends on its COMMAND_ACK. Commands that change the mode
 * rank above the rest: a higher-ranked command cancels every lower-ranked one, queued or outstanding, and a
 * lower-ranked command is refused while a higher-ranked one is pending. So a Land or Return always wins over a
 * start sequence still waiting for its arm, and a Hold is never undone by a later step of that sequence.
 * Ranks: land 3, return 2, hold 1, everything else 0.
 */
class MavlinkEngine(
    private val droneId: String,
    /** True when the transport only learns the vehicle's address from its first packet (listen mode). */
    private val listenMode: Boolean,
    private val transmit: (ByteArray) -> Unit,
    private val config: MavConfig = MavConfig(),
    private val linkListener: ((Boolean) -> Unit)? = null,
) {
    private class Vehicle(val sysid: Int, val compid: Int, val autopilot: Autopilot, val mavType: Int)

    private sealed interface CmdResult {
        data object Acked : CmdResult

        class Message(val message: MavMessage<*>) : CmdResult

        class Refused(val mavResult: Int) : CmdResult

        data object Timeout : CmdResult

        data object Superseded : CmdResult
    }

    private class CmdReq(
        val label: String,
        val rank: Int,
        val command: Int,
        val params: FloatArray,
        val awaitMsgid: Int?,
        /** The mode role the phone has commanded once this command is accepted, for commands that change the mode. */
        val setsRole: ModeRole?,
        val onDone: (CmdResult) -> Unit,
    )

    private class Inflight(val req: CmdReq, var tries: Int, var sentAt: Long, var lastSeq: Int, val firstSentAt: Long) {
        var acked = false
    }

    private class ParamJob(val names: List<String>, val op: MavOp<ParamReading>) {
        var index = 0
        var tries = 0
        var sentAt = 0L
        var lastSeq = 0
        var firstSentAt = 0L
    }

    private class UploadJob(val op: MavOp<Unit>, val items: List<MissionItemInt>) {
        var tries = 0
        var sentAt = 0L
        var active = false
        var maxSent = -1
        var lastActivityAt = 0L
        var lastSeq = 0
        var firstSentAt = 0L
    }

    private class HeartbeatState(val autopilot: Autopilot, val mavType: Int, val baseMode: Int, val customMode: Long)

    private var now = 0L
    private var outSeq = 0

    // Connection.
    private var vehicle: Vehicle? = null
    private var connectOp: MavOp<ConnectInfo>? = null
    private var connectDeadline: Long? = null
    private var heartbeating = false
    private var heardAnyone = false
    private var nextHeartbeatAt = 0L
    private var vehicleRefused = false

    // Link.
    private var controlLink = false
    private var lastPacketAt = 0L
    private var reportedLinkUp = false

    // Command lane.
    private val queue = ArrayDeque<CmdReq>()
    private var inflight: Inflight? = null
    private val paramJobs = ArrayList<ParamJob>()
    private var upload: UploadJob? = null

    // Mode reporting.
    private var lastHeartbeat: HeartbeatState? = null
    private var commandedRole: ModeRole? = null
    private var pendingModeCommands = 0
    private var frozenCommanded: Boolean? = null
    private var provisionalCommanded = false
    private var missionCurrentSeq: Int? = null
    private var missionTotal: Int? = null

    // Telemetry.
    private var armed: Boolean? = null
    private var latE7: Int? = null
    private var lonE7: Int? = null
    private var relAltMm: Int? = null
    private var headingCdeg: Int? = null
    private var positionAtMs: Long? = null
    private var batteryPct: Int? = null
    private var batteryAtMs: Long? = null
    private var voltageMv: Int? = null
    private var gpsFix: Int? = null
    private var satellites: Int? = null
    private var gpsAtMs: Long? = null
    private var landed: String? = null
    private var landedAtMs: Long? = null
    private var home: HomePosition? = null
    private val texts = ArrayDeque<StatusText>()

    /** The status texts received so far (the newest `statusTextCap`). */
    val statusTexts: List<StatusText> get() = texts.toList()

    // ---- connection ----

    /**
     * Starts connecting: in host mode the first heartbeat goes out now; in listen mode nothing goes out until
     * the first packet of the vehicle arrives. Ends when an autopilot heartbeat identifies the vehicle, or is
     * refused for an autopilot that is not ArduPilot or PX4 or a vehicle that is not a multirotor.
     */
    fun connect(now: Long, timeoutMs: Long? = null): MavOp<ConnectInfo> {
        this.now = now
        connectOp?.let { return it }
        val op = MavOp<ConnectInfo>()
        connectOp = op
        connectDeadline = timeoutMs?.let { now + it }
        maybeStartHeartbeats()
        return op
    }

    private fun maybeStartHeartbeats() {
        if (heartbeating || vehicleRefused || connectOp == null) return
        if (listenMode && !heardAnyone) return
        heartbeating = true
        sendHeartbeat()
        nextHeartbeatAt = now + config.heartbeatMs
    }

    private fun sendHeartbeat() {
        send(MavMessages.heartbeat())
    }

    /** Stops the heartbeats; the vehicle's GCS failsafe takes over once they stop. */
    fun stopHeartbeats() {
        heartbeating = false
    }

    // ---- inbound ----

    /** Decodes [bytes], one datagram, and handles each frame. For tests that script a vehicle with raw bytes. */
    fun onDatagram(bytes: ByteArray, now: Long) {
        for (frame in datagramParser.feed(bytes)) onFrame(frame, now)
    }

    private val datagramParser = MavCodec.Parser(streaming = false)

    fun onFrame(frame: MavFrameIn, now: Long) {
        this.now = now
        if (!heardAnyone) {
            heardAnyone = true
            maybeStartHeartbeats()
        }
        val v = vehicle
        if (v == null) {
            if (frame.msgid == MavIds.MSG_HEARTBEAT) identify(frame)
            return
        }
        if (frame.sysid != v.sysid || frame.compid != v.compid) return
        controlLink = true
        lastPacketAt = now
        when (val m = frame.message) {
            is Heartbeat -> onHeartbeat(v, m)
            is CommandAck -> onAck(m)
            is ParamValue -> onParamValue(v, m)
            is ParamError -> onParamError(m)
            is MissionRequest -> onMissionRequest(m.seq.toInt(), m.missionType.value.toInt(), m.targetSystem.toInt(), "MISSION_REQUEST")
            is MissionRequestInt -> onMissionRequest(m.seq.toInt(), m.missionType.value.toInt(), m.targetSystem.toInt(), "MISSION_REQUEST_INT")
            is MissionAck -> onMissionAck(m)
            is MissionCurrent -> onMissionCurrent(m)
            is GlobalPositionInt -> onPosition(m)
            is SysStatus -> onSysStatus(m)
            is BatteryStatus -> onBattery(m)
            is GpsRawInt -> onGps(m)
            is ExtendedSysState -> onExtendedState(m)
            is MavHomePosition -> onHome(m)
            is AutopilotVersion -> Unit
            is Statustext -> onStatusText(m)
            else -> Unit
        }
        awaitedMessage(frame)
        checkLink()
    }

    private fun identify(frame: MavFrameIn) {
        val op = connectOp ?: return
        if (vehicleRefused) return
        val hb = frame.message as? Heartbeat ?: return
        val autopilotId = hb.autopilot.value.toInt()
        val type = hb.type.value.toInt()
        // Heartbeats of ground stations, gimbals, companion computers and other non-autopilot components
        // name the invalid autopilot (8); they are not the vehicle.
        if (autopilotId == AUTOPILOT_INVALID || type == TYPE_GCS || frame.sysid == GCS_SYSID) return
        val autopilot = Autopilot.fromId(autopilotId)
        if (autopilot == null) {
            refuseVehicle(op, "unsupported_autopilot", autopilotId, type)
            return
        }
        if (type !in MULTIROTOR_TYPES) {
            refuseVehicle(op, "unsupported_vehicle_type", autopilotId, type)
            return
        }
        val v = Vehicle(frame.sysid, frame.compid, autopilot, type)
        vehicle = v
        controlLink = true
        lastPacketAt = now
        val state = heartbeatState(v, hb)
        lastHeartbeat = state
        armed = (state.baseMode and BASE_MODE_ARMED) != 0
        // At connect the current mode counts as commanded.
        commandedRole = MavModes.lookup(autopilot, state.customMode).role
        connectDeadline = null
        op.complete(MavOutcome.Ok(ConnectInfo(v.sysid, v.compid, autopilot, type)), now)
        checkLink()
    }

    private fun refuseVehicle(op: MavOp<ConnectInfo>, reason: String, autopilot: Int, type: Int) {
        vehicleRefused = true
        heartbeating = false
        connectDeadline = null
        op.complete(MavOutcome.Refused(reason, mapOf("autopilot" to autopilot, "mav_type" to type)), now)
    }

    private fun heartbeatState(v: Vehicle, hb: Heartbeat) = HeartbeatState(
        autopilot = v.autopilot,
        mavType = hb.type.value.toInt(),
        baseMode = hb.baseMode.value.toInt(),
        customMode = hb.customMode.toLong() and 0xFFFFFFFFL,
    )

    private fun onHeartbeat(v: Vehicle, hb: Heartbeat) {
        val state = heartbeatState(v, hb)
        lastHeartbeat = state
        armed = (state.baseMode and BASE_MODE_ARMED) != 0
        // The next heartbeat after an accepted mode command judges the mode again.
        if (pendingModeCommands == 0) provisionalCommanded = false
    }

    // ---- commands ----

    private fun needVehicle(): Vehicle? = vehicle

    private fun <T> notConnected(op: MavOp<T>): MavOp<T> {
        op.complete(MavOutcome.Refused("not_connected"), now)
        return op
    }

    private fun submit(req: CmdReq) {
        val v = vehicle
        if (v == null) {
            req.onDone(CmdResult.Refused(MAV_RESULT_NOT_CONNECTED))
            return
        }
        val cancelled = ArrayList<CmdReq>()
        val inFlight = inflight
        val pendingHigher = queue.any { it.rank > req.rank } || (inFlight != null && inFlight.req.rank > req.rank)
        if (pendingHigher) {
            req.onDone(CmdResult.Superseded)
            return
        }
        if (req.rank > 0) {
            val queued = queue.iterator()
            while (queued.hasNext()) {
                val q = queued.next()
                if (q.rank < req.rank) {
                    queued.remove()
                    cancelled.add(q)
                }
            }
            if (inFlight != null && inFlight.req.rank < req.rank) {
                abandonInflight()
                cancelled.add(inFlight.req)
            }
        }
        queue.addLast(req)
        for (c in cancelled) c.onDone(CmdResult.Superseded)
        pump()
    }

    private fun abandonInflight() {
        val f = inflight ?: return
        inflight = null
        if (f.req.setsRole != null) endModeCommand()
    }

    private fun pump() {
        while (inflight == null && queue.isNotEmpty()) {
            val req = queue.removeFirst()
            if (req.setsRole != null) beginModeCommand()
            val f = Inflight(req, 1, now, 0, now)
            inflight = f
            sendCommand(f)
        }
    }

    private fun sendCommand(f: Inflight) {
        val v = vehicle ?: return
        val p = f.req.params
        val seq = send(
            MavMessages.commandLong(v.sysid, v.compid, f.req.command, f.tries - 1, p[0], p[1], p[2], p[3], p[4], p[5], p[6]),
        )
        f.lastSeq = seq
        f.sentAt = now
        logTx("COMMAND_LONG:${MavIds.commandName(f.req.command)}", seq)
    }

    private fun finishInflight(result: CmdResult) {
        val f = inflight ?: return
        inflight = null
        val role = f.req.setsRole
        if (role != null) {
            endModeCommand()
            if (result is CmdResult.Acked || result is CmdResult.Message) {
                commandedRole = role
                provisionalCommanded = true
            }
        }
        f.req.onDone(result)
        pump()
    }

    private fun beginModeCommand() {
        if (pendingModeCommands == 0) frozenCommanded = judgeCommanded()
        pendingModeCommands++
    }

    private fun endModeCommand() {
        if (pendingModeCommands > 0) pendingModeCommands--
        if (pendingModeCommands == 0) frozenCommanded = null
    }

    private fun onAck(ack: CommandAck) {
        val f = inflight ?: return
        val command = ack.command.value.toInt()
        if (command != f.req.command) return
        // An ACK counts when it is addressed to the phone, or to system 0 (the extension fields are absent).
        val ts = ack.targetSystem.toInt()
        val tc = ack.targetComponent.toInt()
        val toUs = ts == 0 || (ts == GCS_SYSID && (tc == 0 || tc == GCS_COMPID))
        if (!toUs) return
        val result = ack.result.value.toInt()
        logRx("COMMAND_ACK:${MavIds.commandName(command)}", f.lastSeq, f.firstSentAt, resultName(result))
        when (result) {
            MAV_RESULT_ACCEPTED -> if (f.req.awaitMsgid == null) finishInflight(CmdResult.Acked) else f.acked = true
            MAV_RESULT_IN_PROGRESS -> Unit
            else -> finishInflight(CmdResult.Refused(result))
        }
    }

    private fun awaitedMessage(frame: MavFrameIn) {
        val f = inflight ?: return
        if (f.req.awaitMsgid == frame.msgid) {
            logRx(MavSubset.name(frame.msgid) ?: "MSG_${frame.msgid}", f.lastSeq, f.firstSentAt, "ok")
            finishInflight(CmdResult.Message(frame.message))
        }
    }

    private fun cmd(
        label: String,
        rank: Int,
        command: Int,
        vararg params: Float,
        await: Int? = null,
        role: ModeRole? = null,
        onDone: (CmdResult) -> Unit,
    ): CmdReq {
        val p = FloatArray(7)
        params.copyInto(p)
        return CmdReq(label, rank, command, p, await, role, onDone)
    }

    private fun refusedFrom(result: CmdResult, details: Map<String, Any> = emptyMap()): MavOutcome<Nothing> = when (result) {
        is CmdResult.Refused ->
            if (result.mavResult == MAV_RESULT_NOT_CONNECTED) {
                MavOutcome.Refused("not_connected")
            } else {
                MavOutcome.Refused("denied", details + ("mav_result" to result.mavResult))
            }
        CmdResult.Superseded -> MavOutcome.Refused("superseded", details)
        CmdResult.Timeout -> MavOutcome.Timeout
        else -> MavOutcome.Refused("unexpected", details)
    }

    private fun finishUnit(op: MavOp<Unit>, result: CmdResult, details: Map<String, Any> = emptyMap()) {
        when (result) {
            CmdResult.Acked, is CmdResult.Message -> op.complete(MavOutcome.Ok(Unit), now)
            else -> op.complete(refusedFrom(result, details), now)
        }
    }

    /** Asks for the telemetry messages at their intervals, one command at a time. A refused interval is reported, not fatal. */
    fun requestStreams(now: Long): MavOp<StreamsResult> {
        this.now = now
        val op = MavOp<StreamsResult>()
        if (needVehicle() == null) return notConnected(op)
        val accepted = ArrayList<Int>()
        val refused = ArrayList<Int>()
        fun step(index: Int) {
            if (index >= MavIds.STREAMS.size) {
                op.complete(MavOutcome.Ok(StreamsResult(accepted, refused)), this.now)
                return
            }
            val (msgid, intervalUs) = MavIds.STREAMS[index]
            submit(
                cmd("set_message_interval", 0, MavIds.CMD_SET_MESSAGE_INTERVAL, msgid.toFloat(), intervalUs.toFloat()) { r ->
                    when (r) {
                        CmdResult.Acked -> {
                            accepted.add(msgid)
                            step(index + 1)
                        }
                        CmdResult.Superseded -> op.complete(refusedFrom(r), this.now)
                        else -> {
                            refused.add(msgid)
                            step(index + 1)
                        }
                    }
                },
            )
        }
        step(0)
        return op
    }

    /** Asks for HOME_POSITION; it ends on the first HOME_POSITION after the request, before or after the ACK. */
    fun requestHome(now: Long): MavOp<HomePosition> {
        this.now = now
        val op = MavOp<HomePosition>()
        if (needVehicle() == null) return notConnected(op)
        submit(
            cmd("request_home", 0, MavIds.CMD_REQUEST_MESSAGE, MavIds.MSG_HOME_POSITION.toFloat(), await = MavIds.MSG_HOME_POSITION) { r ->
                if (r is CmdResult.Message && r.message is MavHomePosition) {
                    op.complete(MavOutcome.Ok(homeOf(r.message)), this.now)
                } else {
                    op.complete(refusedFrom(r), this.now)
                }
            },
        )
        return op
    }

    /** Asks for AUTOPILOT_VERSION once and decodes the version as major.minor.patch. */
    fun readVersion(now: Long): MavOp<AutopilotVersionInfo> {
        this.now = now
        val op = MavOp<AutopilotVersionInfo>()
        if (needVehicle() == null) return notConnected(op)
        submit(
            cmd("read_version", 0, MavIds.CMD_REQUEST_MESSAGE, MavIds.MSG_AUTOPILOT_VERSION.toFloat(), await = MavIds.MSG_AUTOPILOT_VERSION) { r ->
                if (r is CmdResult.Message && r.message is AutopilotVersion) {
                    val v = r.message.flightSwVersion.toLong() and 0xFFFFFFFFL
                    val text = "${(v shr 24) and 0xFF}.${(v shr 16) and 0xFF}.${(v shr 8) and 0xFF}"
                    op.complete(
                        MavOutcome.Ok(AutopilotVersionInfo(text, (v and 0xFF).toInt(), r.message.capabilities.value.toLong() and 0xFFFFFFFFL)),
                        this.now,
                    )
                } else {
                    op.complete(refusedFrom(r), this.now)
                }
            },
        )
        return op
    }

    /**
     * Start sequence: hold mode, then arm, then MISSION_START(0, 0), each step waiting for its ACK. A refused
     * step ends the start there and the later steps are never sent. The uploaded mission takes off to its slot.
     */
    fun start(now: Long): MavOp<Unit> {
        this.now = now
        val op = MavOp<Unit>()
        val v = needVehicle() ?: return notConnected(op)
        val (m1, m2, m3) = MavModes.setModeParams(v.autopilot, ModeRole.HOLD)!!
        submit(
            cmd("start_mode", 0, MavIds.CMD_DO_SET_MODE, m1, m2, m3, role = ModeRole.HOLD) { r1 ->
                if (r1 != CmdResult.Acked) {
                    finishUnit(op, r1, mapOf("step" to "mode"))
                    return@cmd
                }
                submit(
                    cmd("start_arm", 0, MavIds.CMD_COMPONENT_ARM_DISARM, 1f) { r2 ->
                        if (r2 != CmdResult.Acked) {
                            finishUnit(op, r2, mapOf("step" to "arm"))
                            return@cmd
                        }
                        submit(
                            cmd("start_mission", 0, MavIds.CMD_MISSION_START, 0f, 0f, role = ModeRole.MISSION) { r3 ->
                                finishUnit(op, r3, mapOf("step" to "start"))
                            },
                        )
                    },
                )
            },
        )
        return op
    }

    private fun modeCommand(label: String, rank: Int, role: ModeRole, now: Long): MavOp<Unit> {
        this.now = now
        val op = MavOp<Unit>()
        val v = needVehicle() ?: return notConnected(op)
        val (m1, m2, m3) = MavModes.setModeParams(v.autopilot, role)!!
        submit(cmd(label, rank, MavIds.CMD_DO_SET_MODE, m1, m2, m3, role = role) { r -> finishUnit(op, r) })
        return op
    }

    /** Holds position: ArduCopter GUIDED or PX4 AUTO.LOITER by DO_SET_MODE. */
    fun hold(now: Long): MavOp<Unit> = modeCommand("hold", RANK_HOLD, ModeRole.HOLD, now)

    /** Resumes the mission: ArduCopter AUTO or PX4 AUTO.MISSION by DO_SET_MODE. */
    fun resume(now: Long): MavOp<Unit> = modeCommand("resume", 0, ModeRole.MISSION, now)

    /** Returns home with NAV_RETURN_TO_LAUNCH. */
    fun returnHome(now: Long): MavOp<Unit> {
        this.now = now
        val op = MavOp<Unit>()
        if (needVehicle() == null) return notConnected(op)
        submit(cmd("return_home", RANK_RETURN, MavIds.CMD_NAV_RETURN_TO_LAUNCH, role = ModeRole.RETURN) { r -> finishUnit(op, r) })
        return op
    }

    /**
     * Lands with NAV_LAND, up to three tries. When that is refused or unanswered, it lands by mode (DO_SET_MODE
     * LAND), again up to three tries.
     */
    fun land(now: Long): MavOp<Unit> {
        this.now = now
        val op = MavOp<Unit>()
        val v = needVehicle() ?: return notConnected(op)
        submit(
            cmd("land", RANK_LAND, MavIds.CMD_NAV_LAND, role = ModeRole.LAND) { r1 ->
                if (r1 == CmdResult.Acked) {
                    op.complete(MavOutcome.Ok(Unit), this.now)
                    return@cmd
                }
                if (r1 == CmdResult.Superseded) {
                    op.complete(refusedFrom(r1), this.now)
                    return@cmd
                }
                val (m1, m2, m3) = MavModes.setModeParams(v.autopilot, ModeRole.LAND)!!
                submit(cmd("land_by_mode", RANK_LAND, MavIds.CMD_DO_SET_MODE, m1, m2, m3, role = ModeRole.LAND) { r2 -> finishUnit(op, r2) })
            },
        )
        return op
    }

    // ---- parameters ----

    /** Reads a parameter by name; with several [names] the first that answers wins, so a renamed parameter is still read. */
    fun readParam(names: List<String>, now: Long): MavOp<ParamReading> {
        this.now = now
        val op = MavOp<ParamReading>()
        val v = needVehicle() ?: return notConnected(op)
        require(names.isNotEmpty()) { "readParam needs a name" }
        if (names.any { it.isEmpty() || it.length > PARAM_NAME_MAX }) {
            op.complete(MavOutcome.Refused("bad_param_name"), now)
            return op
        }
        val job = ParamJob(names, op)
        paramJobs.add(job)
        sendParamRequest(v, job, firstTry = true)
        return op
    }

    private fun sendParamRequest(v: Vehicle, job: ParamJob, firstTry: Boolean) {
        if (firstTry) {
            job.tries = 1
            job.firstSentAt = now
        } else {
            job.tries++
        }
        job.sentAt = now
        job.lastSeq = send(MavMessages.paramRequestRead(v.sysid, v.compid, job.names[job.index]))
        logTx("PARAM_REQUEST_READ", job.lastSeq)
    }

    private fun currentParamJob(name: String): ParamJob? = paramJobs.firstOrNull { it.names[it.index] == name }

    private fun onParamValue(v: Vehicle, m: ParamValue) {
        val name = m.paramId.trimEnd('\u0000')
        val job = currentParamJob(name) ?: return
        paramJobs.remove(job)
        logRx("PARAM_VALUE", job.lastSeq, job.firstSentAt, "ok")
        val type = m.paramType.value.toInt()
        job.op.complete(MavOutcome.Ok(ParamReading(name, decodeParam(v.autopilot, type, m.paramValue), type)), now)
    }

    private fun onParamError(m: ParamError) {
        val ts = m.targetSystem.toInt()
        if (ts != 0 && ts != GCS_SYSID) return
        val name = m.paramId.trimEnd('\u0000')
        val job = currentParamJob(name) ?: return
        val code = m.error.value.toInt()
        logRx("PARAM_ERROR", job.lastSeq, job.firstSentAt, "error_$code")
        if (job.index + 1 < job.names.size) {
            job.index++
            sendParamRequest(vehicle ?: return, job, firstTry = true)
        } else {
            paramJobs.remove(job)
            job.op.complete(MavOutcome.Refused("param_error", mapOf("param_error" to code)), now)
        }
    }

    // ---- mission upload ----

    /**
     * Uploads a mission with the mission protocol: MISSION_COUNT, the vehicle's requests, MISSION_ITEM_INT
     * replies, ending on MISSION_ACK. ArduPilot gets a home placeholder at sequence 0 and requests with
     * MISSION_REQUEST; PX4 requests with MISSION_REQUEST_INT. Both are answered.
     */
    fun uploadMission(items: List<MissionItem>, home: HomePoint?, now: Long): MavOp<Unit> {
        this.now = now
        val op = MavOp<Unit>()
        val v = needVehicle() ?: return notConnected(op)
        val wire = try {
            MavMessages.missionItems(v.autopilot, home, items, v.sysid, v.compid)
        } catch (_: IllegalArgumentException) {
            op.complete(MavOutcome.Refused("home_required"), now)
            return op
        }
        if (wire.isEmpty()) {
            op.complete(MavOutcome.Refused("empty_mission"), now)
            return op
        }
        upload?.let { old ->
            upload = null
            old.op.complete(MavOutcome.Refused("superseded"), now)
        }
        val job = UploadJob(op, wire)
        upload = job
        sendMissionCount(v, job, first = true)
        return op
    }

    private fun sendMissionCount(v: Vehicle, job: UploadJob, first: Boolean) {
        if (first) {
            job.tries = 1
            job.firstSentAt = now
        } else {
            job.tries++
        }
        job.sentAt = now
        job.lastSeq = send(MavMessages.missionCount(v.sysid, v.compid, job.items.size))
        logTx("MISSION_COUNT", job.lastSeq)
    }

    private fun onMissionRequest(seq: Int, missionType: Int, targetSystem: Int, name: String) {
        val job = upload ?: return
        if (missionType != 0 || (targetSystem != 0 && targetSystem != GCS_SYSID)) return
        if (seq < 0 || seq >= job.items.size) return
        logRx(name, job.lastSeq, job.firstSentAt, "seq_requested")
        job.active = true
        job.lastActivityAt = now
        if (seq > job.maxSent) job.maxSent = seq
        val itemSeq = send(job.items[seq])
        job.lastSeq = itemSeq
        logTx("MISSION_ITEM_INT", itemSeq)
    }

    private fun onMissionAck(m: MissionAck) {
        val job = upload ?: return
        if (m.missionType.value.toInt() != 0) return
        val ts = m.targetSystem.toInt()
        if (ts != 0 && ts != GCS_SYSID) return
        val type = m.type.value.toInt()
        if (type == MISSION_ACCEPTED) {
            // An accepted ack before the last item was asked for does not end the upload.
            if (job.maxSent != job.items.size - 1) return
            upload = null
            logRx("MISSION_ACK", job.lastSeq, job.firstSentAt, "accepted")
            job.op.complete(MavOutcome.Ok(Unit), now)
        } else {
            upload = null
            logRx("MISSION_ACK", job.lastSeq, job.firstSentAt, "error_$type")
            job.op.complete(MavOutcome.Refused("mission_refused", mapOf("mission_result" to type)), now)
        }
    }

    // ---- telemetry ----

    private fun onMissionCurrent(m: MissionCurrent) {
        missionCurrentSeq = m.seq.toInt()
        missionTotal = m.total.toInt()
    }

    private fun onPosition(m: GlobalPositionInt) {
        // ArduPilot reports 0, 0 until it has a position: that is no position.
        if (m.lat == 0 && m.lon == 0) return
        latE7 = m.lat
        lonE7 = m.lon
        relAltMm = m.relativeAlt
        val hdg = m.hdg.toInt()
        if (hdg != UINT16_UNKNOWN) headingCdeg = hdg
        positionAtMs = now
    }

    private fun onSysStatus(m: SysStatus) {
        val volt = m.voltageBattery.toInt()
        if (volt != UINT16_UNKNOWN) voltageMv = volt
        val pct = m.batteryRemaining.toInt()
        if (pct in 0..100) {
            batteryPct = pct
            batteryAtMs = now
        }
    }

    private fun onBattery(m: BatteryStatus) {
        // Only the first battery counts; a second pack must not hide a low main battery.
        if (m.id.toInt() != 0) return
        val pct = m.batteryRemaining.toInt()
        if (pct in 0..100) {
            batteryPct = pct
            batteryAtMs = now
        }
    }

    private fun onGps(m: GpsRawInt) {
        gpsFix = m.fixType.value.toInt()
        val sats = m.satellitesVisible.toInt()
        if (sats != UINT8_UNKNOWN) satellites = sats
        gpsAtMs = now
    }

    private fun onExtendedState(m: ExtendedSysState) {
        val state = when (m.landedState.value.toInt()) {
            1 -> "on_ground"
            2 -> "in_air"
            3 -> "takeoff"
            4 -> "landing"
            else -> null
        } ?: return
        landed = state
        landedAtMs = now
    }

    private fun onHome(m: MavHomePosition) {
        home = homeOf(m)
    }

    private fun homeOf(m: MavHomePosition) = HomePosition(m.latitude, m.longitude, m.altitude)

    private fun onStatusText(m: Statustext) {
        texts.addLast(StatusText(m.severity.value.toInt(), m.text.trimEnd('\u0000')))
        while (texts.size > config.statusTextCap) texts.removeFirst()
    }

    // ---- reporting ----

    private fun judgeCommanded(): Boolean? {
        val hb = lastHeartbeat ?: return null
        val commanded = commandedRole ?: return null
        val role = MavModes.lookup(hb.autopilot, hb.customMode).role
        if (role == commanded) return true
        if (commanded == ModeRole.MISSION && role == ModeRole.TAKEOFF) return true
        if (commanded == ModeRole.MISSION && role == ModeRole.RETURN) {
            // The mission's own final return item: ArduPilot stays in AUTO, PX4 switches to its return mode.
            val seq = missionCurrentSeq
            val total = missionTotal
            if (seq != null && total != null && total > 0 && seq == total - 1) return true
        }
        return false
    }

    private fun commandedNow(): Boolean? = when {
        pendingModeCommands > 0 -> frozenCommanded
        provisionalCommanded -> true
        else -> judgeCommanded()
    }

    private fun linkUp(): Boolean = controlLink && now - lastPacketAt < config.linkLossMs

    private fun checkLink() {
        val up = linkUp()
        if (up != reportedLinkUp) {
            reportedLinkUp = up
            linkListener?.invoke(up)
        }
    }

    /** Whether packets of the vehicle are arriving (the last one is younger than the link-loss time). */
    fun isLinkUp(now: Long): Boolean {
        this.now = now
        return linkUp()
    }

    /** The raw telemetry at [now]. */
    fun snapshot(now: Long): MavSnapshot {
        this.now = now
        val v = vehicle
        val hb = lastHeartbeat
        val mode = if (v != null && hb != null) MavModes.lookup(v.autopilot, hb.customMode) else null
        return MavSnapshot(
            linkUp = linkUp(),
            controlLink = controlLink,
            sysid = v?.sysid,
            compid = v?.compid,
            autopilot = v?.autopilot,
            armed = armed,
            mode = mode?.name,
            role = mode?.role,
            commanded = commandedNow(),
            latE7 = latE7,
            lonE7 = lonE7,
            relAltMm = relAltMm,
            headingCdeg = headingCdeg,
            positionAtMs = positionAtMs,
            batteryPct = batteryPct,
            batteryAtMs = batteryAtMs,
            voltageMv = voltageMv,
            gpsFix = gpsFix,
            satellites = satellites,
            gpsAtMs = gpsAtMs,
            landed = landed,
            landedAtMs = landedAtMs,
            missionItem = missionItem(),
            home = home,
        )
    }

    private fun missionItem(): Int? {
        val seq = missionCurrentSeq ?: return null
        val v = vehicle ?: return null
        // ArduPilot counts its home placeholder as item 0.
        val item = if (v.autopilot == Autopilot.ARDUPILOT) seq - 1 else seq
        return if (item >= 0) item else null
    }

    /** Test hook: sets the role the phone last commanded, as if that command had been accepted. */
    internal fun forceCommandedRole(role: ModeRole) {
        commandedRole = role
    }

    // ---- time ----

    /** Runs everything that is due at [now]: heartbeats, retries and timeouts. */
    fun advance(now: Long) {
        this.now = now
        val deadline = connectDeadline
        if (deadline != null && now >= deadline) {
            connectDeadline = null
            connectOp?.complete(MavOutcome.Timeout, now)
        }
        if (heartbeating && now >= nextHeartbeatAt) {
            sendHeartbeat()
            nextHeartbeatAt += config.heartbeatMs
            if (nextHeartbeatAt <= now) nextHeartbeatAt = now + config.heartbeatMs
        }
        advanceCommand()
        advanceParams()
        advanceUpload()
        checkLink()
    }

    private fun advanceCommand() {
        val f = inflight ?: return
        if (now - f.sentAt < config.retryMs) return
        if (f.tries < config.tries) {
            f.tries++
            Diag.d(DiagEvent.RETRY) {
                mapOf("what" to f.req.label, "attempt" to f.tries, "delay_ms" to config.retryMs, "reason" to "no_ack")
            }
            sendCommand(f)
        } else {
            finishInflight(CmdResult.Timeout)
        }
    }

    private fun advanceParams() {
        if (paramJobs.isEmpty()) return
        val v = vehicle ?: return
        for (job in paramJobs.toList()) {
            if (now - job.sentAt < config.retryMs) continue
            if (job.tries < config.tries) {
                Diag.d(DiagEvent.RETRY) {
                    mapOf("what" to "param_read", "attempt" to job.tries + 1, "delay_ms" to config.retryMs, "reason" to "no_reply")
                }
                sendParamRequest(v, job, firstTry = false)
            } else if (job.index + 1 < job.names.size) {
                job.index++
                sendParamRequest(v, job, firstTry = true)
            } else {
                paramJobs.remove(job)
                job.op.complete(MavOutcome.Timeout, now)
            }
        }
    }

    private fun advanceUpload() {
        val job = upload ?: return
        val v = vehicle ?: return
        if (job.active) {
            if (now - job.lastActivityAt >= config.missionIdleMs) {
                upload = null
                job.op.complete(MavOutcome.Timeout, now)
            }
            return
        }
        if (now - job.sentAt < config.retryMs) return
        if (job.tries < config.tries) {
            Diag.d(DiagEvent.RETRY) {
                mapOf("what" to "mission_count", "attempt" to job.tries + 1, "delay_ms" to config.retryMs, "reason" to "no_request")
            }
            sendMissionCount(v, job, first = false)
        } else {
            upload = null
            job.op.complete(MavOutcome.Timeout, now)
        }
    }

    /** The earliest time at which [advance] has something to do, or null when nothing is pending. */
    fun nextDeadline(): Long? {
        var best: Long? = null
        fun consider(t: Long?) {
            if (t != null && (best == null || t < best!!)) best = t
        }
        consider(connectDeadline)
        if (heartbeating) consider(nextHeartbeatAt)
        inflight?.let { consider(it.sentAt + config.retryMs) }
        for (job in paramJobs) consider(job.sentAt + config.retryMs)
        upload?.let { consider(if (it.active) it.lastActivityAt + config.missionIdleMs else it.sentAt + config.retryMs) }
        if (reportedLinkUp) consider(lastPacketAt + config.linkLossMs)
        return best
    }

    // ---- output and diagnostics ----

    private fun send(message: MavMessage<*>): Int {
        val seq = outSeq
        outSeq = (outSeq + 1) and 0xFF
        val bytes = MavCodec.encode(message, GCS_SYSID, GCS_COMPID, seq)
        try {
            transmit(bytes)
        } catch (_: Throwable) {
            // A send that fails is a lost packet: the retries and the link-loss timer deal with it.
        }
        return seq
    }

    private fun logTx(name: String, seq: Int) {
        Diag.d(DiagEvent.DRONE_TX) { mapOf("drone" to droneId, "proto" to "mavlink", "cmd" to name, "seq" to seq) }
    }

    private fun logRx(name: String, seq: Int, sentAt: Long, result: String) {
        val latency = now - sentAt
        Diag.d(DiagEvent.DRONE_RX) {
            mapOf("drone" to droneId, "proto" to "mavlink", "msg" to name, "seq" to seq, "latency_ms" to latency, "result" to result)
        }
    }

    private fun resultName(result: Int): String = when (result) {
        0 -> "accepted"
        1 -> "temporarily_rejected"
        2 -> "denied"
        3 -> "unsupported"
        4 -> "failed"
        5 -> "in_progress"
        6 -> "cancelled"
        else -> "result_$result"
    }

    companion object {
        const val GCS_SYSID = 255
        const val GCS_COMPID = 190

        private const val RANK_HOLD = 1
        private const val RANK_RETURN = 2
        private const val RANK_LAND = 3

        private const val AUTOPILOT_INVALID = 8
        private const val TYPE_GCS = 6
        private const val BASE_MODE_ARMED = 128
        private const val PARAM_NAME_MAX = 16
        private const val UINT16_UNKNOWN = 65535
        private const val UINT8_UNKNOWN = 255
        private const val MISSION_ACCEPTED = 0
        private const val MAV_RESULT_ACCEPTED = 0
        private const val MAV_RESULT_IN_PROGRESS = 5
        private const val MAV_RESULT_NOT_CONNECTED = -1

        /**
         * Decodes a PARAM_VALUE. PX4 sends integers byte-wise in the float's bits; ArduPilot sends every value as a
         * float, a C cast of the integer (https://mavlink.io/en/services/parameter.html).
         */
        fun decodeParam(autopilot: Autopilot, type: Int, value: Float): Double {
            if (autopilot == Autopilot.ARDUPILOT || type == PARAM_TYPE_REAL32) return value.toDouble()
            val bits = value.toRawBits()
            return when (type) {
                1 -> (bits and 0xFF).toDouble()
                2 -> bits.toByte().toDouble()
                3 -> (bits and 0xFFFF).toDouble()
                4 -> bits.toShort().toDouble()
                5 -> (bits.toLong() and 0xFFFFFFFFL).toDouble()
                6 -> bits.toDouble()
                else -> Double.NaN
            }
        }

        private const val PARAM_TYPE_REAL32 = 9
    }
}
