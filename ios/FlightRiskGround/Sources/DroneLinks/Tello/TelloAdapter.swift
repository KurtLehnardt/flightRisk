import Foundation
import MissionCore
import Network

/// Where the Tello is. `host` is a parameter so the E2E fake and the tests run on 127.0.0.1 or 10.0.2.2.
/// A local port of 0 takes any free port, which the tests use.
public struct TelloConfig: Sendable {
    public var host: String
    public var commandPort: Int
    /// The local port the state stream arrives on.
    public var statePort: Int
    /// The local port the raw H.264 stream arrives on.
    public var videoPort: Int

    public init(
        host: String,
        commandPort: Int = PhoneParams.telloCommandPort,
        statePort: Int = PhoneParams.telloStatePort,
        videoPort: Int = PhoneParams.telloVideoPort
    ) {
        self.host = host
        self.commandPort = commandPort
        self.statePort = statePort
        self.videoPort = videoPort
    }
}

/// One Tello move of the room plan. `direction` is `forward`, `back`, `left`, `right`, `up` or `down`.
public struct TelloMove: Equatable, Sendable {
    public let direction: String
    public let distanceCm: Int

    public init(_ direction: String, _ distanceCm: Int) {
        self.direction = direction
        self.distanceCm = distanceCm
    }
}

/// The route the Tello adapter flies: the moves in order and the plan-frame point the drone takes off from (the
/// origin of its own frame by default). `homeXCm` and `homeYCm` are where the way back ends.
public struct TelloMoves: DroneRoute, Equatable {
    public let moves: [TelloMove]
    public let homeXCm: Int
    public let homeYCm: Int
    /// The ceiling the slot move may not climb past (`envelope.ceiling_cm` of the plan).
    public let ceilingCm: Int

    public init(_ moves: [TelloMove], homeXCm: Int = 0, homeYCm: Int = 0, ceilingCm: Int = TelloParams.defaultCeilingCm()) {
        self.moves = moves
        self.homeXCm = homeXCm
        self.homeYCm = homeYCm
        self.ceilingCm = ceilingCm
    }
}

/// A value read and written under a lock.
final class Locked<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: T

    init(_ value: T) { stored = value }

    var value: T {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }

    @discardableResult
    func update<R>(_ body: (inout T) -> R) -> R {
        lock.lock()
        defer { lock.unlock() }
        return body(&stored)
    }
}

/// A mutual exclusion lock for async code: waiters queue in order and nothing blocks a thread.
final class AsyncMutex: @unchecked Sendable {
    private let lock = NSLock()
    private var held = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    var isLocked: Bool {
        lock.lock(); defer { lock.unlock() }
        return held
    }

    func withLock<T>(_ body: () async throws -> T) async rethrows -> T {
        await acquire()
        defer { release() }
        return try await body()
    }

    private func acquire() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            if held {
                waiters.append(continuation)
                lock.unlock()
            } else {
                held = true
                lock.unlock()
                continuation.resume()
            }
        }
    }

    private func release() {
        lock.lock()
        if waiters.isEmpty {
            held = false
            lock.unlock()
        } else {
            let next = waiters.removeFirst()
            lock.unlock()
            next.resume()
        }
    }
}

/// The Tello adapter (spec section 5.2): the SDK text protocol over UDP, the guards of `TelloGuards`, the state
/// stream, the keepalive and the link watch. It reports the reducer's events through `emit`, which may be called
/// from any thread. It runs one flight operation at a time plus a land, which pre-empts it.
///
/// Every channel is opened with parameters from `networkParameters`, which is the drone network seam on a phone.
/// Every command and reply is logged through the diagnostics facade at debug level, by command and reply name
/// only: arguments (distances) and coordinates never reach a message.
public final class TelloAdapter: @unchecked Sendable {
    public let id: String
    private let config: TelloConfig
    private let emit: @Sendable (Event) -> Void
    private let params: TelloParams
    private let networkParameters: @Sendable () -> NWParameters
    private let clock: MavClock
    private let tickMs: Int64
    private let settlePollMs: Int64

    private let commandMutex = AsyncMutex()
    private let landMutex = AsyncMutex()
    private let txSeq = Locked(0)

    private let commandChannel = Locked<TelloUdpChannel?>(nil)
    private let stateChannel = Locked<TelloUdpChannel?>(nil)
    private let videoChannel = Locked<TelloUdpChannel?>(nil)
    private let replies = Locked<[String]>([])
    private let tickTask = Locked<Task<Void, Never>?>(nil)
    private let opTask = Locked<Task<Void, Never>?>(nil)
    private let laneTask = Locked<Task<Void, Never>?>(nil)

