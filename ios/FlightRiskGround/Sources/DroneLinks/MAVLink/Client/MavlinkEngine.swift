import Foundation
import MissionCore

/// A running operation of the engine. `result` is set once, at `doneAtMs` on the engine clock.
public final class MavOp<T> {
    private let lock = NSLock()
    private var storedResult: MavOutcome<T>?
    private var storedDoneAtMs: Int64 = -1
    private var callback: ((MavOutcome<T>) -> Void)?

    init() {}

    public var result: MavOutcome<T>? {
        lock.lock()
        defer { lock.unlock() }
        return storedResult
    }

    public var doneAtMs: Int64 {
        lock.lock()
        defer { lock.unlock() }
        return storedDoneAtMs
    }

    public var isDone: Bool { result != nil }

    /// Runs `block` with the result: now when the operation is done, otherwise once, when it completes.
    public func onComplete(_ block: @escaping (MavOutcome<T>) -> Void) {
        lock.lock()
        let done = storedResult
        if done == nil { callback = block }
        lock.unlock()
        if let done { block(done) }
    }

    func complete(_ outcome: MavOutcome<T>, now: Int64) {
        lock.lock()
        if storedResult != nil {
            lock.unlock()
            return
        }
        storedResult = outcome
        storedDoneAtMs = now
        let cb = callback
        callback = nil
        lock.unlock()
        cb?(outcome)
    }
}

/// The MAVLink client with no I/O and no clock (spec section 5.3). The caller feeds it received frames with
/// `onFrame` and the time with `advance`, and it hands every frame it wants sent to `transmit`. All times are
/// milliseconds on one monotonic clock chosen by the caller. It is not thread safe: the caller serializes calls.
///
/// Commands share one lane with one command outstanding. A command is sent up to `tries` times, `retryMs`
/// apart, with the confirmation raised each time, and ends on its COMMAND_ACK. Commands that change the mode
/// rank above the rest: a higher-ranked command cancels every lower-ranked one, queued or outstanding, and a
/// lower-ranked command is refused while a higher-ranked one is pending. So a Land or Return always wins over a
/// start sequence still waiting for its arm, and a Hold is never undone by a later step of that sequence.
/// Ranks: land 3, return 2, hold 1, everything else 0.
public final class MavlinkEngine {
    public static let gcsSysid = 255
    public static let gcsCompid = 190

    private static let rankHold = 1
    private static let rankReturn = 2
    private static let rankLand = 3

    private static let autopilotInvalid = 8
    private static let typeGcs = 6
    private static let baseModeArmed = 128
    private static let paramNameMax = 16
    private static let uint16Unknown = 65535
    private static let uint8Unknown = 255
    private static let missionAccepted = 0
    private static let resultAccepted = 0
    private static let resultInProgress = 5
    private static let resultNotConnected = -1
    private static let paramTypeReal32 = 9

    private final class Vehicle {
        let sysid: Int
        let compid: Int
        let autopilot: Autopilot
        let mavType: Int

        init(sysid: Int, compid: Int, autopilot: Autopilot, mavType: Int) {
            self.sysid = sysid
            self.compid = compid
            self.autopilot = autopilot
            self.mavType = mavType
        }
    }

    private enum CmdResult {
        case acked
        case message(MAVLinkMessage)
        case refused(Int)
        case timeout
        case superseded

        var isAcked: Bool {
            if case .acked = self { return true }
            return false
        }

        var isSuperseded: Bool {
            if case .superseded = self { return true }
            return false
        }
    }

    private final class CmdReq {
        let label: String
        let rank: Int
        let command: Int
        let params: [Float]
        let awaitMsgid: Int?
        /// The mode role the phone has commanded once this command is accepted, for commands that change the mode.
        let setsRole: ModeRole?
        let onDone: (CmdResult) -> Void

        init(label: String, rank: Int, command: Int, params: [Float], awaitMsgid: Int?, setsRole: ModeRole?, onDone: @escaping (CmdResult) -> Void) {
            self.label = label
            self.rank = rank
            self.command = command
            self.params = params
            self.awaitMsgid = awaitMsgid
            self.setsRole = setsRole
            self.onDone = onDone
        }
    }

    private final class Inflight {
        let req: CmdReq
        var tries: Int
        var sentAt: Int64
        var lastSeq: Int
        let firstSentAt: Int64
        var acked = false

        init(req: CmdReq, tries: Int, sentAt: Int64, lastSeq: Int, firstSentAt: Int64) {
            self.req = req
            self.tries = tries
            self.sentAt = sentAt
            self.lastSeq = lastSeq
            self.firstSentAt = firstSentAt
        }
    }

    private final class ParamJob {
        let names: [String]
        let op: MavOp<ParamReading>
        var index = 0
        var tries = 0
        var sentAt: Int64 = 0
        var lastSeq = 0
        var firstSentAt: Int64 = 0

        init(names: [String], op: MavOp<ParamReading>) {
            self.names = names
            self.op = op
        }
    }

    private final class UploadJob {
        let op: MavOp<Void>
        let items: [MAVLinkMessage]
        var tries = 0
        var sentAt: Int64 = 0
        var active = false
        var maxSent = -1
        var lastActivityAt: Int64 = 0
        var lastSeq = 0
        var firstSentAt: Int64 = 0

