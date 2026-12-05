import Foundation

/// The five mission screens.
public enum MissionStep: Equatable, Sendable { case drones, plan, check, fly, done }

/// One row of the Drones screen. `iconKey` is the type icon the drone's adapter declared.
public struct DroneRowUi: Equatable, Sendable {
    public var id: String
    public var number: Int
    public var name: String
    public var iconKey: String
    public var linked: Bool
    public var batteryPct: Int?
    public var videoLive: Bool

    public init(id: String, number: Int, name: String, iconKey: String = "", linked: Bool, batteryPct: Int? = nil,
                videoLive: Bool = false) {
        self.id = id; self.number = number; self.name = name; self.iconKey = iconKey; self.linked = linked
        self.batteryPct = batteryPct; self.videoLive = videoLive
    }
}

public struct PlanUi: Equatable, Sendable {
    public var widthM: Int
    public var depthM: Int
    public var heightM: Int
    public var coveragePct: Int?
    public var directionSet: Bool

    public init(widthM: Int = 20, depthM: Int = 20, heightM: Int = 10, coveragePct: Int? = nil, directionSet: Bool = false) {
        self.widthM = widthM; self.depthM = depthM; self.heightM = heightM
        self.coveragePct = coveragePct; self.directionSet = directionSet
    }
}

/// One drone on the Check screen. The floor bounds come from the battery rules, not from the screen.
public struct CheckRowUi: Equatable, Sendable {
    public var id: String
    public var number: Int
    public var name: String
    public var passed: Bool
    public var reasons: [String]
    public var floorPct: Int
    public var minFloorPct: Int
    public var maxFloorPct: Int

    public init(id: String, number: Int, name: String, passed: Bool, reasons: [String] = [], floorPct: Int,
                minFloorPct: Int, maxFloorPct: Int) {
        self.id = id; self.number = number; self.name = name; self.passed = passed; self.reasons = reasons
        self.floorPct = floorPct; self.minFloorPct = minFloorPct; self.maxFloorPct = maxFloorPct
    }
}

/// The height cap row. `available` is false for drones that have no such cap on this screen.
public struct CapUi: Equatable, Sendable {
    public var available: Bool
    public var on: Bool
    public var warningHidden: Bool

    public init(available: Bool = false, on: Bool = true, warningHidden: Bool = false) {
        self.available = available; self.on = on; self.warningHidden = warningHidden
    }
}

public struct TileUi: Equatable, Sendable {
    public var id: String
    public var number: Int
    public var name: String
    public var batteryPct: Int?
    public var stateText: String

    public init(id: String, number: Int, name: String, batteryPct: Int? = nil, stateText: String) {
        self.id = id; self.number = number; self.name = name; self.batteryPct = batteryPct; self.stateText = stateText
    }
}

public struct AlertUi: Equatable, Sendable {
    public var droneId: String
    public var number: Int

    public init(droneId: String, number: Int) { self.droneId = droneId; self.number = number }
}

public struct FindUi: Equatable, Sendable {
    public var label: String
    public var mapUrl: String

    public init(label: String, mapUrl: String) { self.label = label; self.mapUrl = mapUrl }
}

public struct DoneUi: Equatable, Sendable {
    public var durationS: Int64
    public var coveragePct: Int?
    public var finds: [FindUi]

    public init(durationS: Int64 = 0, coveragePct: Int? = nil, finds: [FindUi] = []) {
        self.durationS = durationS; self.coveragePct = coveragePct; self.finds = finds
    }
}

/// Land all: enabled by the runner's rule alone, with a result line per drone.
public struct LandAllUi: Equatable, Sendable {
    public var enabled: Bool
    public var resultLines: [String]

    public init(enabled: Bool = false, resultLines: [String] = []) { self.enabled = enabled; self.resultLines = resultLines }
}

/// Everything the five screens draw. The mapper builds it from the runner state; a fake can build it directly.
public struct MissionUiState: Equatable, Sendable {
    public var phoneMode: Bool
    public var step: MissionStep
    public var drones: [DroneRowUi]
    public var plan: PlanUi
    public var checks: [CheckRowUi]
    public var cap: CapUi
    public var canCheck: Bool
    public var canFly: Bool
    public var tiles: [TileUi]
    public var alert: AlertUi?
    public var done: DoneUi
    public var landAll: LandAllUi

    public init(phoneMode: Bool = true, step: MissionStep = .drones, drones: [DroneRowUi] = [], plan: PlanUi = PlanUi(),
                checks: [CheckRowUi] = [], cap: CapUi = CapUi(), canCheck: Bool = false, canFly: Bool = false,
                tiles: [TileUi] = [], alert: AlertUi? = nil, done: DoneUi = DoneUi(), landAll: LandAllUi = LandAllUi()) {
        self.phoneMode = phoneMode; self.step = step; self.drones = drones; self.plan = plan; self.checks = checks
        self.cap = cap; self.canCheck = canCheck; self.canFly = canFly; self.tiles = tiles; self.alert = alert
        self.done = done; self.landAll = landAll
    }

    public var canNext: Bool { drones.contains { $0.linked } }
}

/// The actions the screens send. I3 implements it over the mission runner; tests use a recording fake.
@MainActor
public protocol MissionController: ObservableObject {
    var ui: MissionUiState { get }

    func setPhoneMode(_ phone: Bool)
    func addTello()
    func addMavlink(host: String)
    func connect(id: String)
    func next()
    func back()
    func setWidth(_ m: Int)
    func setDepth(_ m: Int)
    func setHeight(_ m: Int)
    func setDirection()
    func check()
    /// Called after the user confirmed lowering the floor. The controller re-checks the bounds.
    func lowerFloor(id: String, pct: Int)
    func setCapOn(_ on: Bool)
    func neverShowCapWarning()
    func fly()
    func endAll()
    func landAll()
    func notThem(id: String)
    func found(id: String)
    func exportLog()
    func newMission()
}