    private let connected = Locked(false)
    private let lastSentAtMs = Locked<Int64>(0)
    private let lastPacketAtMs = Locked<Int64>(0)
    private let linkUp = Locked(false)
    private let lastTelemetryAtMs = Locked<Int64>(0)

    // Flight bookkeeping.
    private let flying = Locked(false)
    private let landedOk = Locked(false)
    private let paused = Locked(false)
    private let stopMoves = Locked(false)
    private let flightRefusals = Locked(0)
    private let route = Locked(TelloMoves([]))
    private let nextMove = Locked(0)
    private let xCm = Locked(0)
    private let yCm = Locked(0)

    private let readings = Locked<[StateReading]>([])
    private let heightCm = Locked<Int?>(nil)
    private let batteryPct = Locked<Int?>(nil)
    private let tempHighC = Locked<Int?>(nil)
    private let lastTelemetry = Locked<TelemetryKey?>(nil)
    private let overflowResets = Locked(0)

    private struct TelemetryKey: Equatable {
        let flying: Bool
        let height: Int?
        let battery: Int?
        let x: Int
        let y: Int
        let move: Int
    }

    public init(
        id: String,
        config: TelloConfig,
        emit: @escaping @Sendable (Event) -> Void,
        params: TelloParams = TelloParams.fromRegistry(),
        networkParameters: @escaping @Sendable () -> NWParameters = { DroneNetwork.udpParameters() },
        clock: MavClock = SystemMavClock(),
        tickMs: Int64 = 100,
        settlePollMs: Int64 = 20
    ) {
        self.id = id
        self.config = config
        self.emit = emit
        self.params = params
        self.networkParameters = networkParameters
        self.clock = clock
        self.tickMs = tickMs
        self.settlePollMs = settlePollMs
    }

    /// The local port the state stream listens on once connected (differs from the config only for port 0).
    public var localStatePort: Int { stateChannel.value?.localPort ?? -1 }

    /// The local port the video stream listens on once `startVideo` ran.
    public var localVideoPort: Int { videoChannel.value?.localPort ?? -1 }

    /// The raw video NAL assembler's drop counter, for tests and the diagnostics screen.
    public var videoOverflowResets: Int { overflowResets.value }

    private var now: Int64 { clock.nowMs() }

    // MARK: Connection

    /// Opens the channels, enters SDK mode and starts the state reader, the keepalive and the link watch.
    public func connect() async -> Bool {
        if connected.value { return true }
        guard
            let command = TelloUdpChannel.connect(host: config.host, port: config.commandPort, parameters: networkParameters(), label: "tello-command"),
            let state = TelloUdpChannel.listen(port: config.statePort, parameters: networkParameters(), label: "tello-state")
        else {
            Diag.e(DiagEvent.error, ["drone": .string(id), "what": "connect"])
            closeChannels()
            return false
        }
        commandChannel.value = command
        stateChannel.value = state
        command.start { [weak self] data, source in self?.onCommandDatagram(data, source) }
        state.start { [weak self] data, source in self?.onStateDatagram(data, source) }
        let reply = try? await commandMutex.withLock { try await exchange("command", timeoutMs: params.commandReplyTimeoutMs) }
        if !TelloGuards.isOk(reply ?? nil) {
            closeChannels()
            return false
        }
        connected.value = true
        lastPacketAtMs.value = now
        tickTask.value = Task { [self] in await tickLoop() }
        return true
    }

    /// Turns the video stream on (`streamon`).
    public func startStream() async -> Bool {
        let reply = try? await commandMutex.withLock { try await exchange("streamon", timeoutMs: params.commandReplyTimeoutMs) }
        return TelloGuards.isOk(reply ?? nil)
    }

    /// Receives the raw H.264 stream and hands each complete NAL unit, with its start code, to `onNal`. The
    /// sender must be the Tello's host; anything else is ignored. Decoding is VideoToolbox's job, elsewhere.
    @discardableResult
    public func startVideo(onNal: @escaping @Sendable (Data) -> Void) -> Bool {
        guard let channel = TelloUdpChannel.listen(port: config.videoPort, parameters: networkParameters(), label: "tello-video") else {
            return false
        }
        videoChannel.value = channel
        let assembler = Locked(NalAssembler())
        channel.start { [weak self] data, source in
            guard let self, self.fromHost(source) else { return }
            let (units, resets) = assembler.update { a -> ([Data], Int) in (a.push(data), a.overflowResets) }
            self.overflowResets.value = resets
            units.forEach(onNal)
        }
        return true
    }

