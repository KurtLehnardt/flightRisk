import XCTest
@testable import MissionCore

/// Every case of failsafe_vectors.json: the port gives Python's exact problem text list.
final class FailsafeVectorsTests: XCTestCase {
    private let defaultLimitCm = 12000
    private let marginCm = 500

    private func texts(
        _ autopilot: String?, _ read: @escaping (String) -> Double?, geofenceCm: Int?, ceilingCm: Int?, slotCm: Int?,
        sysid: Int?, limitCm: Int? = nil
    ) -> [String] {
        FailsafeCheck.problems(
            autopilot: autopilot, read: read, geofenceCm: geofenceCm, ceilingCm: ceilingCm, slotCm: slotCm,
            sysid: sysid, altitudeLimitCm: limitCm ?? defaultLimitCm, fenceMarginCm: marginCm
        ).map { FailsafeText.text($0) ?? "no text for \($0)" }
    }

    func testEveryCaseMatchesPython() throws {
        let cases = try XCTUnwrap(CheckFixtures.load("failsafe_vectors.json")["cases"] as? [CheckFixtures.JSON])
        XCTAssertGreaterThanOrEqual(cases.count, 90)
        var failures: [String] = []
        for c in cases {
            let input = c["input"] as! CheckFixtures.JSON
            let expected = (c["expect"] as! CheckFixtures.JSON)["problems"] as! [String]
            let actual = texts(
                input["autopilot"] as? String, CheckFixtures.reader(input["params"] as! CheckFixtures.JSON),
                geofenceCm: CheckFixtures.int(input["geofence_cm"]), ceilingCm: CheckFixtures.int(input["ceiling_cm"]),
                slotCm: CheckFixtures.int(input["slot_cm"]), sysid: CheckFixtures.int(input["sysid"]))
            if actual != expected { failures.append("\(c["id"]!):\n  expected \(expected)\n  actual   \(actual)") }
        }
        XCTAssertEqual(failures, [])
    }

    func testCapOffRaisesTheAltitudeFenceBound() {
        let params: [String: Double] = [
            "GF_ACTION": 3, "GF_MAX_HOR_DIST": 60, "GF_MAX_VER_DIST": 150, "COM_LOW_BAT_ACT": 3,
            "NAV_RCL_ACT": 2, "NAV_DLL_ACT": 2, "RTL_RETURN_ALT": 10, "MAV_SYS_ID": 1,
        ]
        let read: (String) -> Double? = { params[$0] }
        XCTAssertEqual(
            texts("px4", read, geofenceCm: 3000, ceilingCm: 3000, slotCm: 1500, sysid: 1),
            ["GF_MAX_VER_DIST=150 m; need above the 30 m ceiling and at most 120 m"])
        XCTAssertEqual(texts("px4", read, geofenceCm: 3000, ceilingCm: 3000, slotCm: 1500, sysid: 1, limitCm: 20000), [])
    }

    func testParamListsCoverEveryReadName() {
        XCTAssertTrue(Set(FailsafeCheck.params(autopilot: "ardupilot")).isSuperset(of: ["FENCE_ALT_MAX_TP", "RTL_ALT_M", "MAV_SYSID"]))
        XCTAssertTrue(FailsafeCheck.params(autopilot: "px4").contains("RTL_RETURN_ALT"))
        XCTAssertTrue(FailsafeCheck.params(autopilot: "betaflight").isEmpty)
        XCTAssertTrue(FailsafeCheck.params(autopilot: nil).isEmpty)
    }
}
