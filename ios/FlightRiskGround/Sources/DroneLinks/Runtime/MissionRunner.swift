import Foundation
import MissionCore
import Network

/// Receives each H.264 NAL unit of a drone's video, without a start code. Called from a network thread.
public typealias VideoSink = @Sendable (_ droneId: String, _ nal: Data, _ atMs: Int64) -> Void

/// The result of Land all for one drone, as the Ground tab's LAND ALL shows it.
public enum LandStatus: String, Equatable, Sendable {
    case sent
    case acknowledged
    case noAnswer = "no_answer"
}

/// Why `MissionRunner.plan` did not take a plan, besides the reducer refusing it (`accepted` false, `refusal` nil).
public enum PlanRefusal: String, Equatable, Sendable {
    /// The altitude cap is off but the warning was neither shown nor suppressed (`MissionSetup.capAck`).
    case capWarningPending = "cap_warning_pending"
    /// A return floor is at or below the critical level, or above the registry's upper bound.
    case floorOutOfRange = "floor_out_of_range"
}

/// What `MissionRunner.plan` did: whether the reducer took the plan, and the contract `fleet_plan` payload.
public struct PlannedMission: Equatable, Sendable {
    public let accepted: Bool
    public let refusal: PlanRefusal?
    public let fleetPlan: FleetPlanPayload
}

