import XCTest
@testable import MissionCore

/// The composed preflight of spec section 6. The 6.5 checks have no fixture, so these are their tests.
final class PreflightTests: XCTestCase {
    private let px4Params: [String: Double] = [
        "GF_ACTION": 3, "GF_MAX_HOR_DIST": 60, "GF_MAX_VER_DIST": 50, "COM_LOW_BAT_ACT": 3, "NAV_RCL_ACT": 2,
        "NAV_DLL_ACT": 2, "RTL_RETURN_ALT": 10, "MAV_SYS_ID": 1, "COM_DL_LOSS_T": 10, "COM_DLL_EXCEPT": 0,
    ]

    private func mavlink(_ read: ((String) -> Double?)? = nil) -> PreflightInput {
        let params = px4Params
        return PreflightInput(
            profile: PhoneParams.profileGeneric, floorPct: 30, slotCm: 1500, ceilingCm: 3000, geofenceCm: 3000,
            altitudeLimitCm: 12000, batteryPct: 90, gpsFixType: 3, satellites: 12, homeSet: true,
            homeOffsetXCm: 0, homeOffsetYCm: 0, autopilot: "px4", sysid: 1, readParam: read ?? { params[$0] })
    }

    private func tello() -> PreflightInput {
        PreflightInput(
            profile: PhoneParams.profileTello, floorPct: 25, slotCm: 100, ceilingCm: 200, geofenceCm: 500,
            altitudeLimitCm: 1000, batteryPct: 80, boardTempHighC: 80)
    }

    private func codes(_ i: PreflightInput) -> [String] { Preflight.problems(i).map(\.code) }

    func testHealthyDronesPass() {
        XCTAssertEqual(Preflight.problems(mavlink()), [])
        XCTAssertEqual(Preflight.problems(tello()), [])
    }

    func testGpsAndHome() {
        var weak = mavlink(); weak.gpsFixType = 2; weak.satellites = 5; weak.homeSet = false
        let problems = Preflight.problems(weak)
        XCTAssertEqual(problems.map(\.code), ["gps_fix", "gps_satellites", "home_unset"])
        XCTAssertEqual(problems[1].value, 5)
        XCTAssertEqual(problems[1], .gpsFewSatellites(count: 5, need: 8))
        var unknown = mavlink(); unknown.gpsFixType = nil; unknown.satellites = nil
        XCTAssertEqual(codes(unknown), ["gps_fix", "gps_satellites"])
    }

    func testHomeOffsetOnlyForTwoOrMoreDrones() {
        var far = mavlink(); far.homeOffsetXCm = 1200; far.homeOffsetYCm = 0
        XCTAssertEqual(codes(far), [])
        far.fleetSize = 2
        let problems = Preflight.problems(far)
        XCTAssertEqual(problems.map(\.code), ["home_offset"])
        XCTAssertEqual(problems[0].value, 1200)
        XCTAssertEqual(problems[0], .homeOffset(dxCm: 1200, dyCm: 0, maxCm: 500))
        var near = far; near.homeOffsetXCm = 300; near.homeOffsetYCm = 400
        XCTAssertEqual(codes(near), [])
        var missing = far; missing.homeOffsetXCm = nil
        XCTAssertEqual(codes(missing), ["home_offset"])
    }

    func testBatteryUsesTheDroneFloor() {
        var unknown = mavlink(); unknown.batteryPct = nil
        XCTAssertEqual(codes(unknown), ["battery_unknown"])
        var atFloor = mavlink(); atFloor.batteryPct = 40; atFloor.floorPct = 40
        XCTAssertEqual(codes(atFloor), ["battery_not_above_floor"])
        var lowTello = tello(); lowTello.batteryPct = 20
        let low = Preflight.problems(lowTello)
        XCTAssertEqual(low.map(\.code), ["battery_below_takeoff", "battery_not_above_floor"])
        XCTAssertEqual(low[0], .batteryBelowTakeoff(pct: 20, minPct: 30))
    }

