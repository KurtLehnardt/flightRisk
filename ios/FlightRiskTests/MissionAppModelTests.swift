import DroneLinks
import MissionCore
import MissionUI
import Network
import XCTest
@testable import FlightRisk

/// The mission controller over a real `MissionRunner` and a loopback fake Tello. No test touches a drone network.
@MainActor
final class MissionAppModelTests: XCTestCase {
    private var tello: MissionLoopbackTello!
    private var settings: MemoryMissionSettings!
    private var store: MemoryDroneProfileStore!
    private var bearings: FakeBearings!
    private var exporter: FakeExporter!
    private var frames: MissionFrames!
    private var root: URL!
    private var models: [MissionAppModel] = []

    override func setUp() {
        tello = MissionLoopbackTello()
        settings = MemoryMissionSettings()
        store = MemoryDroneProfileStore()
        bearings = FakeBearings()
        exporter = FakeExporter()
        frames = MissionFrames()
        root = FileManager.default.temporaryDirectory.appendingPathComponent("mission-model-\(UUID().uuidString)")
    }

    override func tearDown() {
        let all = models
        models = []
        let done = expectation(description: "closed")
        Task { @MainActor in
            for model in all { await model.shutdown(settleMs: 0) }
            done.fulfill()
        }
        wait(for: [done], timeout: 10)
        tello.close()
        try? FileManager.default.removeItem(at: root)
    }

    private func makeModel(linker: DroneLinker? = nil) -> MissionAppModel {
        let runner = MissionRunner(logStore: MissionLogStore(root: root), tickMs: 20, networkParameters: { NWParameters.udp }, video: frames.sink)
        let model = MissionAppModel(
            runner: runner, frames: frames, settings: settings, profiles: store, linker: linker ?? LoopbackLinker(tello),
            bearings: bearings, exporter: exporter)
        models.append(model)
        return model
    }

    private func until(_ what: String, _ model: MissionAppModel, timeout: TimeInterval = 15, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            await model.settled()
            if condition() { return }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTFail("Timed out waiting for \(what): step \(model.ui.step), drones \(model.ui.drones), checks \(model.ui.checks)")
    }

    private func connectedTello(_ model: MissionAppModel) async {
        model.addTello()
        model.connect(id: "drone-1")
        await until("tello linked with battery", model) { model.ui.drones.first?.linked == true && model.ui.drones.first?.batteryPct != nil }
    }

    private func readyToCheck(_ model: MissionAppModel) async {
        await connectedTello(model)
        model.next()
        await until("plan screen", model) { model.ui.step == .plan }
        model.setDirection()
        await until("direction set", model) { model.ui.canCheck }
        model.check()
        await until("check passes", model) { model.ui.step == .check && model.ui.checks.first?.passed == true }
    }

    // MARK: Drones

    func testAddingDronesSavesThemAndKeepsTheLimits() {
        let model = makeModel()
        model.addTello()
        model.addTello()
        XCTAssertEqual(model.ui.drones.map(\.name), ["Tello", "Tello"])
        XCTAssertEqual(store.profiles.count, 2)
        let second = makeModel()
        second.addMavlink(host: "  127.0.0.1:14550 ")
        second.addMavlink(host: "127.0.0.1:14550")
        XCTAssertEqual(second.ui.drones.filter { $0.name.hasPrefix("Drone") }.count, 1)
        for n in 2...6 { second.addMavlink(host: "127.0.0.1:\(14550 + n)") }
        XCTAssertEqual(store.profiles.filter { $0.type == .mavlink }.count, PhoneParams.maxMavlinkDrones)
    }

    func testSavedDronesComeBackAfterARestart() {
        makeModel().addTello()
        let again = makeModel()
        XCTAssertEqual(again.ui.drones.map(\.name), ["Tello"])
        XCTAssertFalse(again.ui.drones[0].linked)
    }

    func testTheModeIsSavedAndShown() {
        let model = makeModel()
        XCTAssertTrue(model.ui.phoneMode)
        model.setPhoneMode(false)
        XCTAssertFalse(model.ui.phoneMode)
        XCTAssertFalse(settings.phoneMode)
        XCTAssertFalse(makeModel().ui.phoneMode)
    }

    func testAFailedConnectLeavesTheDroneUnlinkedWithNoMessage() async {
        final class Refusing: DroneLinker {
            func connect(runner: MissionRunner, profile: DroneProfile, videoPort: Int) async -> Bool { false }
        }
        let model = makeModel(linker: Refusing())
        model.addTello()
        model.connect(id: "drone-1")
        await model.settled()
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertFalse(model.ui.drones[0].linked)
        XCTAssertFalse(model.ui.canNext)
    }