        init(op: MavOp<Void>, items: [MAVLinkMessage]) {
            self.op = op
            self.items = items
        }
    }

    private struct HeartbeatState {
        let autopilot: Autopilot
        let mavType: Int
        let baseMode: Int
        let customMode: Int64
    }

    private let droneId: String
    /// True when the transport only learns the vehicle's address from its first packet (listen mode).
    private let listenMode: Bool
    private let transmit: (Data) -> Void
    private let config: MavConfig
    private let linkListener: ((Bool) -> Void)?

    public init(
        droneId: String,
        listenMode: Bool,
        transmit: @escaping (Data) -> Void,
        config: MavConfig = MavConfig(),
        linkListener: ((Bool) -> Void)? = nil
    ) {
        self.droneId = droneId
        self.listenMode = listenMode
        self.transmit = transmit
        self.config = config
        self.linkListener = linkListener
    }

    private var now: Int64 = 0
    private var outSeq = 0

    // Connection.
    private var vehicle: Vehicle?
    private var connectOp: MavOp<ConnectInfo>?
    private var connectDeadline: Int64?
    private var heartbeating = false
    private var heardAnyone = false
    private var nextHeartbeatAt: Int64 = 0
    private var vehicleRefused = false

    // Link.
    private var controlLink = false
    private var lastPacketAt: Int64 = 0
    private var reportedLinkUp = false

    // Command lane.
    private var queue: [CmdReq] = []
    private var inflight: Inflight?
    private var paramJobs: [ParamJob] = []
    private var upload: UploadJob?

    // Mode reporting.
    private var lastHeartbeat: HeartbeatState?
    private var commandedRole: ModeRole?
    private var pendingModeCommands = 0
    private var frozenCommanded: Bool?
    private var provisionalCommanded = false
    private var missionCurrentSeq: Int?
    private var missionTotal: Int?

    // Telemetry.
    private var armed: Bool?
    private var latE7: Int?
    private var lonE7: Int?
    private var relAltMm: Int?
    private var headingCdeg: Int?
    private var positionAtMs: Int64?
    private var batteryPct: Int?
    private var batteryAtMs: Int64?
    private var voltageMv: Int?
    private var gpsFix: Int?
    private var satellites: Int?
    private var gpsAtMs: Int64?
    private var landed: String?
    private var landedAtMs: Int64?
    private var home: HomePosition?
    private var texts: [StatusText] = []

    /// The status texts received so far (the newest `statusTextCap`).
    public var statusTexts: [StatusText] { texts }

    // MARK: connection

    /// Starts connecting: in host mode the first heartbeat goes out now; in listen mode nothing goes out until
    /// the first packet of the vehicle arrives. Ends when an autopilot heartbeat identifies the vehicle, or is
    /// refused for an autopilot that is not ArduPilot or PX4 or a vehicle that is not a multirotor.
    @discardableResult
    public func connect(now: Int64, timeoutMs: Int64? = nil) -> MavOp<ConnectInfo> {
        self.now = now
        if let existing = connectOp { return existing }
        let op = MavOp<ConnectInfo>()
        connectOp = op
        connectDeadline = timeoutMs.map { now + $0 }
        maybeStartHeartbeats()
        return op
    }

    private func maybeStartHeartbeats() {
        if heartbeating || vehicleRefused || connectOp == nil { return }
        if listenMode && !heardAnyone { return }
        heartbeating = true
        sendHeartbeat()
        nextHeartbeatAt = now + config.heartbeatMs
    }

    private func sendHeartbeat() {
        _ = send(MavMessages.heartbeat())
    }

    /// Stops the heartbeats; the vehicle's GCS failsafe takes over once they stop.
    public func stopHeartbeats() {
        heartbeating = false
    }

    // MARK: inbound

    /// Decodes `bytes`, one datagram, and handles each frame. For tests that script a vehicle with raw bytes.
    public func onDatagram(_ bytes: Data, now: Int64) {
        for frame in MAVLinkCodec.decodeAll(bytes) { onFrame(frame, now: now) }
    }

    public func onFrame(_ frame: MAVLinkFrame, now: Int64) {
        self.now = now
        if !heardAnyone {
            heardAnyone = true
            maybeStartHeartbeats()
        }
        guard let v = vehicle else {
            if frame.message.name == "HEARTBEAT" { identify(frame) }
            return
        }
        if Int(frame.systemID) != v.sysid || Int(frame.componentID) != v.compid { return }
        controlLink = true
        lastPacketAt = now
        let m = frame.message
        switch m.name {
        case "HEARTBEAT": onHeartbeat(v, m)
        case "COMMAND_ACK": onAck(m)
        case "PARAM_VALUE": onParamValue(v, m)
        case "PARAM_ERROR": onParamError(m)
        case "MISSION_REQUEST", "MISSION_REQUEST_INT":
            onMissionRequest(seq: int(m, "seq"), missionType: int(m, "mission_type"), targetSystem: int(m, "target_system"), name: m.name)
        case "MISSION_ACK": onMissionAck(m)
        case "MISSION_CURRENT": onMissionCurrent(m)
        case "GLOBAL_POSITION_INT": onPosition(m)
        case "SYS_STATUS": onSysStatus(m)
        case "BATTERY_STATUS": onBattery(m)
        case "GPS_RAW_INT": onGps(m)
        case "EXTENDED_SYS_STATE": onExtendedState(m)
        case "HOME_POSITION": onHome(m)
        case "STATUSTEXT": onStatusText(m)
        default: break
        }
        awaitedMessage(frame)
        checkLink()
    }

