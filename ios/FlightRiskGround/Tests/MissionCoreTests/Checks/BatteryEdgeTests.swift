import XCTest
@testable import MissionCore

/// Edge values of the battery rules: each boundary and the value on either side of it.
final class BatteryEdgeTests: XCTestCase {
    func testFloorLowestBoundaryOnEveryProfile() {
        for p in [PhoneParams.profileTello, PhoneParams.profileGeneric] {
            let start = BatteryRules.defaultFloorPct(profile: p)
            let hi = BatteryRules.highestFloorPct(profile: p)
            func r(_ to: Int, _ confirmed: Bool) -> FloorResult {
                BatteryRules.floorChange(profile: p, currentPct: start, requestedPct: to, confirmed: confirmed).result
            }
            XCTAssertEqual(r(14, true), .refused)
            XCTAssertEqual(r(15, true), .refused)
            XCTAssertEqual(r(16, true), .ok)
            XCTAssertEqual(r(17, false), .needsConfirmation)
            XCTAssertEqual(r(17, true), .ok)
            XCTAssertEqual(r(start - 1, false), .needsConfirmation)
            XCTAssertEqual(r(start, false), .ok)
            XCTAssertEqual(r(start + 1, false), .ok)
            XCTAssertEqual(r(hi, false), .ok)
            XCTAssertEqual(r(hi + 1, true), .refused)
            XCTAssertEqual(r(-1, true), .refused)
        }
    }

    func testLowestFloorFollowsCritical() {
        XCTAssertEqual(BatteryRules.lowestFloorPct(criticalPct: 15), 16)
        XCTAssertEqual(BatteryRules.floorChange(currentPct: 30, requestedPct: 20, confirmed: true, criticalPct: 20, maxPct: 90).result, .refused)
        XCTAssertEqual(BatteryRules.floorChange(currentPct: 30, requestedPct: 21, confirmed: true, criticalPct: 20, maxPct: 90).result, .ok)
    }

    func testTakeoffBoundaries() {
        func codes(_ pct: Int?, _ floor: Int, _ min: Int) -> [String] {
            BatteryRules.takeoffProblems(batteryPct: pct, floorPct: floor, minTakeoffPct: min).map(\.code)
        }
        XCTAssertEqual(codes(29, 25, 30), ["battery_below_takeoff"])
        XCTAssertEqual(codes(30, 25, 30), [])
        XCTAssertEqual(codes(100, 25, 30), [])
        XCTAssertEqual(codes(30, 30, 30), ["battery_not_above_floor"])
        XCTAssertEqual(codes(31, 30, 30), [])
        XCTAssertEqual(codes(40, 40, 30), ["battery_not_above_floor"])
        XCTAssertEqual(codes(41, 40, 30), [])
        XCTAssertEqual(codes(0, 25, 30), ["battery_below_takeoff", "battery_not_above_floor"])
        XCTAssertEqual(codes(nil, 25, 30), ["battery_unknown"])
    }
}
