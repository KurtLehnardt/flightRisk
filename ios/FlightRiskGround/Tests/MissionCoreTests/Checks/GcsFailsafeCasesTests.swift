import XCTest
@testable import MissionCore

/// Every case of gcs_failsafe_cases.json: the GCS failsafe, return floor and takeoff battery checks.
final class GcsFailsafeCasesTests: XCTestCase {
    private let doc = try! CheckFixtures.load("gcs_failsafe_cases.json")

    private struct Expect: Equatable { let result: String; let minPct: Int; let maxPct: Int }

    /// The owner's battery floor decision overrides the registry lower bound: a confirmed floor may go down to
    /// `battery.critical_pct` + 1 (16 %) on every drone. These cases still carry the registry's 20 % lower bound for
    /// other drones, so their expectation is replaced here. Every other case runs as written.
    private let ownerOverrides: [String: Expect] = [
        "floor.raise_free": Expect(result: "ok", minPct: 16, maxPct: 90),
        "floor.raise_above_max": Expect(result: "refused", minPct: 16, maxPct: 90),
        "floor.lower_asks": Expect(result: "needs_confirmation", minPct: 16, maxPct: 90),
        "floor.lower_confirmed": Expect(result: "ok", minPct: 16, maxPct: 90),
        "floor.lower_below_registry": Expect(result: "ok", minPct: 16, maxPct: 90),
    ]

    func testEveryGcsCase() throws {
        let cases = try XCTUnwrap(doc["gcs"] as? [CheckFixtures.JSON])
        XCTAssertGreaterThanOrEqual(cases.count, 20)
        var failures: [String] = []
        for c in cases {
            let actual = GcsFailsafe.problems(
                autopilot: c["autopilot"] as? String, read: CheckFixtures.reader(c["params"] as! CheckFixtures.JSON))
                .map { "\($0.code)|\($0.param ?? "-")|\($0.value.map { String($0) } ?? "-")" }
            let expected = (c["problems"] as! [CheckFixtures.JSON]).map {
                "\($0["code"] as! String)|\(($0["param"] as? String) ?? "-")|\(CheckFixtures.double($0["value"]).map { String($0) } ?? "-")"
            }
            if actual != expected { failures.append("\(c["id"]!):\n  expected \(expected)\n  actual   \(actual)") }
        }
        XCTAssertEqual(failures, [])
    }

    func testEveryFloorCase() throws {
        let cases = try XCTUnwrap(doc["floor"] as? [CheckFixtures.JSON])
        XCTAssertGreaterThanOrEqual(cases.count, 8)
        var failures: [String] = []
        for c in cases {
            let id = c["id"] as! String
            let current = CheckFixtures.int(c["current_pct"])!
            let requested = CheckFixtures.int(c["requested_pct"])!
            let confirmed = c["confirmed"] as! Bool
            let change = BatteryRules.floorChange(
                currentPct: current, requestedPct: requested, confirmed: confirmed,
                criticalPct: CheckFixtures.int(c["critical_pct"])!, maxPct: CheckFixtures.int(c["registry_hi_pct"])!)
            let e = c["expect"] as! CheckFixtures.JSON
            let expected = ownerOverrides[id] ?? Expect(
                result: e["result"] as! String, minPct: CheckFixtures.int(e["min_pct"])!, maxPct: CheckFixtures.int(e["max_pct"])!)
            let actual = Expect(result: change.result.rawValue, minPct: change.minPct, maxPct: change.maxPct)
            if actual != expected { failures.append("\(id): expected \(expected), actual \(actual)") }
            // The profile form gives the same answer from the generated registry constants.
            let byProfile = BatteryRules.floorChange(
                profile: c["profile"] as! String, currentPct: current, requestedPct: requested, confirmed: confirmed)
            if byProfile != change { failures.append("\(id): profile form \(byProfile) differs from \(change)") }
        }
        XCTAssertEqual(failures, [])
    }

    func testOwnerFloorRule() {
        XCTAssertEqual(BatteryRules.defaultFloorPct(profile: PhoneParams.profileTello), 25)
        XCTAssertEqual(BatteryRules.defaultFloorPct(profile: PhoneParams.profileGeneric), 30)
        for profile in [PhoneParams.profileTello, PhoneParams.profileGeneric] {
            let start = BatteryRules.defaultFloorPct(profile: profile)
            func change(_ to: Int, _ confirmed: Bool, from: Int? = nil) -> FloorResult {
                BatteryRules.floorChange(profile: profile, currentPct: from ?? start, requestedPct: to, confirmed: confirmed).result
            }
            XCTAssertEqual(change(16, true), .ok)
            XCTAssertEqual(change(16, false), .needsConfirmation)
            XCTAssertEqual(change(15, true), .refused)
            XCTAssertEqual(change(0, true), .refused)
            XCTAssertEqual(change(start, false, from: 16), .ok)
            XCTAssertEqual(BatteryRules.floorChange(profile: profile, currentPct: start, requestedPct: start, confirmed: false).minPct, 16)
        }
    }

    func testEveryTakeoffBatteryCase() throws {
        let cases = try XCTUnwrap(doc["takeoff_battery"] as? [CheckFixtures.JSON])
        XCTAssertGreaterThanOrEqual(cases.count, 6)
        var failures: [String] = []
        for c in cases {
            let actual = BatteryRules.takeoffProblems(
                batteryPct: CheckFixtures.int(c["battery_pct"]), floorPct: CheckFixtures.int(c["floor_pct"])!,
                minTakeoffPct: CheckFixtures.int(c["min_takeoff_pct"])!).map(\.code)
            let expected = c["problems"] as! [String]
            if actual != expected { failures.append("\(c["id"]!): expected \(expected), actual \(actual)") }
        }
        XCTAssertEqual(failures, [])
    }

    func testArdupilotSysidRangeAndOrder() {
        var reads: [String] = []
        let params: [String: Double] = [
            "FS_GCS_ENABLE": 1, "FS_GCS_TIMEOUT": 5, "FS_OPTIONS": 16, "MAV_GCS_SYSID": 255, "MAV_GCS_SYSID_HI": 0,
        ]
        let problems = GcsFailsafe.problems(autopilot: "ardupilot") { reads.append($0); return params[$0] }
        XCTAssertEqual(problems, [])
        // MAV_GCS_SYSID 255 is accepted on its own, so MAV_GCS_SYSID_HI is never read.
        XCTAssertEqual(reads, ["FS_GCS_ENABLE", "FS_GCS_TIMEOUT", "FS_OPTIONS", "SYSID_MYGCS", "MAV_GCS_SYSID"])
    }

    func testNonFiniteAndFractionalValuesFailClosed() {
        let params: [String: Double] = ["NAV_DLL_ACT": 2, "COM_DL_LOSS_T": .nan, "COM_DLL_EXCEPT": 4.5]
        let problems = GcsFailsafe.problems(autopilot: "px4") { params[$0] }
        XCTAssertEqual(problems, [.unreadable(param: "COM_DL_LOSS_T"), .gcsContinuesMission(param: "COM_DLL_EXCEPT", value: 4.5)])
    }
}