    private func int(_ m: MAVLinkMessage, _ field: String) -> Int {
        Int(m.int(field) ?? 0)
    }

    private func identify(_ frame: MAVLinkFrame) {
        guard let op = connectOp, !vehicleRefused else { return }
        let hb = frame.message
        let autopilotId = int(hb, "autopilot")
        let type = int(hb, "type")
        // Heartbeats of ground stations, gimbals, companion computers and other non-autopilot components
        // name the invalid autopilot (8); they are not the vehicle.
        if autopilotId == Self.autopilotInvalid || type == Self.typeGcs || Int(frame.systemID) == Self.gcsSysid { return }
        guard let autopilot = Autopilot.fromId(autopilotId) else {
            refuseVehicle(op, reason: "unsupported_autopilot", autopilot: autopilotId, type: type)
            return
        }
        if !multirotorTypes.contains(type) {
            refuseVehicle(op, reason: "unsupported_vehicle_type", autopilot: autopilotId, type: type)
            return
        }
        let v = Vehicle(sysid: Int(frame.systemID), compid: Int(frame.componentID), autopilot: autopilot, mavType: type)
        vehicle = v
        controlLink = true
        lastPacketAt = now
        let state = heartbeatState(v, hb)
        lastHeartbeat = state
        armed = (state.baseMode & Self.baseModeArmed) != 0
        // At connect the current mode counts as commanded.
        commandedRole = MavModes.lookup(autopilot, state.customMode).role
        connectDeadline = nil
        op.complete(.ok(ConnectInfo(sysid: v.sysid, compid: v.compid, autopilot: autopilot, mavType: type)), now: now)
        checkLink()
    }

    private func refuseVehicle(_ op: MavOp<ConnectInfo>, reason: String, autopilot: Int, type: Int) {
        vehicleRefused = true
        heartbeating = false
        connectDeadline = nil
        op.complete(.refused(reason, ["autopilot": .int(autopilot), "mav_type": .int(type)]), now: now)
    }

    private func heartbeatState(_ v: Vehicle, _ hb: MAVLinkMessage) -> HeartbeatState {
        HeartbeatState(
            autopilot: v.autopilot,
            mavType: int(hb, "type"),
            baseMode: int(hb, "base_mode"),
            customMode: (hb.int("custom_mode") ?? 0) & 0xFFFF_FFFF
        )
    }

    private func onHeartbeat(_ v: Vehicle, _ hb: MAVLinkMessage) {
        let state = heartbeatState(v, hb)
        lastHeartbeat = state
        armed = (state.baseMode & Self.baseModeArmed) != 0
        // The next heartbeat after an accepted mode command judges the mode again.
        if pendingModeCommands == 0 { provisionalCommanded = false }
    }

    // MARK: commands

    private func notConnected<T>(_ op: MavOp<T>) -> MavOp<T> {
        op.complete(.refused("not_connected"), now: now)
        return op
    }

    private func submit(_ req: CmdReq) {
        guard vehicle != nil else {
            req.onDone(.refused(Self.resultNotConnected))
            return
        }
        var cancelled: [CmdReq] = []
        let inFlight = inflight
        let pendingHigher = queue.contains { $0.rank > req.rank } || (inFlight != nil && inFlight!.req.rank > req.rank)
        if pendingHigher {
            req.onDone(.superseded)
            return
        }
        if req.rank > 0 {
            var kept: [CmdReq] = []
            for q in queue {
                if q.rank < req.rank { cancelled.append(q) } else { kept.append(q) }
            }
            queue = kept
            if let f = inFlight, f.req.rank < req.rank {
                abandonInflight()
                cancelled.append(f.req)
            }
        }
        queue.append(req)
        for c in cancelled { c.onDone(.superseded) }
        pump()
    }

    private func abandonInflight() {
        guard let f = inflight else { return }
        inflight = nil
        if f.req.setsRole != nil { endModeCommand() }
    }

    private func pump() {
        while inflight == nil && !queue.isEmpty {
            let req = queue.removeFirst()
            if req.setsRole != nil { beginModeCommand() }
            let f = Inflight(req: req, tries: 1, sentAt: now, lastSeq: 0, firstSentAt: now)
            inflight = f
            sendCommand(f)
        }
    }

    private func sendCommand(_ f: Inflight) {
        guard let v = vehicle else { return }
        let seq = send(MavMessages.commandLong(
            targetSystem: v.sysid, targetComponent: v.compid, command: f.req.command,
            confirmation: f.tries - 1, params: f.req.params))
        f.lastSeq = seq
        f.sentAt = now
        logTx("COMMAND_LONG:\(MavIds.commandName(f.req.command))", seq)
    }

