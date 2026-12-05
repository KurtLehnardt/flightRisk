import Foundation
import MissionCore
import XCTest
@testable import DroneLinks

/// The owner's rules for the altitude cap, the return floor and the words of a preflight problem.
final class MissionPolicyTests: XCTestCase {
    // MARK: Altitude cap warning

    func testRemovingTheCapShowsAWarningOnlyModal() throws {
        guard case .warn(let warning) = AltitudeCapPolicy.removeCap(neverShowAgain: false) else {
            return XCTFail("the warning was not shown")
        }
        XCTAssertEqual(warning.dismissLabel, "Dismiss")
        XCTAssertEqual(warning.neverShowLabel, "Never show this again")
        XCTAssertTrue(warning.message.contains("400 ft"))
        XCTAssertTrue(warning.message.contains("FAA"))
        XCTAssertTrue(warning.message.contains("licensing"))
        let words = (warning.title + warning.message).lowercased()
        for banned in ["jurisdiction", "responsib", "accept", "agree", "outside_faa"] {
            XCTAssertFalse(words.contains(banned), "the warning must not ask for \(banned)")
        }
    }

    func testNeverShowAgainSkipsTheModal() {
        XCTAssertEqual(AltitudeCapPolicy.removeCap(neverShowAgain: true), .proceed)
    }

    func testTheLimitFollowsTheCapSwitch() {
        XCTAssertEqual(AltitudeCapPolicy.limitCm(capOn: true, capCm: 12_000, airframeMaxCm: nil), 12_000)
        XCTAssertEqual(AltitudeCapPolicy.limitCm(capOn: true, capCm: 12_000, airframeMaxCm: 1000), 1000)
        XCTAssertEqual(AltitudeCapPolicy.limitCm(capOn: false, capCm: 12_000, airframeMaxCm: 30_000), 30_000)
        XCTAssertEqual(AltitudeCapPolicy.limitCm(capOn: false, capCm: 12_000, airframeMaxCm: nil), 12_000)
    }

    // MARK: Return floor

    func testTheFloorDefaultsAreTwentyFiveAndThirty() {
        XCTAssertEqual(BatteryRules.defaultFloorPct(profile: PhoneParams.profileTello), 25)
        XCTAssertEqual(BatteryRules.defaultFloorPct(profile: PhoneParams.profileGeneric), 30)
    }

    func testLoweringTheFloorNeedsAConfirmationThatNamesTheValue() throws {
        let d = FloorPolicy.decision(profile: PhoneParams.profileTello, currentPct: 25, requestedPct: 20, confirmed: false)
        XCTAssertEqual(d.change.result, .needsConfirmation)
        XCTAssertTrue(try XCTUnwrap(d.confirmation).contains("20%"))
        XCTAssertNil(d.refusal)
        let confirmed = FloorPolicy.decision(profile: PhoneParams.profileTello, currentPct: 25, requestedPct: 20, confirmed: true)
        XCTAssertEqual(confirmed.change.result, .ok)
        XCTAssertNil(confirmed.confirmation)
    }

    func testRaisingTheFloorNeedsNoConfirmation() {
        for (profile, from) in [(PhoneParams.profileTello, 25), (PhoneParams.profileGeneric, 30)] {
            let d = FloorPolicy.decision(profile: profile, currentPct: from, requestedPct: from + 10, confirmed: false)
            XCTAssertEqual(d.change.result, .ok, profile)
        }
    }

    func testTheLowestFloorIsSixteenOnTelloAndTwentyOnOthers() throws {
        let tello = PhoneParams.profileTello
        XCTAssertEqual(FloorPolicy.decision(profile: tello, currentPct: 25, requestedPct: 16, confirmed: true).change.result, .ok)
        for pct in [15, 10, 0] {
            let d = FloorPolicy.decision(profile: tello, currentPct: 25, requestedPct: pct, confirmed: true)
            XCTAssertEqual(d.change.result, .refused, "\(pct)")
            XCTAssertTrue(try XCTUnwrap(d.refusal).contains("16%"))
        }
        let generic = PhoneParams.profileGeneric
        XCTAssertEqual(FloorPolicy.decision(profile: generic, currentPct: 30, requestedPct: 20, confirmed: true).change.result, .ok)
        let low = FloorPolicy.decision(profile: generic, currentPct: 30, requestedPct: 19, confirmed: true)
        XCTAssertEqual(low.change.result, .refused)
        XCTAssertTrue(try XCTUnwrap(low.refusal).contains("20%"))
        XCTAssertEqual(FloorPolicy.lowestPct(profile: tello), 16)
        XCTAssertEqual(FloorPolicy.lowestPct(profile: generic), 20)
    }