    /// Stops every loop and closes every channel.
    public func close() {
        connected.value = false
        [tickTask.value, opTask.value, laneTask.value].forEach { $0?.cancel() }
        closeChannels()
    }

    private func closeChannels() {
        [commandChannel.value, stateChannel.value, videoChannel.value].forEach { $0?.close() }
        commandChannel.value = nil
        stateChannel.value = nil
        videoChannel.value = nil
    }

    /// The board temperature (`temph` of the state packet, degrees C), or nil until the drone has reported one.
    public var boardTempHighC: Int? { tempHighC.value }

    /// Sends `emergency` at once, without waiting for the command channel. Only for a flyaway or entanglement.
    @discardableResult
    public func emergency() -> Bool { sendRaw("emergency") }

    // MARK: Commands from the reducer

    /// Starts `command` and returns its task. Results arrive as events.
    @discardableResult
    public func submit(_ command: Command) -> Task<Void, Never> {
        precondition(command.droneId == nil || command.droneId == id, "Command for another drone")
        switch command {
        case .land:
            return launchLand()
        case .lanes(_, let planRoute):
            return Task { self.storeLanes(planRoute.payload) }
        case .takeoff(_, let slotCm):
            return launchOp(.takeoff) { try await self.takeoff(slotCm: slotCm) }
        case .startLanes:
            return launchLanes()
        case .hold:
            return Task { self.paused.value = true; self.result(.hold, .ok) }
        case .resume:
            return Task { self.paused.value = false; self.result(.resume, .ok) }
        case .returnHome:
            return launchReturn()
        case .runPreflight, .upload, .log:
            return Task {
                Diag.d(DiagEvent.refusal, ["drone": .string(self.id), "cmd": "unsupported", "reason": "not_tello"])
            }
        }
    }

    private func result(_ cmd: ResultCommand, _ outcome: CommandOutcome) {
        emit(.commandResult(id: id, cmd: cmd, outcome: outcome))
    }

    private func storeLanes(_ raw: any DroneRoute) {
        guard let moves = raw as? TelloMoves, moves.moves.allSatisfy(validMove) else {
            Diag.e(DiagEvent.refusal, ["drone": .string(id), "cmd": "lanes", "reason": "bad_route"])
            result(.lanes, .refused)
            return
        }
        route.value = moves
        nextMove.value = 0
        xCm.value = moves.homeXCm
        yCm.value = moves.homeYCm
        result(.lanes, .ok)
    }

    private func validMove(_ move: TelloMove) -> Bool {
        Self.directions.contains(move.direction) && (params.moveMinCm...params.moveMaxCm).contains(move.distanceCm)
    }

    private func launchOp(_ cmd: ResultCommand, _ block: @escaping @Sendable () async throws -> CommandOutcome) -> Task<Void, Never> {
        let task = Task { [self] in
            do {
                result(cmd, try await block())
            } catch {
                // A cancelled operation (a land pre-empted it) reports nothing.
            }
        }
        opTask.value = task
        return task
    }

    private func launchLanes() -> Task<Void, Never> {
        stopMoves.value = false
        let task = Task { [self] in
            do {
                guard let outcome = try await flyLanes() else { return }
                result(.startLanes, outcome)
            } catch {
                // Cancelled by a land.
            }
        }
        laneTask.value = task
        return task
    }

    private func launchReturn() -> Task<Void, Never> {
        stopMoves.value = true
        let pending = laneTask.value
        let task = Task { [self] in
            // The move in the air finishes, so the dead-reckoned position stays right.
            await pending?.value
            do {
                result(.returnHome, try await returnHome())
            } catch {
                // Cancelled by a land.
            }
        }
        opTask.value = task
        return task
    }

    private func launchLand() -> Task<Void, Never> {
        let running = [opTask.value, laneTask.value]
        return Task { [self] in
            for task in running {
                task?.cancel()
                await task?.value
            }
            let outcome = (try? await land()) ?? .refused
            result(.land, outcome)
        }
    }

    // MARK: Operations

