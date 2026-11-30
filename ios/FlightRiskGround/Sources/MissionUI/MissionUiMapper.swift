import DroneLinks
import Foundation
import MissionCore

/// What the app knows about a drone beyond the runner state. `profile` is the registry profile its adapter declared.
public struct DroneInfo: Equatable, Sendable {
    public var name: String
    public var iconKey: String
    public var profile: String
    public var videoLive: Bool

    public init(name: String, iconKey: String, profile: String, videoLive: Bool = false) {
        self.name = name; self.iconKey = iconKey; self.profile = profile; self.videoLive = videoLive
    }
}

/// Screen-held inputs the runner state does not carry.
public struct MissionInputs: Equatable, Sendable {
    public var phoneMode = true
    public var userStep: MissionStep = .drones
    public var widthM = 20
    public var depthM = 20
    public var heightM = 10
    public var directionSet = false
    public var coveragePct: Int?
    public var targetSet = false
    public var capAvailable = false
    public var capOn = true
    public var capWarningHidden = false
    public var info: [String: DroneInfo] = [:]
    public var durationS: Int64 = 0
    public var flownPct: Int?
    public var finds: [FindUi] = []

    public init() {}
}

/// Builds `MissionUiState` from the runner's state, problems and land results. Pure, so tests need no runner.
public enum MissionUiMapper {
    public static func step(phase: MissionPhase, userStep: MissionStep) -> MissionStep {
        switch phase {
        case .flying, .returning, .landingAll: return .fly
        case .done: return .done
        case .checking, .ready: return .check
        case .idle, .planned: return userStep == .plan ? .plan : .drones
        }
    }

    public static func build(
        state: MissionState,
        problems: [String: [PreflightProblem]],
        landResults: [String: LandStatus],
        inputs: MissionInputs
    ) -> MissionUiState {
        let numbered = state.drones.enumerated().map { (number: $0.offset + 1, drone: $0.element) }
        func nameOf(_ n: Int, _ d: MissionDrone) -> String { inputs.info[d.id]?.name ?? MissionText.droneName(n) }
        let drones = numbered.map { n, d in
            DroneRowUi(id: d.id, number: n, name: nameOf(n, d), iconKey: inputs.info[d.id]?.iconKey ?? "",
                       linked: d.linkUp, batteryPct: d.snapshot.batteryPct, videoLive: inputs.info[d.id]?.videoLive ?? false)
        }
        let planned = numbered.filter { $0.drone.plan != nil }
        let checks = planned.map { n, d -> CheckRowUi in
            let profile = inputs.info[d.id]?.profile
            let critical = profile.map { BatteryRules.criticalPct(profile: $0) } ?? 15
            let reasons = (problems[d.id] ?? []).map { MissionText.problemText($0, number: n) }
            var passed = reasons.isEmpty
            if case .ready = d.state {} else { passed = false }
            return CheckRowUi(
                id: d.id, number: n, name: nameOf(n, d), passed: passed, reasons: reasons,
                floorPct: d.plan?.floorPct ?? 0,
                minFloorPct: BatteryRules.lowestFloorPct(criticalPct: d.plan?.criticalPct ?? critical),
                maxFloorPct: profile.map { BatteryRules.highestFloorPct(profile: $0) } ?? 100)
        }
        let flying = planned.filter { if case .landed = $0.drone.state { return false } else { return true } }
        let tiles = (flying.isEmpty ? planned : flying).map { n, d in
            TileUi(id: d.id, number: n, name: nameOf(n, d), batteryPct: d.snapshot.batteryPct,
                   stateText: MissionText.stateText(d.state))
        }
        let holding = numbered.first { if case .holding = $0.drone.state { return true } else { return false } }
        let canFly = state.phase == .ready && !checks.isEmpty && checks.allSatisfy(\.passed) && inputs.targetSet
        let lines = numbered.filter { landResults[$0.drone.id] != nil }
            .map { MissionText.landResult(name: nameOf($0.number, $0.drone), status: landResults[$0.drone.id]) }
        return MissionUiState(
            phoneMode: inputs.phoneMode,
            step: step(phase: state.phase, userStep: inputs.userStep),
            drones: drones,
            plan: PlanUi(widthM: inputs.widthM, depthM: inputs.depthM, heightM: inputs.heightM,
                         coveragePct: inputs.coveragePct, directionSet: inputs.directionSet),
            checks: checks,
            cap: CapUi(available: inputs.capAvailable, on: inputs.capOn, warningHidden: inputs.capWarningHidden),
            canCheck: inputs.directionSet && state.drones.contains { $0.linkUp },
            canFly: canFly,
            tiles: tiles,
            alert: holding.map { AlertUi(droneId: $0.drone.id, number: $0.number) },
            done: DoneUi(durationS: inputs.durationS, coveragePct: inputs.flownPct, finds: inputs.finds),
            landAll: LandAllUi(enabled: landAllEnabled(state), resultLines: lines))
    }
}