    private func finishInflight(_ result: CmdResult) {
        guard let f = inflight else { return }
        inflight = nil
        if let role = f.req.setsRole {
            endModeCommand()
            switch result {
            case .acked, .message:
                commandedRole = role
                provisionalCommanded = true
            default: break
            }
        }
        f.req.onDone(result)
        pump()
    }

    private func beginModeCommand() {
        if pendingModeCommands == 0 { frozenCommanded = judgeCommanded() }
        pendingModeCommands += 1
    }

    private func endModeCommand() {
        if pendingModeCommands > 0 { pendingModeCommands -= 1 }
        if pendingModeCommands == 0 { frozenCommanded = nil }
    }

    private func onAck(_ ack: MAVLinkMessage) {
        guard let f = inflight else { return }
        let command = int(ack, "command")
        if command != f.req.command { return }
        // An ACK counts when it is addressed to the phone, or to system 0 (the extension fields are absent).
        let ts = int(ack, "target_system")
        let tc = int(ack, "target_component")
        let toUs = ts == 0 || (ts == Self.gcsSysid && (tc == 0 || tc == Self.gcsCompid))
        if !toUs { return }
        let result = int(ack, "result")
        logRx("COMMAND_ACK:\(MavIds.commandName(command))", f.lastSeq, f.firstSentAt, resultName(result))
        switch result {
        case Self.resultAccepted:
            if f.req.awaitMsgid == nil { finishInflight(.acked) } else { f.acked = true }
        case Self.resultInProgress:
            break
        default:
            finishInflight(.refused(result))
        }
    }

    private func awaitedMessage(_ frame: MAVLinkFrame) {
        guard let f = inflight, let msgid = MavIds.id(of: frame.message), f.req.awaitMsgid == msgid else { return }
        logRx(frame.message.name, f.lastSeq, f.firstSentAt, "ok")
        finishInflight(.message(frame.message))
    }

    private func cmd(
        _ label: String, _ rank: Int, _ command: Int, _ params: [Float] = [],
        await awaitMsgid: Int? = nil, role: ModeRole? = nil, onDone: @escaping (CmdResult) -> Void
    ) -> CmdReq {
        var p = [Float](repeating: 0, count: 7)
        for (i, v) in params.prefix(7).enumerated() { p[i] = v }
        return CmdReq(label: label, rank: rank, command: command, params: p, awaitMsgid: awaitMsgid, setsRole: role, onDone: onDone)
    }

    private func refusedFrom<T>(_ result: CmdResult, _ details: [String: MavDetail] = [:]) -> MavOutcome<T> {
        switch result {
        case let .refused(mavResult):
            if mavResult == Self.resultNotConnected { return .refused("not_connected") }
            var d = details
            d["mav_result"] = .int(mavResult)
            return .refused("denied", d)
        case .superseded: return .refused("superseded", details)
        case .timeout: return .timeout
        default: return .refused("unexpected", details)
        }
    }

    private func finishUnit(_ op: MavOp<Void>, _ result: CmdResult, _ details: [String: MavDetail] = [:]) {
        switch result {
        case .acked, .message: op.complete(.ok(()), now: now)
        default: op.complete(refusedFrom(result, details), now: now)
        }
    }

    /// Asks for the telemetry messages at their intervals, one command at a time. A refused interval is reported, not fatal.
    public func requestStreams(now: Int64) -> MavOp<StreamsResult> {
        self.now = now
        let op = MavOp<StreamsResult>()
        if vehicle == nil { return notConnected(op) }
        var accepted: [Int] = []
        var refused: [Int] = []
        func step(_ index: Int) {
            if index >= MavIds.streams.count {
                op.complete(.ok(StreamsResult(accepted: accepted, refused: refused)), now: self.now)
                return
            }
            let (msgid, intervalUs) = MavIds.streams[index]
            submit(cmd("set_message_interval", 0, MavIds.cmdSetMessageInterval, [Float(msgid), Float(intervalUs)]) { r in
                if r.isAcked {
                    accepted.append(msgid)
                    step(index + 1)
                } else if r.isSuperseded {
                    op.complete(self.refusedFrom(r), now: self.now)
                } else {
                    refused.append(msgid)
                    step(index + 1)
                }
            })
        }
        step(0)
        return op
    }

    /// Asks for HOME_POSITION; it ends on the first HOME_POSITION after the request, before or after the ACK.
    public func requestHome(now: Int64) -> MavOp<HomePosition> {
        self.now = now
        let op = MavOp<HomePosition>()
        if vehicle == nil { return notConnected(op) }
        submit(cmd("request_home", 0, MavIds.cmdRequestMessage, [Float(MavIds.msgHomePosition)], await: MavIds.msgHomePosition) { r in
            if case let .message(m) = r, m.name == "HOME_POSITION" {
                op.complete(.ok(self.homeOf(m)), now: self.now)
            } else {
                op.complete(self.refusedFrom(r), now: self.now)
            }
        })
        return op
    }