    private func takeoff(slotCm: Int) async throws -> CommandOutcome {
        flightRefusals.value = 0
        landedOk.value = false
        let sentAt = now
        let reply = try await commandMutex.withLock { try await exchange("takeoff", timeoutMs: params.takeoffReplyTimeoutMs) }
        let replyAt = now
        switch TelloGuards.takeoffReply(reply: reply, replyAfterMs: replyAt - sentAt, lateMs: params.takeoffLateMs) {
        case .land(let reason):
            if TelloGuards.isOk(reply) { flying.value = true }
            return try await guardLand(reason, "takeoff")
        case .settle:
            flying.value = true
        }
        var since = replyAt
        var retriesDone = 0
        while true {
            guard let settled = try await awaitSettled(since: since) else { return try await guardLand("unsettled", "takeoff") }
            let move = TelloGuards.slotMove(
                h: settled.h, tof: settled.tof, slotCm: slotCm, ceilingCm: route.value.ceilingCm,
                minMoveCm: params.moveMinCm, maxMoveCm: params.moveMaxCm, clearanceCm: params.descentClearanceCm,
                tofOutOfRangeCm: params.tofOutOfRangeCm
            )
            switch move {
            case .none:
                return .ok
            case .land(let reason):
                return try await guardLand(reason, "slot")
            case .move(let direction, let distance):
                let moveReply = try await commandMutex.withLock {
                    try await exchange("\(direction) \(distance)", timeoutMs: params.commandReplyTimeoutMs)
                }
                if TelloGuards.isOk(moveReply) { return .ok }
                guard let moveReply else { return try await guardLand("no_reply", "slot", .timeout) }
                let verdict = TelloGuards.refusal(
                    reply: moveReply, step: .slot, retriesDone: retriesDone, flightRefusalsBefore: flightRefusals.value,
                    refusalRetries: params.refusalRetries, refusalsPerFlight: params.refusalsPerFlight,
                    refusalHoldMs: params.refusalHoldMs
                )
                flightRefusals.value = verdict.flightRefusals
                switch verdict {
                case .land(let reason, _):
                    return try await guardLand(reason, "slot")
                case .retry(let holdMs, _):
                    Diag.d(DiagEvent.retry, [
                        "what": "slot_move", "attempt": .int(retriesDone + 1), "delay_ms": .int(Int(holdMs)),
                        "reason": "transient_refusal",
                    ])
                    try await Task.sleep(nanoseconds: UInt64(holdMs) * 1_000_000)
                    retriesDone += 1
                    since = now
                }
            }
        }
    }

    private func awaitSettled(since: Int64) async throws -> (h: Int, tof: Int?)? {
        let settle = params.settle
        while true {
            try Task.checkCancellation()
            switch TelloGuards.settle(settle, sinceMs: since, nowMs: now, packets: readings.value) {
            case .settled(let h, let tof): return (h, tof)
            case .land: return nil
            case .wait: try await Task.sleep(nanoseconds: UInt64(settlePollMs) * 1_000_000)
            }
        }
    }

    /// Flies the stored moves from the next one on. Nil when `stopMoves` ended it early.
    private func flyLanes() async throws -> CommandOutcome? {
        while nextMove.value < route.value.moves.count {
            while paused.value && !stopMoves.value { try await Task.sleep(nanoseconds: UInt64(settlePollMs) * 1_000_000) }
            if stopMoves.value { return nil }
            let move = route.value.moves[nextMove.value]
            let reply = try await commandMutex.withLock {
                try await exchange("\(move.direction) \(move.distanceCm)", timeoutMs: params.commandReplyTimeoutMs)
            }
            if TelloGuards.isOk(reply) {
                applyMove(move.direction, move.distanceCm)
                nextMove.update { $0 += 1 }
                continue
            }
            guard let reply else { return .timeout }
            let verdict = TelloGuards.refusal(
                reply: reply, step: .lane, retriesDone: 0, flightRefusalsBefore: flightRefusals.value,
                refusalRetries: params.refusalRetries, refusalsPerFlight: params.refusalsPerFlight,
                refusalHoldMs: params.refusalHoldMs
            )
            flightRefusals.value = verdict.flightRefusals
            return try await guardLand(landReason(verdict), "lane")
        }
        return .ok
    }

