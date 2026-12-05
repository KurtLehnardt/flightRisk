import Foundation
import XCTest
@testable import DroneLinks

/// Replays every case of `tello_scenarios.json` (spec section 5.2) on the pure guards.
final class TelloScenariosTests: XCTestCase {
    private typealias JSON = [String: Any]

    private static let cases: [JSON] = {
        let data = try! MissionFixturesDroneLinks.data("tello_scenarios.json")
        let doc = try! JSONSerialization.jsonObject(with: data) as! JSON
        return doc["cases"] as! [JSON]
    }()

    func testTheFileHasCases() {
        XCTAssertGreaterThanOrEqual(Self.cases.count, 40)
        XCTAssertEqual(Set(Self.cases.map { $0["guard"] as! String }), [
            "takeoff_reply", "settle", "slot_move", "refusal", "return_moves", "keepalive", "land",
        ])
    }

    func testEveryCaseCitesRules() {
        for c in Self.cases {
            XCTAssertFalse((c["rules"] as! [String]).isEmpty, "\(c["id"] as! String) cites no rule")
        }
    }

    func testEveryGuardReturnsTheExpectedAnswer() {
        for c in Self.cases {
            let id = c["id"] as! String
            let input = c["input"] as! JSON
            let actual: Any
            switch c["guard"] as! String {
            case "takeoff_reply": actual = takeoffReply(input)
            case "settle": actual = settle(input)
            case "slot_move": actual = slotMove(input)
            case "refusal": actual = refusal(input)
            case "return_moves": actual = returnMoves(input)
            case "keepalive": actual = keepalive(input)
            case "land": actual = land(input)
            default: return XCTFail("Unknown guard in \(id)")
            }
            XCTAssertTrue((actual as AnyObject).isEqual(c["expect"]), "\(id): \(actual) != \(String(describing: c["expect"]))")
        }
    }

    // MARK: Input helpers

    private func int(_ o: JSON, _ key: String) -> Int { (o[key] as! NSNumber).intValue }
    private func i64(_ o: JSON, _ key: String) -> Int64 { (o[key] as! NSNumber).int64Value }
    private func optInt(_ o: JSON, _ key: String) -> Int? {
        guard let v = o[key], !(v is NSNull) else { return nil }
        return (v as! NSNumber).intValue
    }
    private func optStr(_ o: JSON, _ key: String) -> String? {
        guard let v = o[key], !(v is NSNull) else { return nil }
        return (v as! String)
    }

    // MARK: Guards

    private func takeoffReply(_ i: JSON) -> Any {
        switch TelloGuards.takeoffReply(reply: optStr(i, "reply"), replyAfterMs: i64(i, "reply_after_ms"), lateMs: i64(i, "late_ms")) {
        case .settle: return ["action": "settle"]
        case .land(let reason): return ["action": "land", "reason": reason]
        }
    }

    private func settle(_ i: JSON) -> Any {
        let p = i["params"] as! JSON
        let params = SettleParams(
            samples: int(p, "samples"), toleranceCm: int(p, "tolerance_cm"), timeoutMs: i64(p, "timeout_ms"),
            freshMs: i64(p, "fresh_ms"), minGapMs: i64(p, "min_gap_ms"), burstGapMs: i64(p, "burst_gap_ms"),
            groundHeightCm: int(p, "ground_height_cm"), groundTofCm: int(p, "ground_tof_cm"),
            tofOutOfRangeCm: int(p, "tof_out_of_range_cm")
        )
        let packets = (i["packets"] as! [JSON]).map { StateReading(atMs: i64($0, "at_ms"), h: optInt($0, "h"), tof: optInt($0, "tof")) }
        switch TelloGuards.settle(params, sinceMs: i64(i, "since_ms"), nowMs: i64(i, "now_ms"), packets: packets) {
        case .settled(let h, let tof): return ["result": "settled", "h": h, "tof": tof.map { $0 as Any } ?? NSNull()] as [String: Any]
        case .wait(let reason): return ["result": "wait", "reason": reason]
        case .land(let reason): return ["result": "land", "reason": reason]
        }
    }