/// The mission runner (spec section 2): it owns the clock, the adapters and the reducer. Every adapter report
/// becomes a reducer event, every command the reducer returns is executed through the adapters, and a `Tick` goes in
/// every `tickMs` (at most 100 ms).
///
/// Safety design. The runner is an actor, and no actor method ever waits for a drone: each command runs in a task of
/// its own and reports back as an event. Adapter reports come in on any thread and are queued in order; every
/// operator action first applies what is queued. So a pending command, a slow adapter or the search state can never
/// delay `landAll`, which runs the reducer at once and lets it send `Land` to every drone with a control link. A
/// command that fails never stops the commands after it. The adapters hold the rest of the contract: a land
/// pre-empts any other operation.
///
/// The runner lives at application scope, not in a screen. Call `close()` when the app is done with it: that stops
/// the heartbeats (the MAVLink GCS failsafe then acts) and closes every socket. Call `appStop()` first, on Android,
/// to land every Tello in flight.
public actor MissionRunner {
    /// The reducer wants a tick at least every 100 ms.
    public static let maxTickMs: Int64 = 100
    public static let defaultTickMs: Int64 = 50
    public static let liveVideoMs: Int64 = 2_000
    public static let defaultConnectTimeoutMs: Int64 = 10_000
    private static let telemetryRepeatMs: Int64 = 1_000

    private let networkParameters: @Sendable () -> NWParameters
    private let clock: MavClock
    private let tickMs: Int64
    private let video: VideoSink?
    private let log: RunnerLog
    private let inbox = EventInbox()
    private let lastNalAt = Locked<[String: Int64]>([:])

    private var current = initialState()
    private var tellos: [String: TelloAdapter] = [:]
    private var mavs: [String: MavDrone] = [:]
    private var videoChannels: [String: TelloUdpChannel] = [:]
    private var anchor: PlanAnchor?
    private var setup: MissionSetup?
    private var lastPlan: MissionPlan?
    private var floors: [String: Int] = [:]
    private var closed = false
    private var ticker: Task<Void, Never>?

    private var stateSubscribers: [UUID: AsyncStream<MissionState>.Continuation] = [:]
    private var problemTable: [String: [PreflightProblem]] = [:]
    private var landTable: [String: LandStatus] = [:]

    private final class MavDrone {
        let id: String
        let client: MavlinkClient
        var lastUpdate: TelemetryUpdate?
        var lastAt: Int64 = 0

        init(id: String, client: MavlinkClient) {
            self.id = id
            self.client = client
        }
    }

    public init(
        logStore: MissionLogStore? = nil,
        clock: MavClock = SystemMavClock(),
        tickMs: Int64 = MissionRunner.defaultTickMs,
        networkParameters: @escaping @Sendable () -> NWParameters = { DroneNetwork.udpParameters() },
        video: VideoSink? = nil
    ) {
        precondition((1...MissionRunner.maxTickMs).contains(tickMs), "The tick must be at most \(MissionRunner.maxTickMs) ms")
        self.log = RunnerLog(store: logStore)
        self.clock = clock
        self.tickMs = tickMs
        self.networkParameters = networkParameters
        self.video = video
        Task { [weak self] in await self?.startTicker() }
    }

    private func startTicker() {
        guard !closed, ticker == nil else { return }
        let period = UInt64(tickMs) * 1_000_000
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.tickOnce()
                try? await Task.sleep(nanoseconds: period)
            }
        }
    }

    // MARK: Observation

    /// The reducer's state.
    public var state: MissionState { current }

    /// Every new state, starting with the current one.
    public func stateUpdates() -> AsyncStream<MissionState> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<MissionState>.makeStream(bufferingPolicy: .bufferingNewest(1))
        continuation.yield(current)
        stateSubscribers[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeSubscriber(id) }
        }
        return stream
    }

    private func removeSubscriber(_ id: UUID) { stateSubscribers[id] = nil }

    /// Per drone, how the last Land all or land went.
    public var landResults: [String: LandStatus] { landTable }

    /// Per drone, the problems of its last preflight, with the numbers the UI words them with.
    public var problems: [String: [PreflightProblem]] { problemTable }

    /// True when any drone has a control link: the Land all button's enabled state. It never reads mission or search state.
    public var landAllEnabled: Bool { MissionCore.landAllEnabled(current) }

    // MARK: Drones

    /// Connects a Tello and turns its video on. Video goes to the `VideoSink`. Returns false when the Tello did not
    /// answer `command`. The adapter reports its link (`LinkUp` with the Tello's link kind), telemetry and command
    /// results as events.
    public func addTello(
        id: String, config: TelloConfig, params: TelloParams = TelloParams.fromRegistry(), settlePollMs: Int64 = 20
    ) async -> Bool {
        let adapter = TelloAdapter(
            id: id, config: config,
            emit: { [weak self] event in self?.post(Self.fixTelloTelemetry(event)) },
            params: params, networkParameters: networkParameters, clock: clock, settlePollMs: settlePollMs)
        tellos[id] = adapter
        guard await adapter.connect() else {
            tellos[id] = nil
            adapter.close()
            return false
        }
        adapter.startVideo { [weak self] nal in self?.onTelloNal(id, nal) }
        _ = await adapter.startStream()
        drain()
        return true
    }

    /// The local port a Tello's state stream listens on (the fake Tello of a test streams to it).
    public func telloStatePort(_ id: String) -> Int { tellos[id]?.localStatePort ?? -1 }

    /// The local port a Tello's raw video listens on.
    public func telloVideoPort(_ id: String) -> Int { tellos[id]?.localVideoPort ?? -1 }

    /// Connects a MAVLink drone over `transport`: waits for its heartbeat, then asks for its message streams. The
    /// client's link listener becomes `LinkUp` and `LinkDown`. On any failure the client is closed and nothing stays.
    public func addMavlink(
        id: String, transport: MavTransport, config: MavConfig = MavConfig(),
        connectTimeoutMs: Int64 = MissionRunner.defaultConnectTimeoutMs
    ) async -> MavOutcome<ConnectInfo> {
        let client = MavlinkClient(droneId: id, transport: transport, clock: clock, config: config) { [weak self] up in
            self?.post(up ? .linkUp(id: id, kind: .mavlink) : .linkDown(id: id))
        }
        mavs[id] = MavDrone(id: id, client: client)
        let result = await client.connect(timeoutMs: connectTimeoutMs)
        guard case .ok = result else {
            mavs[id] = nil
            client.close()
            return result
        }
        _ = await client.requestStreams()
        drain()
        return result
    }

    /// Receives a MAVLink drone's RTP/H.264 video on UDP `port` and passes its NAL units to the `VideoSink`.
    /// Returns the local port, or nil when it could not be bound.
    @discardableResult
    public func startMavlinkVideo(id: String, port: Int) -> Int? {
        guard let channel = TelloUdpChannel.listen(port: port, parameters: networkParameters(), label: "mavlink-video") else {
            return nil
        }
        let depacketizer = Locked(RtpH264Depacketizer())
        channel.start { [weak self] data, _ in
            guard let nal = depacketizer.update({ $0.push(data) }) else { return }
            self?.onNal(id, nal.nal)
        }
        videoChannels[id]?.close()
        videoChannels[id] = channel
        return channel.localPort
    }

    /// A drone's newest-frame age in milliseconds, or nil when none arrived.
    public func videoAgeMs(_ id: String) -> Int64? {
        lastNalAt.value[id].map { clock.nowMs() - $0 }
    }

    /// Drones whose newest video unit is younger than `liveVideoMs`.
    public func liveVideoDrones() -> Int {
        let now = clock.nowMs()
        return lastNalAt.value.values.filter { now - $0 <= Self.liveVideoMs }.count
    }

    private nonisolated func onTelloNal(_ id: String, _ nal: Data) {
        // The adapter hands units with their start code; the sink gets them without.
        onNal(id, NalUnits.stripStartCode(nal))
    }

    private nonisolated func onNal(_ id: String, _ nal: Data) {
        let now = clock.nowMs()
        lastNalAt.update { $0[id] = now }
        video?(id, nal, now)
    }

    // MARK: Operator actions

    /// Plans `plan` with `setup`. The reducer takes it only before a flight starts; `PlannedMission.accepted` says
    /// whether it did. The anchor of the plan frame is kept for placing MAVLink positions on the plan.
    public func plan(_ plan: MissionPlan, setup: MissionSetup) -> PlannedMission {
        drain()
        let fleet = RunnerPlan.fleetPlan(plan)
        if !setup.capOn && !setup.capAck {
            return PlannedMission(accepted: false, refusal: .capWarningPending, fleetPlan: fleet)
        }
        let profile = plan.profile
        let lowest = FloorPolicy.lowestPct(profile: profile)
        let highest = BatteryRules.highestFloorPct(profile: profile)
        if plan.drones.contains(where: { !(lowest...highest).contains(floors[$0.id] ?? BatteryRules.defaultFloorPct(profile: profile)) }) {
            return PlannedMission(accepted: false, refusal: .floorOutOfRange, fleetPlan: fleet)
        }
        let input = RunnerPlan.input(plan, setup: setup, floors: floors)
        let accepted = replan(input)
        if accepted {
            self.setup = setup
            lastPlan = plan
            anchor = plan.anchor
            problemTable = [:]
            if !setup.capOn {
                var data: [String: MissionLogValue] = ["text_version": .string(CapOffWarning.textVersion)]
                if let max = setup.airframeMaxCm { data["airframe_max_cm"] = .int(max) }
                log.append(MissionLogEntry(kind: "cap_ack", drone: nil, data: data))
            }
        }
        return PlannedMission(accepted: accepted, refusal: nil, fleetPlan: fleet)
    }

    private func replan(_ input: PlanInput) -> Bool {
        dispatch(.plan(input))
        return current.plan == input && current.phase == .planned
    }

    /// Changes one drone's return floor. Lowering needs `confirmed` (show `FloorDecision.confirmation` first) and may
    /// not go to the critical level or below. Raising needs no confirmation. When a plan is held and not in flight, it
    /// is planned again with the new floor, so the drones must be checked again.
    @discardableResult
    public func setFloor(id: String, pct: Int, confirmed: Bool) -> FloorDecision {
        drain()
        let profile = RunnerPlan.profileOf(current.drone(id)?.kind ?? lastKind)
        let from = floors[id] ?? BatteryRules.defaultFloorPct(profile: profile)
        let decision = FloorPolicy.decision(profile: profile, currentPct: from, requestedPct: pct, confirmed: confirmed)
        guard decision.change.result == .ok, pct != from else { return decision }
        floors[id] = pct
        log.append(MissionLogEntry(kind: "floor_change", drone: id, data: ["from_pct": .int(from), "to_pct": .int(pct)]))
        if let plan = lastPlan, let setup {
            _ = replan(RunnerPlan.input(plan, setup: setup, floors: floors))
        }
        return decision
    }

    /// The link kind a floor change assumes before any drone of that id registered: the planned profile's.
    private var lastKind: LinkKind { lastPlan.map { RunnerPlan.kindOf(profile: $0.profile) } ?? .mavlink }

    /// The return floor of a drone: the user's, or the registry default.
    public func floorPct(id: String) -> Int {
        let profile = RunnerPlan.profileOf(current.drone(id)?.kind ?? lastKind)
        return floors[id] ?? BatteryRules.defaultFloorPct(profile: profile)
    }

    /// Runs every planned drone's preflight.
    public func check() {
        drain()
        dispatch(.check)
    }

    /// Starts the flight. Fly needs a target photo and at least one drone with live video (spec section 5.4): the
    /// returned problem says which is missing, and nothing is sent then. Nil when the flight started or the reducer
    /// ignored it (it accepts Fly only in `READY`).
    public func fly(targetSet: Bool) -> PreflightProblem? {
        drain()
        if let problem = Preflight.videoProblem(liveVideoDrones: liveVideoDrones()) { return problem }
        dispatch(.fly(targetSet: targetSet))
        return nil
    }

    public func endAll() {
        drain()
        dispatch(.endAll)
    }

    /// Land all (R1): from any state and any screen. It runs the reducer now and reads neither the mission nor the
    /// search state: the reducer sends `Land` to every drone with a control link.
    public func landAll() {
        drain()
        landTable = [:]
        Diag.i(DiagEvent.missionLandAll, ["drones": .int(current.drones.filter(\.hasControlLink).count)])
        dispatch(.landAll)
    }

    public func landOne(id: String) {
        drain()
        dispatch(.landOne(id: id))
    }

    public func resume(id: String) {
        drain()
        dispatch(.resume(id: id))
    }

    /// A match from the search pipeline: the score times 1000, rounded half up. R9 holds the drone.
    public func matchAlert(id: String, scorePm: Int, latE7: Int?, lonE7: Int?) {
        drain()
        dispatch(.matchAlert(id: id, scorePm: scorePm, latE7: latE7, lonE7: lonE7))
    }

    public func notThem(id: String) {
        drain()
        dispatch(.notThem(id: id))
    }

    public func found(id: String, latE7: Int?, lonE7: Int?) {
        drain()
        dispatch(.found(id: id, latE7: latE7, lonE7: lonE7))
    }

    /// The app is going away (`S-LIFECYCLE`): every Tello in flight lands. MAVLink drones are left to their GCS failsafe.
    public func appStop() {
        drain()
        dispatch(.appStop)
    }

    /// `appStop()`, then waits until every Land it sent is acknowledged or answered with nothing, at most `timeoutMs`.
    /// Returns the drones whose Land had no answer yet when the wait ended (empty when all answered).
    @discardableResult
    public func appStopAndWait(timeoutMs: Int64 = 3_000) async -> [String] {
        appStop()
        let waiting = landTable.filter { $0.value == .sent }.map(\.key)
        let deadline = ContinuousClock.now + .milliseconds(timeoutMs)
        while true {
            drain()
            let open = waiting.filter { landTable[$0] == .sent }
            if open.isEmpty || closed || ContinuousClock.now >= deadline { return open.sorted() }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    /// Returns once every log line decided so far is written.
    public func flushLog() {
        drain()
        log.flush()
    }

    // MARK: The event loop

    /// Queues an adapter report. Any thread; never blocks on a drone.
    private nonisolated func post(_ event: Event) {
        inbox.push(event)
        Task { [weak self] in await self?.drain() }
    }

    /// Applies every queued adapter report, in order.
    private func drain() {
        for event in inbox.take() { dispatch(event) }
    }

    /// Applies `event` and executes the commands it yields.
    private func dispatch(_ event: Event) {
        if closed { return }
        noteResult(event)
        let before = current
        let result = step(before, event, nowMs: clock.nowMs())
        current = result.state
        if result.state != before { for continuation in stateSubscribers.values { continuation.yield(result.state) } }
        if let plan = result.state.plan, plan.mission != before.plan?.mission { log.open(plan.mission) }
        for command in result.commands { execute(command) }
    }

    private func noteResult(_ event: Event) {
        if case .commandResult(let id, .land, let outcome) = event {
            landTable[id] = outcome == .ok ? .acknowledged : .noAnswer
        }
    }

    private func tickOnce() {
        if closed { return }
        drain()
        dispatch(.tick)
        pollMavlink()
    }

    // MARK: Commands

    private func execute(_ command: Command) {
        guard let id = command.droneId else {
            if case .log(let entry) = command { log.append(entry) }
            return
        }
        if case .land = command { landTable[id] = .sent }
        if let tello = tellos[id] {
            executeTello(tello, command, id)
        } else if let mav = mavs[id] {
            Task { [weak self] in await self?.runMavlink(mav, command) }
        } else {
            Diag.e(DiagEvent.refusal, ["drone": .string(id), "reason": "no_adapter"])
        }
    }

    private func executeTello(_ adapter: TelloAdapter, _ command: Command, _ id: String) {
        switch command {
        case .runPreflight:
            preflightTello(id)
        case .lanes(_, let route):
            let moves = (route.payload as? DronePlan).map { RunnerPlan.telloMoves($0) }
            adapter.submit(.lanes(id: id, route: moves.map { PlanRoute($0) } ?? route))
        case .upload:
            post(.commandResult(id: id, cmd: .upload, outcome: .refused))
        default:
            adapter.submit(command)
        }
    }

    private func runMavlink(_ drone: MavDrone, _ command: Command) async {
        let client = drone.client
        let id = drone.id
        switch command {
        case .runPreflight:
            await preflightMavlink(drone)
        case .upload(_, let route):
            guard let plan = route.payload as? DronePlan else {
                post(.commandResult(id: id, cmd: .upload, outcome: .refused))
                return
            }
            report(id, .upload, await client.uploadMission(RunnerPlan.mavItems(plan), home: RunnerPlan.homePoint(plan)))
        case .takeoff: report(id, .takeoff, await client.start())
        case .hold: report(id, .hold, await client.hold())
        case .resume: report(id, .resume, await client.resume())
        case .returnHome: report(id, .returnHome, await client.returnHome())
        case .land: report(id, .land, await client.land())
        case .lanes: post(.commandResult(id: id, cmd: .lanes, outcome: .refused))
        case .startLanes: post(.commandResult(id: id, cmd: .startLanes, outcome: .refused))
        case .log: break
        }
    }

    /// The adapter's `MavOutcome` becomes the reducer's `CommandResult`.
    private func report<T>(_ id: String, _ cmd: ResultCommand, _ result: MavOutcome<T>) {
        post(.commandResult(id: id, cmd: cmd, outcome: result.outcome))
    }

    // MARK: Preflight

    private func planOf(_ id: String) -> (PlanInputDrone, MissionSetup)? {
        guard let drone = current.drone(id)?.plan, let setup else { return nil }
        return (drone, setup)
    }

    private func finishPreflight(_ id: String, _ problems: [PreflightProblem]) {
        problemTable[id] = problems
        post(.preflightResult(id: id, problems: problems.map(\.code)))
    }

    private func preflightTello(_ id: String) {
        guard let (drone, setup) = planOf(id) else { return finishPreflight(id, [.altitudeLimitUnknown]) }
        let temperature = tellos[id]?.boardTempHighC
        let input = PreflightInput(
            profile: PhoneParams.profileTello, floorPct: drone.floorPct, slotCm: drone.slotCm, ceilingCm: drone.ceilingCm,
            geofenceCm: drone.geofenceCm, altitudeLimitCm: setup.altitudeLimitCm, capOn: setup.capOn,
            fleetSize: current.plan?.drones.count ?? 1, batteryPct: current.drone(id)?.snapshot.batteryPct,
            boardTempHighC: temperature)
        var problems = Preflight.problems(input)
        // Fail closed: a Tello that has not reported its board temperature is not cleared to take off.
        if temperature == nil { problems.append(.temperatureUnknown) }
        finishPreflight(id, problems)
    }

    private func preflightMavlink(_ drone: MavDrone) async {
        let id = drone.id
        guard let (planned, setup) = planOf(id) else { return finishPreflight(id, [.altitudeLimitUnknown]) }
        let client = drone.client
        let snap = client.snapshot()
        let autopilot = snap.autopilot?.wire
        let home = (await client.requestHome()).value
        let values = await Self.readParams(client, Preflight.paramNames(autopilot: autopilot))
        var offset: (Int, Int)?
        if let home, let frame = anchor {
            let at = latLonToFrame(frame, lat: Double(home.latE7) / 1e7, lon: Double(home.lonE7) / 1e7)
            offset = (Self.roundHalfUp(Double(planned.homeXCm) - at.x), Self.roundHalfUp(Double(planned.homeYCm) - at.y))
        }
        let input = PreflightInput(
            profile: PhoneParams.profileGeneric, floorPct: planned.floorPct, slotCm: planned.slotCm,
            ceilingCm: planned.ceilingCm, geofenceCm: planned.geofenceCm, altitudeLimitCm: setup.altitudeLimitCm,
            capOn: setup.capOn, fleetSize: current.plan?.drones.count ?? 1, batteryPct: snap.batteryPct,
            gpsFixType: snap.gpsFix, satellites: snap.satellites, homeSet: home != nil, homeOffsetXCm: offset?.0,
            homeOffsetYCm: offset?.1, autopilot: autopilot, sysid: snap.sysid, readParam: { values[$0] })
        finishPreflight(id, Preflight.problems(input))
    }

    /// Reads `names` in parallel; a name the vehicle does not know (a renamed parameter) is simply absent.
    private static func readParams(_ client: MavlinkClient, _ names: [String]) async -> [String: Double] {
        await withTaskGroup(of: (String, Double)?.self) { group in
            for name in names {
                group.addTask {
                    guard let reading = (await client.readParam(name)).value else { return nil }
                    return (name, reading.value)
                }
            }
            var out: [String: Double] = [:]
            for await pair in group { if let pair { out[pair.0] = pair.1 } }
            return out
        }
    }

    private static func roundHalfUp(_ x: Double) -> Int { Int((x + 0.5).rounded(.down)) }

    // MARK: Telemetry

    /// A Tello's motors run exactly when it flies, so `armed` follows `airborne`, as spec section 4.6 says. The reducer
    /// declares touchdown only when the drone is both not airborne and not armed.
    private static func fixTelloTelemetry(_ event: Event) -> Event {
        guard case .telemetry(let id, var update) = event else { return event }
        guard case .set = update.airborne, case .keep = update.armed else { return event }
        update.armed = update.airborne
        return .telemetry(id: id, update: update)
    }

    private func pollMavlink() {
        let now = clock.nowMs()
        for drone in mavs.values {
            let snap = drone.client.snapshot()
            guard snap.linkUp else { continue }
            let update = Self.telemetryOf(snap, anchor: anchor)
            if update == drone.lastUpdate && now - drone.lastAt < Self.telemetryRepeatMs { continue }
            drone.lastUpdate = update
            drone.lastAt = now
            dispatch(.telemetry(id: drone.id, update: update))
        }
    }

    /// The reducer's telemetry of a MAVLink snapshot (spec section 4.6).
    static func telemetryOf(_ snap: MavSnapshot, anchor: PlanAnchor?) -> TelemetryUpdate {
        var out = TelemetrySnapshot()
        out.airborne = snap.landed.map { $0 != "on_ground" }
        out.armed = snap.armed
        if let anchor, let lat = snap.latE7, let lon = snap.lonE7 {
            let point = latLonToFrame(anchor, lat: Double(lat) / 1e7, lon: Double(lon) / 1e7)
            out.xCm = roundHalfUp(point.x)
            out.yCm = roundHalfUp(point.y)
        }
        out.altCm = snap.relAltMm.map { Int((Double($0) / 10).rounded(.down)) }
        out.batteryPct = snap.batteryPct
        out.batteryAtMs = snap.batteryAtMs
        out.mode = snap.mode
        out.commanded = snap.commanded
        out.missionItem = snap.missionItem
        out.latE7 = snap.latE7
        out.lonE7 = snap.lonE7
        return TelemetryUpdate(replacingWith: out)
    }

    // MARK: Shutdown

    /// Stops the ticker, the heartbeats and every socket, and writes the log.
    public func close() {
        if closed { return }
        drain()
        closed = true
        ticker?.cancel()
        for channel in videoChannels.values { channel.close() }
        videoChannels = [:]
        for tello in tellos.values { tello.close() }
        for drone in mavs.values { drone.client.close() }
        log.flush()
        for continuation in stateSubscribers.values { continuation.finish() }
        stateSubscribers = [:]
    }
}

/// Adapter reports waiting for the runner, in the order they arrived.
final class EventInbox: @unchecked Sendable {
    private let queue = Locked<[Event]>([])

    func push(_ event: Event) { queue.update { $0.append(event) } }

    func take() -> [Event] { queue.update { events in defer { events = [] }; return events } }
}

/// Annex B helpers.
enum NalUnits {
    /// `nal` without a leading 3 or 4 byte start code.
    static func stripStartCode(_ nal: Data) -> Data {
        let bytes = [UInt8](nal.prefix(4))
        if bytes.count == 4, bytes == [0, 0, 0, 1] { return Data(nal.dropFirst(4)) }
        if bytes.count >= 3, bytes[0] == 0, bytes[1] == 0, bytes[2] == 1 { return Data(nal.dropFirst(3)) }
        return nal
    }
}