    private func returnHome() async throws -> CommandOutcome {
        let current = route.value
        let steps = TelloGuards.returnMoves(
            xCm: xCm.value, yCm: yCm.value, homeXCm: current.homeXCm, homeYCm: current.homeYCm,
            minMoveCm: params.moveMinCm, maxMoveCm: params.moveMaxCm
        )
        for step in steps {
            switch step {
            case .land:
                return try await land()
            case .move(let direction, let distance):
                let reply = try await commandMutex.withLock {
                    try await exchange("\(direction) \(distance)", timeoutMs: params.commandReplyTimeoutMs)
                }
                if TelloGuards.isOk(reply) {
                    applyMove(direction, distance)
                    continue
                }
                guard let reply else { return try await guardLand("no_reply", "return", .timeout) }
                let verdict = TelloGuards.refusal(
                    reply: reply, step: .return, retriesDone: 0, flightRefusalsBefore: flightRefusals.value,
                    refusalRetries: params.refusalRetries, refusalsPerFlight: params.refusalsPerFlight,
                    refusalHoldMs: params.refusalHoldMs
                )
                flightRefusals.value = verdict.flightRefusals
                return try await guardLand(landReason(verdict), "return")
            }
        }
        return try await land()
    }

    private func landReason(_ verdict: RefusalDecision) -> String {
        if case .land(let reason, _) = verdict { return reason }
        return "refused"
    }

    /// A guard decided to land: log it, land, and end the operation as `outcome`.
    private func guardLand(_ reason: String, _ cmd: String, _ outcome: CommandOutcome = .refused) async throws -> CommandOutcome {
        Diag.e(DiagEvent.refusal, ["drone": .string(id), "cmd": .string(cmd), "reason": .string(reason)])
        _ = try await land()
        return outcome
    }

    /// `land` up to `landAttempts` times until `ok`. A land that already succeeded is not sent again.
    private func land() async throws -> CommandOutcome {
        try await landMutex.withLock {
            if landedOk.value { return .ok }
            var last: String?
            for _ in 0..<params.landAttempts {
                last = try await commandMutex.withLock { try await exchange("land", timeoutMs: params.commandReplyTimeoutMs) }
                if TelloGuards.isOk(last) {
                    landedOk.value = true
                    flying.value = false
                    return .ok
                }
            }
            return last == nil ? .timeout : .refused
        }
    }

    private func applyMove(_ direction: String, _ distanceCm: Int) {
        switch direction {
        case "right": xCm.update { $0 += distanceCm }
        case "left": xCm.update { $0 -= distanceCm }
        case "forward": yCm.update { $0 += distanceCm }
        case "back": yCm.update { $0 -= distanceCm }
        default: break
        }
    }

    // MARK: Wire

