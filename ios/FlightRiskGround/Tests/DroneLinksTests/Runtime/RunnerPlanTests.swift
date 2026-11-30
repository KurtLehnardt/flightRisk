import Foundation
import MissionCore
import XCTest
@testable import DroneLinks

final class RunnerPlanTests: XCTestCase {
    private func roomPlan(_ ids: [String] = ["t1"]) throws -> MissionPlan {
        try MissionPlanner.plan(MissionPlanRequest(profile: PhoneParams.profileTello, droneIds: ids, altitudeLimitCm: 1000))
    }

    private func fieldPlan(_ ids: [String]) throws -> MissionPlan {
        try MissionPlanner.plan(MissionPlanRequest(
            profile: PhoneParams.profileGeneric, droneIds: ids, altitudeLimitCm: 12_000,
            anchor: try PlanAnchor(lat: 40.6894, lon: -111.731), areaM: AreaM(widthM: 60, depthM: 40)))
    }

    private func setup(_ cap: Bool = true, ack: Bool = false) -> MissionSetup {
        MissionSetup(mission: UUID().uuidString, altitudeLimitCm: 1000, capOn: cap, capAck: ack)
    }

    func testTelloInputUsesTheTelloDefaultsAndCarriesTheRoute() throws {
        let plan = try roomPlan()
        let input = RunnerPlan.input(plan, setup: setup())
        XCTAssertEqual(input.drones.count, 1)
        let d = input.drones[0]
        XCTAssertEqual(d.kind, .tello)
        XCTAssertEqual(d.floorPct, 25)
        XCTAssertEqual(d.criticalPct, 15)
        XCTAssertNil(d.batteryStaleMs)
        XCTAssertEqual(d.fenceMarginCm, 0)
        XCTAssertEqual(d.route, PlanRoute(plan.drones[0]))
        XCTAssertEqual(input.takeoffStaggerMs, 2000)
    }

    func testMavlinkInputUsesTheGenericDefaults() throws {
        let plan = try fieldPlan(["m1", "m2"])
        let input = RunnerPlan.input(plan, setup: setup(), floors: ["m2": 40])
        XCTAssertEqual(input.drones.map(\.kind), [.mavlink, .mavlink])
        XCTAssertEqual(input.drones.map(\.floorPct), [30, 40])
        XCTAssertEqual(input.drones[0].batteryStaleMs, 3000)
        XCTAssertEqual(input.drones[0].fenceMarginCm, 300)
        XCTAssertEqual(input.drones[0].rtlItem, plan.drones[0].items.count - 1)
    }

    func testTheCapAckFollowsTheSetup() throws {
        XCTAssertFalse(RunnerPlan.input(try roomPlan(), setup: setup()).capAck)
        XCTAssertTrue(RunnerPlan.input(try roomPlan(), setup: setup(false, ack: true)).capAck)
    }

    func testTelloMovesFollowThePlannersMoves() throws {
        let route = try roomPlan().drones[0]
        let moves = RunnerPlan.telloMoves(route)
        XCTAssertEqual(moves.moves.map { "\($0.direction) \($0.distanceCm)" }, route.moves.map { "\($0.direction.wire) \($0.distanceCm)" })
        XCTAssertEqual(moves.homeXCm, route.homeXCm)
        XCTAssertEqual(moves.ceilingCm, route.ceilingCm)
    }

    func testMavItemsKeepOrderAndKinds() throws {
        let route = try fieldPlan(["m1"]).drones[0]
        let items = RunnerPlan.mavItems(route)
        XCTAssertEqual(items.count, route.items.count)
        guard case .takeoff(_, _, let alt) = items[0] else { return XCTFail("first item is not a takeoff") }
        XCTAssertEqual(alt, route.slotCm)
        guard case .speed(let speed) = items[1] else { return XCTFail("second item is not a speed") }
        XCTAssertEqual(speed, 300)
        XCTAssertEqual(items.last, .return)
        let home = try XCTUnwrap(RunnerPlan.homePoint(route))
        XCTAssertEqual(home.latE7, route.items[0].latE7)
    }

    func testTheFleetPlanEncodesTheContractKeys() throws {
        let json = try RunnerPlan.fleetPlan(try roomPlan(["t1"])).json()
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: json) as? [String: Any])
        XCTAssertEqual(Set(object.keys), ["zones", "grid", "gap_cm", "strip_cm", "uncovered"])
        let zone = try XCTUnwrap((object["zones"] as? [[String: Any]])?.first)
        XCTAssertEqual(Set(zone.keys), ["drone_id", "x_cm", "y_cm", "w_cm", "h_cm", "alt_cm", "lanes"])
        let lane = try XCTUnwrap((zone["lanes"] as? [[String: Any]])?.first)
        XCTAssertEqual(Set(lane.keys), ["direction", "distance_cm"])
    }

    func testStartCodesAreStripped() {
        XCTAssertEqual(NalUnits.stripStartCode(Data([0, 0, 0, 1, 0x65, 1])), Data([0x65, 1]))
        XCTAssertEqual(NalUnits.stripStartCode(Data([0, 0, 1, 0x41, 2])), Data([0x41, 2]))
        XCTAssertEqual(NalUnits.stripStartCode(Data([0x65, 1])), Data([0x65, 1]))
    }
}