    private func slotMove(_ i: JSON) -> Any {
        let decision = TelloGuards.slotMove(
            h: int(i, "h"), tof: optInt(i, "tof"), slotCm: int(i, "slot_cm"), ceilingCm: int(i, "ceiling_cm"),
            minMoveCm: int(i, "min_move_cm"), maxMoveCm: int(i, "max_move_cm"), clearanceCm: int(i, "clearance_cm")
        )
        switch decision {
        case .none: return ["action": "none"]
        case .move(let direction, let distance): return ["action": "move", "move": [direction, distance] as [Any]] as [String: Any]
        case .land(let reason): return ["action": "land", "reason": reason]
        }
    }

    private func refusal(_ i: JSON) -> Any {
        let decision = TelloGuards.refusal(
            reply: optStr(i, "reply")!, step: RefusalStep(rawValue: optStr(i, "step")!)!, retriesDone: int(i, "retries_done"),
            flightRefusalsBefore: int(i, "flight_refusals_before"), refusalRetries: int(i, "refusal_retries"),
            refusalsPerFlight: int(i, "refusals_per_flight"), refusalHoldMs: i64(i, "refusal_hold_ms")
        )
        switch decision {
        case .retry(let hold, let count): return ["action": "retry", "hold_ms": hold, "flight_refusals": count] as [String: Any]
        case .land(let reason, let count): return ["action": "land", "reason": reason, "flight_refusals": count] as [String: Any]
        }
    }

    private func returnMoves(_ i: JSON) -> Any {
        let steps = TelloGuards.returnMoves(
            xCm: int(i, "x_cm"), yCm: int(i, "y_cm"), homeXCm: int(i, "home_x_cm"), homeYCm: int(i, "home_y_cm"),
            minMoveCm: int(i, "min_move_cm"), maxMoveCm: int(i, "max_move_cm")
        )
        return steps.map { step -> [Any] in
            switch step {
            case .land: return ["land"]
            case .move(let direction, let distance): return [direction, distance]
            }
        }
    }

    private func keepalive(_ i: JSON) -> Any {
        let due = TelloGuards.keepaliveDue(
            nowMs: i64(i, "now_ms"), lastSentMs: i64(i, "last_sent_ms"), intervalMs: i64(i, "interval_ms"),
            busy: (i["busy"] as! NSNumber).boolValue
        )
        return ["send": due ? "rc 0 0 0 0" as Any : NSNull()] as [String: Any]
    }

    private func land(_ i: JSON) -> Any {
        let replies = (i["replies"] as! [Any]).map { $0 is NSNull ? nil : ($0 as! String) }
        let (sends, outcome) = TelloGuards.landOutcome(attempts: int(i, "attempts"), replies: replies)
        return ["sends": sends, "outcome": outcome.rawValue] as [String: Any]
    }
}

final class TelloGuardEdgeTests: XCTestCase {
    func testStrayRepliesAreSkipped() {
        for reply in ["", "  ", "unknown command: foo", "23~25C", "100", "80dm", "pitch:0;roll:0;", "\u{FFFD}ok"] {
            XCTAssertTrue(TelloGuards.isStrayReply(reply), reply)
        }
        for reply in ["ok", "OK", "error", "error No valid imu", "ok\r\n"] {
            XCTAssertFalse(TelloGuards.isStrayReply(reply), reply)
        }
    }

    func testRegistryParamsMatchTheTelloProfile() {
        let p = TelloParams.fromRegistry()
        XCTAssertEqual(p.keepaliveIntervalMs, 10_000)
        XCTAssertEqual(p.linkLossMs, 3_000)
        XCTAssertGreaterThan(p.takeoffReplyTimeoutMs, p.takeoffLateMs)
        XCTAssertEqual(p.refusalsPerFlight, 2)
    }
}
