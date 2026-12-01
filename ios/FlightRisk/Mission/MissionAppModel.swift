import Combine
import DroneLinks
import Foundation
import MissionCore
import MissionUI

/// What the user decided about a match, so the app can resume its search pipeline.
enum SearchSignal: Equatable {
    case notThem(droneId: String)
    case found(droneId: String)
}

/// The mission screens' controller over the `MissionRunner` (plan section 4). It owns what the runner state does not
/// carry: the drones the user added, the width, depth and height of the area, the anchor and the cap switch. It
/// supplies `MissionInputs` and `DroneInfo` to `MissionUiMapper` and sends every action to the runner. It never
/// decides a safety rule: the preflight, the floor bounds and Land all stay in the mission core.
///
/// Owner rules: the height cap is on for every new mission. Turning it off shows a warning only (the screen does that)
/// and passes `capAck` to the runner; nothing else is asked. Land all is enabled by the runner's own rule, never by
/// this class, and it never waits behind another action.
@MainActor
final class MissionAppModel: ObservableObject, MissionController {
    @Published private(set) var ui: MissionUiState
    /// The plan as the contract's `fleet_plan`, for the plan canvas. Nil until a plan is accepted.
    @Published private(set) var fleetPlan: DroneLinks.FleetPlanPayload?

    /// Called when the user answers a match, so the search pipeline can go on.
    var onSearchSignal: ((SearchSignal) -> Void)?

    let runner: MissionRunner
    let frames: MissionFrames
    private let settings: MissionSettings
    private let profiles: DroneProfileStore
    private let linker: DroneLinker
    private let bearings: PhoneBearings
    private let exporter: LogExporter?
    private let nowMs: () -> Int64
    private let newMissionId: () -> String

    private var registered: [DroneProfile]
    private var inputs: MissionInputs
    private var lowered: Set<String> = []
    private var connecting: Set<String> = []
    private var anchor: PlanAnchor?
    private var missionId: String
    private var capAckShown = false
    private var startedAtMs: Int64 = 0
    private var endedAtMs: Int64 = 0
    private var cached = MissionState()
    private var cachedProblems: [String: [PreflightProblem]] = [:]
    private var cachedLand: [String: LandStatus] = [:]
    private var chain: Task<Void, Never>?
    private var observer: Task<Void, Never>?
    private var poller: Task<Void, Never>?
    private var shutDown = false