    func testTheTelloIsBuiltFromTheLoopbackAndLandAllIsEnabledWhileLinked() async {
        let model = makeModel()
        XCTAssertFalse(model.ui.landAll.enabled)
        await connectedTello(model)
        XCTAssertTrue(model.ui.canNext)
        XCTAssertTrue(model.ui.landAll.enabled)
        model.landAll()
        await until("land result", model) { !model.ui.landAll.resultLines.isEmpty }
        // The land packet travels over loopback UDP, so it can trail the result line by a moment.
        await until("land packet", model) { !tello.commands(startingWith: "land").isEmpty }
        XCTAssertFalse(tello.commands(startingWith: "land").isEmpty)
    }

    // MARK: Plan, check, fly

    func testAPlanTheCheckAndTheFloorGoThroughTheRunner() async {
        let model = makeModel()
        await readyToCheck(model)
        XCTAssertNotNil(model.fleetPlan)
        XCTAssertFalse(model.fleetPlan?.zones.isEmpty ?? true)
        XCTAssertEqual(model.ui.checks.count, 1)
        XCTAssertEqual(model.ui.checks[0].floorPct, 25)
        model.lowerFloor(id: "drone-1", pct: 20)
        await until("floor lowered", model) { model.ui.checks.first?.floorPct == 20 && model.ui.checks.first?.passed == true }
        model.lowerFloor(id: "drone-1", pct: 10)
        await model.settled()
        XCTAssertEqual(model.ui.checks[0].floorPct, 20, "a floor below the minimum is refused")
        model.back()
        XCTAssertEqual(model.ui.step, .plan)
    }

    func testFlyNeedsATargetAndLiveVideoOfTheDrone() async {
        let model = makeModel()
        await readyToCheck(model)
        XCTAssertFalse(model.ui.canFly)
        model.setTargetSet(true)
        await model.settled()
        XCTAssertFalse(model.ui.canFly, "no decoded picture yet")
        frames.ingest(id: "drone-1", image: MissionTestImage.make())
        await until("fly enabled", model) { model.ui.canFly }
        model.fly()
        await until("fly screen", model) { model.ui.step == .fly }
        XCTAssertEqual(model.ui.tiles.map(\.id), ["drone-1"])
    }

    func testTheAppStopLandsATelloInFlight() async {
        let model = makeModel()
        await readyToCheck(model)
        model.setTargetSet(true)
        frames.ingest(id: "drone-1", image: MissionTestImage.make())
        await until("fly enabled", model) { model.ui.canFly }
        model.fly()
        await until("takeoff sent", model) { !self.tello.commands(startingWith: "takeoff").isEmpty }
        let before = tello.commands(startingWith: "land").count
        await model.shutdown(settleMs: 200)
        XCTAssertGreaterThan(tello.commands(startingWith: "land").count, before)
    }

    func testClosingStopsTheRunner() async {
        let model = makeModel()
        let stream = await model.runner.stateUpdates()
        await model.shutdown(settleMs: 0)
        let ended = expectation(description: "stream ended")
        Task {
            for await _ in stream {}
            ended.fulfill()
        }
        await fulfillment(of: [ended], timeout: 5)
    }

    // MARK: Cap warning

    func testRemovingTheCapNeedsOnlyTheWarningAndNeverShowAgainIsKept() {
        let model = makeModel()
        model.addMavlink(host: "127.0.0.1:14550")
        XCTAssertTrue(model.ui.cap.available)
        XCTAssertTrue(model.ui.cap.on, "the cap is on for every new mission")
        XCTAssertFalse(model.ui.cap.warningHidden)
        model.setCapOn(false)
        XCTAssertFalse(model.ui.cap.on)
        XCTAssertFalse(settings.capWarningHidden)
        model.neverShowCapWarning()
        XCTAssertTrue(settings.capWarningHidden)
        XCTAssertTrue(model.ui.cap.warningHidden)
        XCTAssertTrue(makeModel().ui.cap.warningHidden, "kept for the next launch")
    }

    func testTheCapIsBackOnForANewMission() async {
        let model = makeModel()
        model.addMavlink(host: "127.0.0.1:14550")
        model.setCapOn(false)
        model.newMission()
        await model.settled()
        XCTAssertTrue(model.ui.cap.on)
    }

    // MARK: Done

    func testExportAndMatchesAndNewMission() async {
        let model = makeModel()
        await connectedTello(model)
        model.exportLog()
        await model.settled()
        XCTAssertEqual(exporter.exports, 1)
        var signals: [SearchSignal] = []
        model.onSearchSignal = { signals.append($0) }
        model.notThem(id: "drone-1")
        model.found(id: "drone-1")
        await model.settled()
        XCTAssertEqual(signals, [.notThem(droneId: "drone-1"), .found(droneId: "drone-1")])
        await until("a find is listed", model) { !model.ui.done.finds.isEmpty }
        XCTAssertEqual(model.ui.done.finds[0].label, "Find 1")
        model.newMission()
        await until("find cleared", model) { model.ui.done.finds.isEmpty }
    }
}
