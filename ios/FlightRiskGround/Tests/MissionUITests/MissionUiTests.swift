import DroneLinks
import MissionCore
import SwiftUI
import XCTest
@testable import MissionUI

@MainActor
final class FakeMissionController: MissionController {
    @Published var ui: MissionUiState
    var calls: [String] = []

    init(_ ui: MissionUiState = MissionUiState()) { self.ui = ui }

    func setPhoneMode(_ phone: Bool) { calls.append("phone:\(phone)") }
    func addTello() { calls.append("addTello") }
    func addMavlink(host: String) { calls.append("addMavlink:\(host)") }
    func connect(id: String) { calls.append("connect:\(id)") }
    func next() { calls.append("next") }
    func back() { calls.append("back") }
    func setWidth(_ m: Int) { calls.append("width:\(m)") }
    func setDepth(_ m: Int) { calls.append("depth:\(m)") }
    func setHeight(_ m: Int) { calls.append("height:\(m)") }
    func setDirection() { calls.append("direction") }
    func check() { calls.append("check") }
    func lowerFloor(id: String, pct: Int) { calls.append("lower:\(id):\(pct)") }
    func setCapOn(_ on: Bool) { calls.append("cap:\(on)") }
    func neverShowCapWarning() { calls.append("never") }
    func fly() { calls.append("fly") }
    func endAll() { calls.append("end") }
    func landAll() { calls.append("landAll") }
    func notThem(id: String) { calls.append("notThem:\(id)") }
    func found(id: String) { calls.append("found:\(id)") }
    func exportLog() { calls.append("export") }
    func newMission() { calls.append("new") }
}

final class MissionTextTests: XCTestCase {
    func testTitlesAndHintsStayShort() {
        for t in [MissionText.titleDrones, MissionText.titlePlan, MissionText.titleCheck, MissionText.titleFly,
                  MissionText.titleDone] {
            XCTAssertLessThanOrEqual(t.count, MissionText.maxTitle, t)
        }
        for h in [MissionText.hintDrones, MissionText.hintPlan, MissionText.hintCheck, MissionText.hintFly] {
            XCTAssertLessThanOrEqual(h.count, MissionText.maxHint, h)
        }
    }

    func testNoTuningWordsOrDisclosures() {
        let banned = ["tello.", "takeoff.", "threshold", "privacy", "I accept", "jurisdiction", "responsib", "acknowledge"]
        for s in MissionText.allStaticStrings {
            for b in banned { XCTAssertFalse(s.lowercased().contains(b.lowercased()), "\(s) contains \(b)") }
        }
    }

    func testCapWarningIsWarningOnly() {
        XCTAssertTrue(MissionText.capWarningBody.contains("400 ft"))
        XCTAssertEqual(MissionText.dismiss, "Dismiss")
        XCTAssertEqual(MissionText.neverShow, "Never show this again")
    }

    func testProblemWording() {
        XCTAssertEqual(MissionText.problemText(.batteryBelowTakeoff(pct: 40, minPct: 50), number: 1), "Battery 40 %, need 50")
        XCTAssertEqual(MissionText.problemText(.batteryNotAboveFloor(pct: 20, floorPct: 25), number: 1), "Battery 20 %, return at 25")
        XCTAssertEqual(MissionText.problemText(.homeOffset(dxCm: 1200, dyCm: 100, maxCm: 300), number: 2),
                       "Move drone 2 about 12 m left")
        XCTAssertEqual(MissionText.problemText(.homeOffset(dxCm: nil, dyCm: nil, maxCm: 300), number: 2),
                       "Move drone 2 to its start")
        XCTAssertEqual(MissionText.problemText(.gcsTimeoutUnset(param: "x", value: 0), number: 1), "Fix the lost-link setting")
        XCTAssertEqual(MissionText.problemText(.tooHot, number: 1), "Drone too hot")
    }