    init(
        runner: MissionRunner,
        frames: MissionFrames,
        settings: MissionSettings,
        profiles: DroneProfileStore,
        linker: DroneLinker,
        bearings: PhoneBearings,
        exporter: LogExporter?,
        nowMs: @escaping () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) },
        newMissionId: @escaping () -> String = { UUID().uuidString }
    ) {
        self.runner = runner
        self.frames = frames
        self.settings = settings
        self.profiles = profiles
        self.linker = linker
        self.bearings = bearings
        self.exporter = exporter
        self.nowMs = nowMs
        self.newMissionId = newMissionId
        registered = profiles.load()
        missionId = newMissionId()
        var start = MissionInputs()
        start.phoneMode = settings.phoneMode
        start.capWarningHidden = settings.capWarningHidden
        inputs = start
        ui = MissionUiState(phoneMode: start.phoneMode)
        rebuild()
        observer = Task { [weak self] in
            guard let self else { return }
            for await state in await runner.stateUpdates() {
                if Task.isCancelled { return }
                await self.refresh(state)
            }
        }
        poller = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 300_000_000)
                await self?.refresh(nil)
            }
        }
    }

    // MARK: Observation

    /// Reads the runner's state, problems and land results and rebuilds the screens.
    func refresh(_ known: MissionState? = nil) async {
        if shutDown { return }
        let state: MissionState
        if let known { state = known } else { state = await runner.state }
        cached = state
        cachedProblems = await runner.problems
        cachedLand = await runner.landResults
        if state.phase == .done && endedAtMs == 0 { endedAtMs = nowMs() }
        rebuild()
    }

    private func rebuild() {
        let live = frames.liveDrones()
        let capAvailable = registered.contains { $0.type == .mavlink }
        var x = inputs
        x.info = Dictionary(uniqueKeysWithValues: registered.map {
            ($0.id, DroneInfo(name: $0.name, iconKey: $0.type.iconKey, profile: $0.type.profile, videoLive: live.contains($0.id)))
        })
        x.capAvailable = capAvailable
        let end = endedAtMs > 0 ? endedAtMs : nowMs()
        x.durationS = startedAtMs > 0 ? max(0, (end - startedAtMs) / 1000) : 0
        x.flownPct = inputs.coveragePct
        let base = MissionUiMapper.build(state: cached, problems: cachedProblems, landResults: cachedLand, inputs: x)
        let rows = registered.enumerated().map { index, profile -> DroneRowUi in
            let drone = cached.drone(profile.id)
            return DroneRowUi(
                id: profile.id, number: index + 1, name: profile.name, iconKey: profile.type.iconKey,
                linked: drone?.linkUp == true, batteryPct: drone?.snapshot.batteryPct, videoLive: live.contains(profile.id))
        }
        // Before a flight the screen follows the user's own step, so Back works from Check, and a failed check (the
        // mission falls back to PLANNED) keeps showing the Check screen.
        let beforeFlight = [.idle, .planned, .checking, .ready].contains(cached.phase)
        var built = base
        built.drones = rows
        built.step = beforeFlight ? inputs.userStep : base.step
        built.cap = CapUi(available: capAvailable, on: inputs.capOn, warningHidden: inputs.capWarningHidden)
        built.canFly = base.canFly && !live.isEmpty
        if built != ui { ui = built }
    }

    // MARK: Ordering

    /// Runs `operation` after every earlier one, so the actions of the screens never overtake each other. Land all and
    /// End do not use it: they go straight to the runner.
    private func enqueue(_ operation: @escaping @MainActor () async -> Void) {
        let previous = chain
        chain = Task { @MainActor in
            await previous?.value
            await operation()
        }
    }

    /// Returns once every queued action finished. For tests.
    func settled() async {
        await chain?.value
        await refresh(nil)
    }

    // MARK: Mode and drones

    func setPhoneMode(_ phone: Bool) {
        settings.phoneMode = phone
        inputs.phoneMode = phone
        rebuild()
    }

    func addTello() {
        add(.tello, name: "Tello", address: "")
    }

    func addMavlink(host: String) {
        let text = host.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty, !registered.contains(where: { $0.address == text }) else { return }
        let count = registered.filter { $0.type == .mavlink }.count
        guard count < PhoneParams.maxMavlinkDrones else { return }
        add(.mavlink, name: "Drone \(count + 1)", address: text)
    }

    private func add(_ type: DroneType, name: String, address: String) {
        registered.append(DroneProfile(id: "drone-\(registered.count + 1)", type: type, name: name, address: address))
        profiles.save(registered)
        rebuild()
    }

    func connect(id: String) {
        guard let profile = registered.first(where: { $0.id == id }), !connecting.contains(id) else { return }
        connecting.insert(id)
        let port = mavlinkVideoPort(registered.filter { $0.type == .mavlink }.firstIndex(of: profile) ?? 0)
        Task { @MainActor in
            let ok = await linker.connect(runner: runner, profile: profile, videoPort: port)
            if !ok { Diag.e(DiagEvent.refusal, ["what": "connect_failed", "drone": .string(id)]) }
            connecting.remove(id)
            await refresh(nil)
        }
    }

    // MARK: Plan

    func next() {
        inputs.userStep = .plan
        rebuild()
        enqueue { [self] in _ = await replan() }
    }

    func back() {
        inputs.userStep = inputs.userStep == .check ? .plan : .drones
        rebuild()
    }

    func setWidth(_ m: Int) { trySize(width: m, depth: inputs.depthM, height: inputs.heightM) }
    func setDepth(_ m: Int) { trySize(width: inputs.widthM, depth: m, height: inputs.heightM) }
    func setHeight(_ m: Int) { trySize(width: inputs.widthM, depth: inputs.depthM, height: m) }

    /// Takes new area values only when the planner accepts them (for example, a height above the limit is refused).
    private func trySize(width: Int, depth: Int, height: Int) {
        let before = inputs
        inputs.widthM = width
        inputs.depthM = depth
        inputs.heightM = height
        rebuild()
        enqueue { [self] in
            if await replan() == nil, canPlanNow() {
                inputs.widthM = before.widthM
                inputs.depthM = before.depthM
                inputs.heightM = before.heightM
                rebuild()
            }
        }
    }

    func setDirection() {
        enqueue { [self] in
            let heading = await bearings.headingDeg()
            let spot = await bearings.position() ?? firstMavlinkPosition()
            let needsAnchor = registered.contains { $0.type == .mavlink }
            if needsAnchor && spot == nil { return }
            anchor = spot.flatMap { try? PlanAnchor(lat: $0.lat, lon: $0.lon, headingDeg: heading) }
            inputs.directionSet = true
            rebuild()
            _ = await replan()
        }
    }

    private func firstMavlinkPosition() -> Spot? {
        for profile in registered where profile.type == .mavlink {
            if let snap = cached.drone(profile.id)?.snapshot, let lat = snap.latE7, let lon = snap.lonE7 {
                return Spot(lat: Double(lat) / 1e7, lon: Double(lon) / 1e7)
            }
        }
        return nil
    }

    func setTargetSet(_ set: Bool) {
        guard inputs.targetSet != set else { return }
        inputs.targetSet = set
        rebuild()
    }

    private func canPlanNow() -> Bool {
        guard let first = linkedProfiles().first else { return false }
        return first.type == .tello || anchor != nil
    }

    /// One plan flies one kind of drone: the kind of the first linked drone.
    private func linkedProfiles() -> [DroneProfile] {
        let linked = registered.filter { cached.drone($0.id)?.linkUp == true }
        guard let kind = linked.first?.type else { return [] }
        return linked.filter { $0.type == kind }
    }

    private func capCm(_ profile: String) -> Int {
        if case .num(let value)? = PhoneParams.rowsById[AltitudeLimit.capId]?.defaults[profile] { return Int(value) }
        return 12_000
    }

    private func airframeMaxCm(_ profile: String, capOn: Bool) -> Int? {
        let row = PhoneParams.rowsById[AltitudeLimit.airframeMaxId]
        var known: Int?
        if case .num(let value)? = row?.defaults[profile] { known = Int(value) }
        if known != nil || capOn { return known }
        // The cap is off for a drone with no known airframe maximum: the registry's highest allowed value limits it.
        return (row?.bounds[profile] ?? nil).map { Int($0.hi) }
    }

    /// Plans the mission for the linked drones and gives it to the runner. Returns the plan, or nil when none.
    private func replan() async -> MissionPlan? {
        let linked = linkedProfiles()
        guard let first = linked.first else { return nil }
        let profile = first.type.profile
        let capOn = first.type == .mavlink ? inputs.capOn : true
        let airframe = airframeMaxCm(profile, capOn: capOn)
        let limit = AltitudeCapPolicy.limitCm(capOn: capOn, capCm: capCm(profile), airframeMaxCm: airframe)
        let ids = linked.map(\.id)
        let request: MissionPlanRequest
        if first.type == .tello {
            request = MissionPlanRequest(profile: profile, droneIds: ids, altitudeLimitCm: limit)
        } else {
            guard let at = anchor else { return nil }
            request = MissionPlanRequest(
                profile: profile, droneIds: ids, altitudeLimitCm: limit, anchor: at,
                areaM: AreaM(widthM: Double(inputs.widthM), depthM: Double(inputs.depthM)), heightCm: inputs.heightM * 100)
        }
        let plan: MissionPlan
        do {
            plan = try MissionPlanner.plan(request)
        } catch {
            Diag.e(DiagEvent.refusal, ["what": "plan_refused", "error": .string(String(describing: error))])
            return nil
        }
        let setup = MissionSetup(
            mission: missionId, altitudeLimitCm: limit, capOn: capOn, capAck: capAcknowledged, airframeMaxCm: airframe)
        let planned = await runner.plan(plan, setup: setup)
        await refresh(nil)
        guard planned.accepted else { return nil }
        fleetPlan = planned.fleetPlan
        inputs.coveragePct = plan.scale.coverageFraction.map { min(100, max(0, Int(($0 * 100).rounded()))) }
        rebuild()
        return plan
    }

    /// True once the cap-off warning was shown for this mission or the user chose "Never show this again".
    private var capAcknowledged: Bool { capAckShown || settings.capWarningHidden }

    // MARK: Check

    func check() {
        enqueue { [self] in
            guard await replan() != nil else { return }
            inputs.userStep = .check
            rebuild()
            await runner.check()
            await refresh(nil)
        }
    }

    func lowerFloor(id: String, pct: Int) {
        enqueue { [self] in
            // The screen asked for the confirmation; the runner holds the bounds and refuses anything below them.
            let decision = await runner.setFloor(id: id, pct: pct, confirmed: true)
            guard decision.change.result == .ok else { return }
            lowered.insert(id)
            await runner.check()
            await refresh(nil)
        }
    }

    func setCapOn(_ on: Bool) {
        inputs.capOn = on
        // The screen shows the warning in the same action (or the user hid it): the runner may plan without the cap.
        if !on { capAckShown = true }
        rebuild()
        enqueue { [self] in
            guard await replan() != nil else { return }
            await runner.check()
            await refresh(nil)
        }
    }

    func neverShowCapWarning() {
        settings.capWarningHidden = true
        inputs.capWarningHidden = true
        capAckShown = true
        rebuild()
    }

    // MARK: Fly

    func fly() {
        enqueue { [self] in
            if let problem = await runner.fly(targetSet: inputs.targetSet) {
                Diag.e(DiagEvent.refusal, ["what": "fly_refused", "code": .string(problem.code)])
                return
            }
            await refresh(nil)
            if cached.phase == .flying {
                startedAtMs = nowMs()
                endedAtMs = 0
                inputs.finds = []
                rebuild()
            }
        }
    }

    func endAll() {
        Task { @MainActor in
            await runner.endAll()
            await refresh(nil)
        }
    }

    /// Land all goes straight to the runner: no queue, no search or mission state in front of it.
    func landAll() {
        Task { @MainActor in
            await runner.landAll()
            await refresh(nil)
        }
    }

    /// The search pipeline found a possible match in the video of `droneId`. The mission core holds that drone (R9).
    func matchAlert(droneId: String, score: Float, latE7: Int?, lonE7: Int?) {
        let pm = min(1000, max(0, Int((Double(score) * 1000 + 0.5).rounded(.down))))
        Task { @MainActor in
            await runner.matchAlert(id: droneId, scorePm: pm, latE7: latE7, lonE7: lonE7)
            await refresh(nil)
        }
    }

    func notThem(id: String) {
        Task { @MainActor in
            await runner.notThem(id: id)
            await refresh(nil)
        }
        onSearchSignal?(.notThem(droneId: id))
    }

    func found(id: String) {
        Task { @MainActor in
            let snap = await runner.state.drone(id)?.snapshot
            let lat = snap?.latE7
            let lon = snap?.lonE7
            await runner.found(id: id, latE7: lat, lonE7: lon)
            let url = (lat != nil && lon != nil) ? "https://maps.apple.com/?ll=\(Double(lat!) / 1e7),\(Double(lon!) / 1e7)" : ""
            inputs.finds.append(FindUi(label: "Find \(inputs.finds.count + 1)", mapUrl: url))
            await refresh(nil)
        }
        onSearchSignal?(.found(droneId: id))
    }

    // MARK: Done

    func exportLog() {
        enqueue { [self] in
            await runner.flushLog()
            exporter?.export()
        }
    }

    func newMission() {
        enqueue { [self] in
            for id in lowered {
                let profile = registered.first { $0.id == id }?.type.profile ?? PhoneParams.profileGeneric
                await runner.setFloor(id: id, pct: BatteryRules.defaultFloorPct(profile: profile), confirmed: false)
            }
            lowered = []
            missionId = newMissionId()
            capAckShown = false
            startedAtMs = 0
            endedAtMs = 0
            inputs.userStep = .plan
            inputs.capOn = true
            inputs.finds = []
            inputs.coveragePct = nil
            rebuild()
            _ = await replan()
        }
    }

    // MARK: Lifecycle

    /// The newest picture of every live drone, for the search pipeline's drone attribution.
    var liveDrones: Set<String> { frames.liveDrones() }

    /// The app went to the background (`S-LIFECYCLE`): iOS may suspend or end it before any terminate callback, so
    /// every Tello in flight lands now. Waits for the answers, bounded. The mission itself is kept.
    func appBackgrounded(landTimeoutMs: Int64 = 3_000) async {
        if shutDown { return }
        await runner.appStopAndWait(timeoutMs: landTimeoutMs)
        await runner.flushLog()
    }

    /// The app is going away (`S-LIFECYCLE`): every Tello in flight lands, the log is written, then the sockets close.
    /// MAVLink drones are left to their own failsafe once the heartbeats stop.
    func shutdown(landTimeoutMs: Int64 = 3_000) async {
        if shutDown { return }
        // The land commands run in tasks of their own: wait for their answers, bounded, before the sockets close.
        await runner.appStopAndWait(timeoutMs: landTimeoutMs)
        await runner.flushLog()
        shutDown = true
        observer?.cancel()
        poller?.cancel()
        frames.close()
        await runner.close()
    }
}