    func testRefusalIsTheSameWithOrWithoutConfirmation() {
        let a = FloorPolicy.decision(profile: PhoneParams.profileTello, currentPct: 25, requestedPct: 15, confirmed: false)
        let b = FloorPolicy.decision(profile: PhoneParams.profileTello, currentPct: 25, requestedPct: 15, confirmed: true)
        XCTAssertEqual(a.change.result, .refused)
        XCTAssertEqual(b.change.result, .refused)
    }

    func testAFloorAboveTheRegistryBoundIsRefused() {
        let tello = PhoneParams.profileTello
        let high = BatteryRules.highestFloorPct(profile: tello)
        XCTAssertEqual(FloorPolicy.decision(profile: tello, currentPct: 25, requestedPct: high, confirmed: false).change.result, .ok)
        XCTAssertEqual(FloorPolicy.decision(profile: tello, currentPct: 25, requestedPct: high + 1, confirmed: false).change.result, .refused)
    }

    // MARK: Problem wording

    private var everyProblem: [PreflightProblem] {
        let inner: [PreflightProblem] = [
            .autopilotUnknown(name: nil), .unreadable(param: "FENCE_ENABLE"), .fenceDisabled(param: "FENCE_ENABLE", value: 0),
            .fenceTypeNoCircle(param: "FENCE_TYPE", bits: 1), .fenceTypeNoAltMax(param: "FENCE_TYPE", bits: 2),
            .actionNotAllowed(param: "FENCE_ACTION", value: 0, allowed: [1, 2]),
            .fenceInsideGeofence(param: "FENCE_RADIUS", valueM: 10, needM: 40.4), .fenceUnset(param: "FENCE_RADIUS", value: nil),
            .altitudeFenceOutOfRange(param: "FENCE_ALT_MAX", valueM: 5, ceilingM: 20, maxM: 120),
            .altitudeFrameNotAboveHome(param: "FENCE_ALT_FRAME", value: 0), .lowBatteryThresholdUnset(params: ["BATT_LOW_VOLT"]),
            .armVoltageUnset(param: "BATT_ARM_VOLT", value: 0), .returnAltitudeUnreadable(names: "RTL_ALT"),
            .returnAboveSlot(param: "RTL_ALT", returnM: 30, slotM: 10), .systemIdUnreadable(names: "SYSID_THISMAV"),
            .systemIdMismatch(param: "SYSID_THISMAV", found: 2, expected: 1),
        ]
        let other: [PreflightProblem] = [
            .gcsActionNotReturn(param: "FS_GCS_ENABLE", value: 0), .gcsTimeoutUnset(param: "FS_GCS_TIMEOUT", value: 0),
            .gcsContinuesMission(param: "FS_GCS_ENABLE", value: 2), .gcsSysidMismatch(param: "SYSID_MYGCS", value: 1),
            .batteryUnknown, .batteryBelowTakeoff(pct: 20, minPct: 30), .batteryNotAboveFloor(pct: 30, floorPct: 30),
            .gpsNo3dFix(fixType: 2), .gpsFewSatellites(count: 4, need: 8), .homeNotSet,
            .homeOffset(dxCm: 1200, dyCm: 0, maxCm: 500), .homeOffset(dxCm: nil, dyCm: nil, maxCm: 500), .noLiveVideo,
            .tooHot, .temperatureUnknown, .altitudeLimitUnknown, .ceilingAboveLimit(ceilingCm: 1500, limitCm: 1000),
        ]
        return inner.map { .failsafe($0) } + other
    }

    func testEveryProblemHasWords() {
        for problem in everyProblem {
            let text = ProblemText.text(problem)
            XCTAssertGreaterThan(text.count, 10, "\(problem)")
            XCTAssertFalse(text.contains("Optional"), text)
            XCTAssertFalse(text.contains("nil"), text)
        }
    }

    func testHomeOffsetSaysWhichWayToMove() {
        XCTAssertEqual(
            ProblemText.text(.homeOffset(dxCm: 1200, dyCm: 0, maxCm: 500)),
            "Move the drone about 12 m right to its takeoff point.")
        XCTAssertEqual(
            ProblemText.text(.homeOffset(dxCm: -300, dyCm: 500, maxCm: 500)),
            "Move the drone about 5 m forward and 3 m left to its takeoff point.")
    }

    func testNoWordingShowsATelloLimit() {
        let tello = PhoneParams.rowsById["tello.temp_refuse_c"]
        if case .num(let c)? = tello?.defaults[PhoneParams.profileTello] {
            XCTAssertFalse(ProblemText.text(.tooHot).contains(String(Int(c))))
        }
        for problem in everyProblem {
            XCTAssertFalse(ProblemText.text(problem).lowercased().contains("tello"), "\(problem)")
        }
    }
}