    /// Asks for AUTOPILOT_VERSION once and decodes the version as major.minor.patch.
    public func readVersion(now: Int64) -> MavOp<AutopilotVersionInfo> {
        self.now = now
        let op = MavOp<AutopilotVersionInfo>()
        if vehicle == nil { return notConnected(op) }
        submit(cmd("read_version", 0, MavIds.cmdRequestMessage, [Float(MavIds.msgAutopilotVersion)], await: MavIds.msgAutopilotVersion) { r in
            if case let .message(m) = r, m.name == "AUTOPILOT_VERSION" {
                let v = (m.int("flight_sw_version") ?? 0) & 0xFFFF_FFFF
                let text = "\((v >> 24) & 0xFF).\((v >> 16) & 0xFF).\((v >> 8) & 0xFF)"
                let caps = (m.int("capabilities") ?? 0) & 0xFFFF_FFFF
                op.complete(.ok(AutopilotVersionInfo(version: text, releaseType: Int(v & 0xFF), capabilities: caps)), now: self.now)
            } else {
                op.complete(self.refusedFrom(r), now: self.now)
            }
        })
        return op
    }

    /// Start sequence: hold mode, then arm, then MISSION_START(0, 0), each step waiting for its ACK. A refused
    /// step ends the start there and the later steps are never sent. The uploaded mission takes off to its slot.
    public func start(now: Int64) -> MavOp<Void> {
        self.now = now
        let op = MavOp<Void>()
        guard let v = vehicle, let m = MavModes.setModeParams(v.autopilot, .hold) else { return notConnected(op) }
        submit(cmd("start_mode", 0, MavIds.cmdDoSetMode, [m.p1, m.p2, m.p3], role: .hold) { r1 in
            if !r1.isAcked {
                self.finishUnit(op, r1, ["step": "mode"])
                return
            }
            self.submit(self.cmd("start_arm", 0, MavIds.cmdComponentArmDisarm, [1]) { r2 in
                if !r2.isAcked {
                    self.finishUnit(op, r2, ["step": "arm"])
                    return
                }
                self.submit(self.cmd("start_mission", 0, MavIds.cmdMissionStart, [0, 0], role: .mission) { r3 in
                    self.finishUnit(op, r3, ["step": "start"])
                })
            })
        })
        return op
    }

    private func modeCommand(_ label: String, _ rank: Int, _ role: ModeRole, _ now: Int64) -> MavOp<Void> {
        self.now = now
        let op = MavOp<Void>()
        guard let v = vehicle, let m = MavModes.setModeParams(v.autopilot, role) else { return notConnected(op) }
        submit(cmd(label, rank, MavIds.cmdDoSetMode, [m.p1, m.p2, m.p3], role: role) { r in self.finishUnit(op, r) })
        return op
    }

    /// Holds position: ArduCopter GUIDED or PX4 AUTO.LOITER by DO_SET_MODE.
    public func hold(now: Int64) -> MavOp<Void> { modeCommand("hold", Self.rankHold, .hold, now) }

    /// Resumes the mission: ArduCopter AUTO or PX4 AUTO.MISSION by DO_SET_MODE.
    public func resume(now: Int64) -> MavOp<Void> { modeCommand("resume", 0, .mission, now) }

    /// Returns home with NAV_RETURN_TO_LAUNCH.
    public func returnHome(now: Int64) -> MavOp<Void> {
        self.now = now
        let op = MavOp<Void>()
        if vehicle == nil { return notConnected(op) }
        submit(cmd("return_home", Self.rankReturn, MavIds.cmdNavReturnToLaunch, role: .return) { r in self.finishUnit(op, r) })
        return op
    }

    /// Lands with NAV_LAND, up to three tries. When that is refused or unanswered, it lands by mode (DO_SET_MODE
    /// LAND), again up to three tries.
    public func land(now: Int64) -> MavOp<Void> {
        self.now = now
        let op = MavOp<Void>()
        guard let v = vehicle, let m = MavModes.setModeParams(v.autopilot, .land) else { return notConnected(op) }
        submit(cmd("land", Self.rankLand, MavIds.cmdNavLand, role: .land) { r1 in
            if r1.isAcked {
                op.complete(.ok(()), now: self.now)
                return
            }
            if r1.isSuperseded {
                op.complete(self.refusedFrom(r1), now: self.now)
                return
            }
            self.submit(self.cmd("land_by_mode", Self.rankLand, MavIds.cmdDoSetMode, [m.p1, m.p2, m.p3], role: .land) { r2 in
                self.finishUnit(op, r2)
            })
        })
        return op
    }

    // MARK: parameters

    /// Reads a parameter by name; with several `names` the first that answers wins, so a renamed parameter is still read.
    public func readParam(_ names: [String], now: Int64) -> MavOp<ParamReading> {
        self.now = now
        let op = MavOp<ParamReading>()
        guard let v = vehicle else { return notConnected(op) }
        precondition(!names.isEmpty, "readParam needs a name")
        if names.contains(where: { $0.isEmpty || $0.utf8.count > Self.paramNameMax }) {
            op.complete(.refused("bad_param_name"), now: now)
            return op
        }
        let job = ParamJob(names: names, op: op)
        paramJobs.append(job)
        sendParamRequest(v, job, firstTry: true)
        return op
    }