    func testBoardTemperatureRefusesWithoutShowingTheThreshold() {
        var hot = tello(); hot.boardTempHighC = 95
        XCTAssertEqual(Preflight.problems(hot), [.tooHot])
        hot.boardTempHighC = 94
        XCTAssertEqual(Preflight.problems(hot), [])
        hot.boardTempHighC = nil
        XCTAssertEqual(Preflight.problems(hot), [])
        var autopilot = mavlink(); autopilot.boardTempHighC = 120
        XCTAssertEqual(Preflight.problems(autopilot), [])
    }

    func testAltitude() {
        var low = tello(); low.altitudeLimitCm = 150
        XCTAssertEqual(codes(low), ["ceiling_above_limit"])
        low.altitudeLimitCm = nil
        XCTAssertEqual(codes(low), ["altitude_limit_unknown"])
    }

    func testAutopilotChecksFailClosed() {
        var blind = mavlink(); blind.readParam = nil
        let none = Preflight.problems(blind)
        XCTAssertTrue(none.contains { $0.code == "failsafe" })
        XCTAssertEqual(
            none.filter { $0.code == "unreadable" }.compactMap(\.param).sorted(),
            ["COM_DLL_EXCEPT", "COM_DL_LOSS_T", "NAV_DLL_ACT"])
        let params = px4Params
        let land = Preflight.problems(mavlink { $0 == "NAV_DLL_ACT" ? 3 : params[$0] })
        XCTAssertEqual(land, [.gcsActionNotReturn(param: "NAV_DLL_ACT", value: 3)])
        var other = mavlink(); other.autopilot = "betaflight"
        XCTAssertEqual(codes(other), ["autopilot_unknown"])
        other.autopilot = nil
        XCTAssertEqual(codes(other), ["autopilot_unknown"])
    }

    func testFailsafeTextIsPython() {
        let params = px4Params
        let problems = Preflight.problems(mavlink { $0 == "GF_MAX_HOR_DIST" ? 40 : params[$0] })
        XCTAssertEqual(problems.count, 1)
        XCTAssertEqual(problems[0].code, "failsafe")
        XCTAssertEqual(problems[0].param, "GF_MAX_HOR_DIST")
        XCTAssertEqual(FailsafeText.text(problems[0]), "GF_MAX_HOR_DIST=40 m is inside the edge geofence; need at least 47 m")
    }

    func testCapOffRaisesTheAltitudeFenceBound() {
        var params = px4Params; params["GF_MAX_VER_DIST"] = 150
        let read: (String) -> Double? = { params[$0] }
        var on = mavlink(read); on.altitudeLimitCm = 20000
        XCTAssertEqual(codes(on), ["failsafe"])
        on.capOn = false
        XCTAssertEqual(codes(on), [])
    }

    func testParamNamesCoverBothChecks() {
        let names = Preflight.paramNames(autopilot: "ardupilot")
        XCTAssertTrue(Set(names).isSuperset(of: ["FENCE_ENABLE", "FS_GCS_ENABLE", "MAV_GCS_SYSID_HI"]))
        XCTAssertEqual(names.count, Set(names).count)
        XCTAssertTrue(Set(Preflight.paramNames(autopilot: "px4")).isSuperset(of: ["GF_ACTION", "COM_DLL_EXCEPT"]))
    }

    func testVideo() {
        XCTAssertEqual(Preflight.videoProblem(liveVideoDrones: 0), .noLiveVideo)
        XCTAssertNil(Preflight.videoProblem(liveVideoDrones: 1))
        XCTAssertEqual(PreflightProblem.noLiveVideo.code, "video_none")
    }

    func testNoProblemCarriesATelloThreshold() {
        var hot = tello(); hot.boardTempHighC = 200
        XCTAssertNil(Preflight.problems(hot)[0].value)
    }
}