    /// Sends `command` and waits for `ok` or `error ...`. The caller holds `commandMutex`. Late answers to read
    /// commands and "unknown command" replies are skipped. Returns nil when nothing answered in time.
    private func exchange(_ command: String, timeoutMs: Int64) async throws -> String? {
        guard let channel = commandChannel.value else { return nil }
        let verb = String(command.prefix { $0 != " " })
        let seq = txSeq.update { $0 += 1; return $0 }
        replies.value = []
        let sentAt = now
        Diag.d(DiagEvent.droneTx, ["drone": .string(id), "proto": "tello", "cmd": .string(verb), "seq": .int(seq)])
        guard channel.send(Data(command.utf8)) else {
            Diag.e(DiagEvent.error, ["drone": .string(id), "what": "send"])
            return nil
        }
        lastSentAtMs.value = sentAt
        while true {
            try Task.checkCancellation()
            let remaining = timeoutMs - (now - sentAt)
            if remaining <= 0 { break }
            if let reply = replies.update({ $0.isEmpty ? nil : $0.removeFirst() }) {
                if TelloGuards.isStrayReply(reply) {
                    logRx("stray", seq, sentAt, "stray")
                    continue
                }
                let ok = TelloGuards.isOk(reply)
                let name = String(reply.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().prefix { $0 != " " }.prefix(Self.maxName))
                logRx(name, seq, sentAt, ok ? "ok" : "error")
                return reply.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            try await Task.sleep(nanoseconds: UInt64(min(remaining, Self.replyPollMs)) * 1_000_000)
        }
        logRx("none", seq, sentAt, "timeout")
        return nil
    }

    private func logRx(_ name: String, _ seq: Int, _ sentAt: Int64, _ result: String) {
        Diag.d(DiagEvent.droneRx, [
            "drone": .string(id), "proto": "tello", "msg": .string(name), "seq": .int(seq),
            "latency_ms": .int(Int(now - sentAt)), "result": .string(result),
        ])
    }

    /// Sends a command that gets no reply (`rc`, `emergency`), without taking the command channel.
    private func sendRaw(_ command: String) -> Bool {
        guard let channel = commandChannel.value else { return false }
        let seq = txSeq.update { $0 += 1; return $0 }
        Diag.d(DiagEvent.droneTx, [
            "drone": .string(id), "proto": "tello", "cmd": .string(String(command.prefix { $0 != " " })), "seq": .int(seq),
        ])
        let sent = channel.send(Data(command.utf8))
        if sent { lastSentAtMs.value = now } else { Diag.e(DiagEvent.error, ["drone": .string(id), "what": "send"]) }
        return sent
    }

    /// Whether a datagram came from the Tello. A source is checked only when the configured host is an address.
    private func fromHost(_ source: String?) -> Bool {
        guard IPv4Address(config.host) != nil || IPv6Address(config.host) != nil else { return true }
        guard let source else { return false }
        return TelloUdpChannel.normalize(source) == TelloUdpChannel.normalize(config.host)
    }

    private func onCommandDatagram(_ data: Data, _ source: String?) {
        guard fromHost(source) else { return }
        noteTraffic()
        let text = String(decoding: data, as: UTF8.self)
        replies.update { $0.append(text) }
    }

    private func onStateDatagram(_ data: Data, _ source: String?) {
        guard fromHost(source) else { return }
        let at = now
        noteTraffic()
        onState(String(decoding: data, as: UTF8.self), at)
    }

    private func onState(_ text: String, _ at: Int64) {
        var fields: [String: String] = [:]
        for part in text.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ";") {
            guard let colon = part.firstIndex(of: ":"), colon != part.startIndex else { continue }
            fields[String(part[..<colon])] = String(part[part.index(after: colon)...])
        }
        let h = fields["h"].flatMap { Int($0) }
        let tof = fields["tof"].flatMap { Int($0) }
        let bat = fields["bat"].flatMap { Int($0) }
        if let h {
            readings.update { list in
                list.append(StateReading(atMs: at, h: h, tof: tof))
                if list.count > Self.maxReadings { list.removeFirst(list.count - Self.maxReadings) }
            }
            heightCm.value = h
        }
        if let bat { batteryPct.value = bat }
        if let tempHigh = fields["temph"].flatMap({ Int($0) }) { tempHighC.value = tempHigh }
        telemetry(at, force: false)
    }

    /// A packet from the Tello arrived: the link is up, and the loss timer restarts.
    private func noteTraffic() {
        lastPacketAtMs.value = now
        let wasDown = linkUp.update { up -> Bool in
            let down = !up
            up = true
            return down
        }
        if wasDown { emit(.linkUp(id: id, kind: .tello)) }
    }

    private func telemetry(_ at: Int64, force: Bool) {
        let key = TelemetryKey(
            flying: flying.value, height: heightCm.value, battery: batteryPct.value,
            x: xCm.value, y: yCm.value, move: nextMove.value
        )
        let changed = lastTelemetry.update { last -> Bool in
            let differs = last != key
            last = key
            return differs
        }
        if !force && !changed { return }
        lastTelemetryAtMs.value = at
        var update = TelemetryUpdate()
        update.airborne = .set(key.flying)
        update.xCm = .set(key.x)
        update.yCm = .set(key.y)
        if let height = key.height { update.altCm = .set(height) }
        if let battery = key.battery {
            update.batteryPct = .set(battery)
            update.batteryAtMs = .set(at)
        }
        update.missionItem = .set(key.move)
        emit(.telemetry(id: id, update: update))
    }

    private func tickLoop() async {
        while !Task.isCancelled {
            do { try await Task.sleep(nanoseconds: UInt64(tickMs) * 1_000_000) } catch { return }
            let at = now
            if linkUp.value && at - lastPacketAtMs.value > params.linkLossMs {
                linkUp.value = false
                Diag.d(DiagEvent.linkLost, ["drone": .string(id)])
                emit(.linkDown(id: id))
            }
            if linkUp.value && at - lastTelemetryAtMs.value >= Self.telemetryRepeatMs { telemetry(at, force: true) }
            if TelloGuards.keepaliveDue(nowMs: at, lastSentMs: lastSentAtMs.value, intervalMs: params.keepaliveIntervalMs, busy: commandMutex.isLocked) {
                _ = sendRaw("rc 0 0 0 0")
            }
        }
    }

    private static let replyPollMs: Int64 = 5
    private static let maxReadings = 100
    private static let maxName = 24
    private static let telemetryRepeatMs: Int64 = 1_000
    private static let directions: Set<String> = ["forward", "back", "left", "right", "up", "down"]
}