    private func sendParamRequest(_ v: Vehicle, _ job: ParamJob, firstTry: Bool) {
        if firstTry {
            job.tries = 1
            job.firstSentAt = now
        } else {
            job.tries += 1
        }
        job.sentAt = now
        job.lastSeq = send(MavMessages.paramRequestRead(targetSystem: v.sysid, targetComponent: v.compid, name: job.names[job.index]))
        logTx("PARAM_REQUEST_READ", job.lastSeq)
    }

    private func currentParamJob(_ name: String) -> ParamJob? {
        paramJobs.first { $0.names[$0.index] == name }
    }

    private func trimmed(_ s: String?) -> String {
        guard let s else { return "" }
        return String(s.prefix { $0 != "\u{0}" })
    }

    private func onParamValue(_ v: Vehicle, _ m: MAVLinkMessage) {
        let name = trimmed(m.string("param_id"))
        guard let job = currentParamJob(name) else { return }
        paramJobs.removeAll { $0 === job }
        logRx("PARAM_VALUE", job.lastSeq, job.firstSentAt, "ok")
        let type = int(m, "param_type")
        let value = Self.decodeParam(v.autopilot, type, m.float("param_value") ?? 0)
        job.op.complete(.ok(ParamReading(name: name, value: value, type: type)), now: now)
    }

    private func onParamError(_ m: MAVLinkMessage) {
        let ts = int(m, "target_system")
        if ts != 0 && ts != Self.gcsSysid { return }
        let name = trimmed(m.string("param_id"))
        guard let job = currentParamJob(name) else { return }
        let code = int(m, "error")
        logRx("PARAM_ERROR", job.lastSeq, job.firstSentAt, "error_\(code)")
        if job.index + 1 < job.names.count {
            job.index += 1
            guard let v = vehicle else { return }
            sendParamRequest(v, job, firstTry: true)
        } else {
            paramJobs.removeAll { $0 === job }
            job.op.complete(.refused("param_error", ["param_error": .int(code)]), now: now)
        }
    }

    // MARK: mission upload

    /// Uploads a mission with the mission protocol: MISSION_COUNT, the vehicle's requests, MISSION_ITEM_INT
    /// replies, ending on MISSION_ACK. ArduPilot gets a home placeholder at sequence 0 and requests with
    /// MISSION_REQUEST; PX4 requests with MISSION_REQUEST_INT. Both are answered.
    public func uploadMission(_ items: [MavMissionItem], home: HomePoint?, now: Int64) -> MavOp<Void> {
        self.now = now
        let op = MavOp<Void>()
        guard let v = vehicle else { return notConnected(op) }
        guard let wire = MavMessages.missionItems(autopilot: v.autopilot, home: home, items: items, targetSystem: v.sysid, targetComponent: v.compid) else {
            op.complete(.refused("home_required"), now: now)
            return op
        }
        if wire.isEmpty {
            op.complete(.refused("empty_mission"), now: now)
            return op
        }
        if let old = upload {
            upload = nil
            old.op.complete(.refused("superseded"), now: now)
        }
        let job = UploadJob(op: op, items: wire)
        upload = job
        sendMissionCount(v, job, first: true)
        return op
    }

    private func sendMissionCount(_ v: Vehicle, _ job: UploadJob, first: Bool) {
        if first {
            job.tries = 1
            job.firstSentAt = now
        } else {
            job.tries += 1
        }
        job.sentAt = now
        job.lastSeq = send(MavMessages.missionCount(targetSystem: v.sysid, targetComponent: v.compid, count: job.items.count))
        logTx("MISSION_COUNT", job.lastSeq)
    }

    private func onMissionRequest(seq: Int, missionType: Int, targetSystem: Int, name: String) {
        guard let job = upload else { return }
        if missionType != 0 || (targetSystem != 0 && targetSystem != Self.gcsSysid) { return }
        if seq < 0 || seq >= job.items.count { return }
        logRx(name, job.lastSeq, job.firstSentAt, "seq_requested")
        job.active = true
        job.lastActivityAt = now
        if seq > job.maxSent { job.maxSent = seq }
        let itemSeq = send(job.items[seq])
        job.lastSeq = itemSeq
        logTx("MISSION_ITEM_INT", itemSeq)
    }

    private func onMissionAck(_ m: MAVLinkMessage) {
        guard let job = upload else { return }
        if int(m, "mission_type") != 0 { return }
        let ts = int(m, "target_system")
        if ts != 0 && ts != Self.gcsSysid { return }
        let type = int(m, "type")
        if type == Self.missionAccepted {
            // An accepted ack before the last item was asked for does not end the upload.
            if job.maxSent != job.items.count - 1 { return }
            upload = nil
            logRx("MISSION_ACK", job.lastSeq, job.firstSentAt, "accepted")
            job.op.complete(.ok(()), now: now)
        } else {
            upload = nil
            logRx("MISSION_ACK", job.lastSeq, job.firstSentAt, "error_\(type)")
            job.op.complete(.refused("mission_refused", ["mission_result": .int(type)]), now: now)
        }
    }

    // MARK: telemetry

    private func onMissionCurrent(_ m: MAVLinkMessage) {
        missionCurrentSeq = int(m, "seq")
        missionTotal = int(m, "total")
    }

