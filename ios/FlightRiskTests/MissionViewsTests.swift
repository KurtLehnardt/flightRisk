import DroneLinks
import MissionCore
import XCTest
@testable import FlightRisk

@MainActor
final class MissionViewsTests: XCTestCase {
    func testThePlanCanvasDrawsTheRunnersPlanThroughTheGroundTabsGrid() throws {
        let plan = try MissionPlanner.plan(
            MissionPlanRequest(profile: PhoneParams.profileTello, droneIds: ["drone-1"], altitudeLimitCm: 1000))
        let ground = try XCTUnwrap(MissionPlanCanvas.groundPlan(RunnerPlan.fleetPlan(plan)))
        let state = PlanGridViewState(plan: ground, isStale: false)
        XCTAssertFalse(state.isEmpty)
        XCTAssertFalse(state.isNotLive)
        XCTAssertNil(MissionPlanCanvas.groundPlan(nil))
    }

    func testTheHostBuildsOneRunnerAtAppScopeAndErasesLogsWithTheDroneList() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("mission-host-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let host = MissionHost(root: root, settings: MemoryMissionSettings(), linker: LoopbackLinker(MissionLoopbackTello()),
                               bearings: FakeBearings(), observeTermination: false)
        host.model.addTello()
        let profiles = host.logStore.directory.appendingPathComponent(FileDroneProfileStore.fileName)
        XCTAssertTrue(FileManager.default.fileExists(atPath: profiles.path))
        XCTAssertTrue(host.eraseLogs())
        XCTAssertFalse(FileManager.default.fileExists(atPath: host.logStore.directory.path))
    }

    func testTheLogExportCopiesTheNewestLog() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("mission-export-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MissionLogStore(root: root)
        let exporter = ShareLogExporter(store: store, temporary: root)
        XCTAssertNil(exporter.prepareCopy())
        let file = try store.log(mission: UUID().uuidString)
        _ = try file.append(MissionLogEntry(kind: "plan", drone: nil, data: [:]))
        let copy = try XCTUnwrap(exporter.prepareCopy())
        XCTAssertTrue(FileManager.default.fileExists(atPath: copy.path))
        XCTAssertEqual(copy.pathExtension, "jsonl")
    }
}