    func testLandResultAndDuration() {
        XCTAssertEqual(MissionText.landResult(name: "Drone 1", status: .acknowledged), "Drone 1: landing")
        XCTAssertEqual(MissionText.landResult(name: "Drone 1", status: nil), "Drone 1: not sent")
        XCTAssertEqual(MissionText.duration(125), "2:05")
    }
}

final class MissionUiMapperTests: XCTestCase {
    private func stateWithOneDrone() -> MissionState {
        step(initialState(), .linkUp(id: "d1", kind: .tello), nowMs: 0).state
    }

    func testLandAllEnabledWithAnyControlLinkAndNeverBeforeOne() {
        let empty = MissionUiMapper.build(state: initialState(), problems: [:], landResults: [:], inputs: MissionInputs())
        XCTAssertFalse(empty.landAll.enabled)
        let linked = MissionUiMapper.build(state: stateWithOneDrone(), problems: [:], landResults: [:], inputs: MissionInputs())
        XCTAssertTrue(linked.landAll.enabled)
        XCTAssertTrue(linked.canNext)
        XCTAssertEqual(linked.drones.first?.name, "Drone 1")
        XCTAssertEqual(linked.step, .drones)
    }

    func testLandResultLinesNameDrones() {
        let ui = MissionUiMapper.build(state: stateWithOneDrone(), problems: [:], landResults: ["d1": .sent], inputs: MissionInputs())
        XCTAssertEqual(ui.landAll.resultLines, ["Drone 1: land sent"])
    }

    func testStepFollowsPhase() {
        XCTAssertEqual(MissionUiMapper.step(phase: .idle, userStep: .plan), .plan)
        XCTAssertEqual(MissionUiMapper.step(phase: .planned, userStep: .check), .drones)
        XCTAssertEqual(MissionUiMapper.step(phase: .ready, userStep: .drones), .check)
        XCTAssertEqual(MissionUiMapper.step(phase: .returning, userStep: .drones), .fly)
        XCTAssertEqual(MissionUiMapper.step(phase: .done, userStep: .drones), .done)
    }

    func testCanCheckNeedsDirectionAndLink() {
        var inputs = MissionInputs()
        XCTAssertFalse(MissionUiMapper.build(state: stateWithOneDrone(), problems: [:], landResults: [:], inputs: inputs).canCheck)
        inputs.directionSet = true
        XCTAssertTrue(MissionUiMapper.build(state: stateWithOneDrone(), problems: [:], landResults: [:], inputs: inputs).canCheck)
    }
}

@MainActor
final class MissionScreensTests: XCTestCase {
    private func sample(step: MissionStep) -> MissionUiState {
        MissionUiState(
            step: step,
            drones: [DroneRowUi(id: "d1", number: 1, name: "Drone 1", linked: true, batteryPct: 80)],
            checks: [CheckRowUi(id: "d1", number: 1, name: "Drone 1", passed: false, reasons: ["No GPS fix yet"],
                                floorPct: 25, minFloorPct: 16, maxFloorPct: 50)],
            cap: CapUi(available: true),
            tiles: [TileUi(id: "d1", number: 1, name: "Drone 1", batteryPct: 70, stateText: "Lane 2")],
            alert: AlertUi(droneId: "d1", number: 1),
            landAll: LandAllUi(enabled: true, resultLines: ["Drone 1: landing"]))
    }

    func testEveryScreenBuilds() {
        for step in [MissionStep.drones, .plan, .check, .fly, .done] {
            let flow = MissionFlow(controller: FakeMissionController(sample(step: step)))
            _ = flow.body
        }
    }

    func testFloorDialogBounds() {
        let row = CheckRowUi(id: "d1", number: 1, name: "Drone 1", passed: true, floorPct: 25, minFloorPct: 16, maxFloorPct: 50)
        XCTAssertEqual(MissionText.floorLowest(row.minFloorPct), "Lowest is 16 %")
        _ = FloorDialog(row: row, onCancel: {}, onLower: { _ in }).body
    }
}