    private func onPosition(_ m: MAVLinkMessage) {
        // ArduPilot reports 0, 0 until it has a position: that is no position.
        let lat = int(m, "lat")
        let lon = int(m, "lon")
        if lat == 0 && lon == 0 { return }
        latE7 = lat
        lonE7 = lon
        relAltMm = int(m, "relative_alt")
        let hdg = int(m, "hdg")
        if hdg != Self.uint16Unknown { headingCdeg = hdg }
        positionAtMs = now
    }

    private func onSysStatus(_ m: MAVLinkMessage) {
        let volt = int(m, "voltage_battery")
        if volt != Self.uint16Unknown { voltageMv = volt }
        let pct = int(m, "battery_remaining")
        if (0...100).contains(pct) {
            batteryPct = pct
            batteryAtMs = now
        }
    }

    private func onBattery(_ m: MAVLinkMessage) {
        // Only the first battery counts; a second pack must not hide a low main battery.
        if int(m, "id") != 0 { return }
        let pct = int(m, "battery_remaining")
        if (0...100).contains(pct) {
            batteryPct = pct
            batteryAtMs = now
        }
    }

    private func onGps(_ m: MAVLinkMessage) {
        gpsFix = int(m, "fix_type")
        let sats = int(m, "satellites_visible")
        if sats != Self.uint8Unknown { satellites = sats }
        gpsAtMs = now
    }

    private func onExtendedState(_ m: MAVLinkMessage) {
        let state: String
        switch int(m, "landed_state") {
        case 1: state = "on_ground"
        case 2: state = "in_air"
        case 3: state = "takeoff"
        case 4: state = "landing"
        default: return
        }
        landed = state
        landedAtMs = now
    }

    private func onHome(_ m: MAVLinkMessage) {
        home = homeOf(m)
    }

    private func homeOf(_ m: MAVLinkMessage) -> HomePosition {
        HomePosition(latE7: int(m, "latitude"), lonE7: int(m, "longitude"), altMm: int(m, "altitude"))
    }

    private func onStatusText(_ m: MAVLinkMessage) {
        texts.append(StatusText(severity: int(m, "severity"), text: trimmed(m.string("text"))))
        while texts.count > config.statusTextCap { texts.removeFirst() }
    }

    // MARK: reporting

    private func judgeCommanded() -> Bool? {
        guard let hb = lastHeartbeat, let commanded = commandedRole else { return nil }
        let role = MavModes.lookup(hb.autopilot, hb.customMode).role
        if role == commanded { return true }
        if commanded == .mission && role == .takeoff { return true }
        if commanded == .mission && role == .return {
            // The mission's own final return item: ArduPilot stays in AUTO, PX4 switches to its return mode.
            if let seq = missionCurrentSeq, let total = missionTotal, total > 0, seq == total - 1 { return true }
        }
        return false
    }

    private func commandedNow() -> Bool? {
        if pendingModeCommands > 0 { return frozenCommanded }
        if provisionalCommanded { return true }
        return judgeCommanded()
    }

    private func linkUp() -> Bool { controlLink && now - lastPacketAt < config.linkLossMs }

    private func checkLink() {
        let up = linkUp()
        if up != reportedLinkUp {
            reportedLinkUp = up
            linkListener?(up)
        }
    }

    /// Whether packets of the vehicle are arriving (the last one is younger than the link-loss time).
    public func isLinkUp(now: Int64) -> Bool {
        self.now = now
        return linkUp()
    }

    /// The raw telemetry at `now`.
    public func snapshot(now: Int64) -> MavSnapshot {
        self.now = now
        let v = vehicle
        var mode: ModeInfo?
        if let v, let hb = lastHeartbeat { mode = MavModes.lookup(v.autopilot, hb.customMode) }
        var s = MavSnapshot()
        s.linkUp = linkUp()
        s.controlLink = controlLink
        s.sysid = v?.sysid
        s.compid = v?.compid
        s.autopilot = v?.autopilot
        s.armed = armed
        s.mode = mode?.name
        s.role = mode?.role
        s.commanded = commandedNow()
        s.latE7 = latE7
        s.lonE7 = lonE7
        s.relAltMm = relAltMm
        s.headingCdeg = headingCdeg
        s.positionAtMs = positionAtMs
        s.batteryPct = batteryPct
        s.batteryAtMs = batteryAtMs
        s.voltageMv = voltageMv
        s.gpsFix = gpsFix
        s.satellites = satellites
        s.gpsAtMs = gpsAtMs
        s.landed = landed
        s.landedAtMs = landedAtMs
        s.missionItem = missionItem()
        s.home = home
        return s
    }

    private func missionItem() -> Int? {
        guard let seq = missionCurrentSeq, let v = vehicle else { return nil }
        // ArduPilot counts its home placeholder as item 0.
        let item = v.autopilot == .ardupilot ? seq - 1 : seq
        return item >= 0 ? item : nil
    }

    /// Test hook: sets the role the phone last commanded, as if that command had been accepted.
    func forceCommandedRole(_ role: ModeRole) {
        commandedRole = role
    }

    // MARK: time

    /// Runs everything that is due at `now`: heartbeats, retries and timeouts.
    public func advance(now: Int64) {
        self.now = now
        if let deadline = connectDeadline, now >= deadline {
            connectDeadline = nil
            connectOp?.complete(.timeout, now: now)
        }
        if heartbeating && now >= nextHeartbeatAt {
            sendHeartbeat()
            nextHeartbeatAt += config.heartbeatMs
            if nextHeartbeatAt <= now { nextHeartbeatAt = now + config.heartbeatMs }
        }
        advanceCommand()
        advanceParams()
        advanceUpload()
        checkLink()
    }

    private func advanceCommand() {
        guard let f = inflight else { return }
        if now - f.sentAt < config.retryMs { return }
        if f.tries < config.tries {
            f.tries += 1
            Diag.d(DiagEvent.retry, [
                "what": .string(f.req.label), "attempt": .int(f.tries),
                "delay_ms": .int(Int(config.retryMs)), "reason": "no_ack",
            ])
            sendCommand(f)
        } else {
            finishInflight(.timeout)
        }
    }

    private func advanceParams() {
        if paramJobs.isEmpty { return }
        guard let v = vehicle else { return }
        for job in paramJobs {
            if now - job.sentAt < config.retryMs { continue }
            if job.tries < config.tries {
                Diag.d(DiagEvent.retry, [
                    "what": "param_read", "attempt": .int(job.tries + 1),
                    "delay_ms": .int(Int(config.retryMs)), "reason": "no_reply",
                ])
                sendParamRequest(v, job, firstTry: false)
            } else if job.index + 1 < job.names.count {
                job.index += 1
                sendParamRequest(v, job, firstTry: true)
            } else {
                paramJobs.removeAll { $0 === job }
                job.op.complete(.timeout, now: now)
            }
        }
    }

    private func advanceUpload() {
        guard let job = upload, let v = vehicle else { return }
        if job.active {
            if now - job.lastActivityAt >= config.missionIdleMs {
                upload = nil
                job.op.complete(.timeout, now: now)
            }
            return
        }
        if now - job.sentAt < config.retryMs { return }
        if job.tries < config.tries {
            Diag.d(DiagEvent.retry, [
                "what": "mission_count", "attempt": .int(job.tries + 1),
                "delay_ms": .int(Int(config.retryMs)), "reason": "no_request",
            ])
            sendMissionCount(v, job, first: false)
        } else {
            upload = nil
            job.op.complete(.timeout, now: now)
        }
    }

    /// The earliest time at which `advance` has something to do, or nil when nothing is pending.
    public func nextDeadline() -> Int64? {
        var best: Int64?
        func consider(_ t: Int64?) {
            if let t, best == nil || t < best! { best = t }
        }
        consider(connectDeadline)
        if heartbeating { consider(nextHeartbeatAt) }
        if let f = inflight { consider(f.sentAt + config.retryMs) }
        for job in paramJobs { consider(job.sentAt + config.retryMs) }
        if let u = upload { consider(u.active ? u.lastActivityAt + config.missionIdleMs : u.sentAt + config.retryMs) }
        if reportedLinkUp { consider(lastPacketAt + config.linkLossMs) }
        return best
    }

    // MARK: output and diagnostics

    private func send(_ message: MAVLinkMessage) -> Int {
        let seq = outSeq
        outSeq = (outSeq + 1) & 0xFF
        if let bytes = MAVLinkCodec.encode(message, systemID: UInt8(Self.gcsSysid), componentID: UInt8(Self.gcsCompid), sequence: UInt8(seq)) {
            // A send that fails is a lost packet: the retries and the link-loss timer deal with it.
            transmit(bytes)
        }
        return seq
    }

    private func logTx(_ name: String, _ seq: Int) {
        Diag.d(DiagEvent.droneTx, ["drone": .string(droneId), "proto": "mavlink", "cmd": .string(name), "seq": .int(seq)])
    }

    private func logRx(_ name: String, _ seq: Int, _ sentAt: Int64, _ result: String) {
        let latency = Int(now - sentAt)
        Diag.d(DiagEvent.droneRx, [
            "drone": .string(droneId), "proto": "mavlink", "msg": .string(name), "seq": .int(seq),
            "latency_ms": .int(latency), "result": .string(result),
        ])
    }

    private func resultName(_ result: Int) -> String {
        switch result {
        case 0: return "accepted"
        case 1: return "temporarily_rejected"
        case 2: return "denied"
        case 3: return "unsupported"
        case 4: return "failed"
        case 5: return "in_progress"
        case 6: return "cancelled"
        default: return "result_\(result)"
        }
    }

    /// Decodes a PARAM_VALUE. PX4 sends integers byte-wise in the float's bits; ArduPilot sends every value as a
    /// float, a C cast of the integer (https://mavlink.io/en/services/parameter.html).
    public static func decodeParam(_ autopilot: Autopilot, _ type: Int, _ value: Float) -> Double {
        if autopilot == .ardupilot || type == paramTypeReal32 { return Double(value) }
        let bits = value.bitPattern
        switch type {
        case 1: return Double(bits & 0xFF)
        case 2: return Double(Int8(truncatingIfNeeded: bits))
        case 3: return Double(bits & 0xFFFF)
        case 4: return Double(Int16(truncatingIfNeeded: bits))
        case 5: return Double(bits)
        case 6: return Double(Int32(bitPattern: bits))
        default: return Double.nan
        }
    }
}
