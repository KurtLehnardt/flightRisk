import Foundation
import XCTest
@testable import MissionCore

/// Replays every case of `mission_scenarios.json` (spec.md section 9) on the reducer. Each case runs its prelude's
/// steps, then its own, on one fresh state, and every step is checked.
final class MissionScenariosTests: XCTestCase {
    private static let doc: [String: Any] = {
        let data = try! MissionFixturesMissionCore.data("mission_scenarios.json")
        return try! JSONSerialization.jsonObject(with: data) as! [String: Any]
    }()

    static var plans: [String: Any] { doc["plans"] as! [String: Any] }

    private func preludeSteps(_ name: String?) -> [[String: Any]] {
        guard let name else { return [] }
        let prelude = (Self.doc["preludes"] as! [String: Any])[name] as! [String: Any]
        return preludeSteps(prelude["extends"] as? String) + (prelude["steps"] as! [[String: Any]])
    }

    func testTheCaseFileHasCases() {
        XCTAssertGreaterThanOrEqual((Self.doc["cases"] as! [Any]).count, 50)
    }

    func testEveryCaseReplays() throws {
        let cases = Self.doc["cases"] as! [[String: Any]]
        for kase in cases {
            let id = kase["id"] as! String
            var state = initialState()
            let steps = preludeSteps(kase["prelude"] as? String) + (kase["steps"] as! [[String: Any]])
            for (index, stepJson) in steps.enumerated() {
                let t = (stepJson["t"] as! NSNumber).int64Value
                let place = "\(id) step \(index) (t=\(t))"
                let event = try ScenarioJson.event(stepJson["event"] as! [String: Any])
                let result = step(state, event, nowMs: t)
                state = result.state
                ScenarioJson.check(place, stepJson, result)
            }
        }
    }
}

enum ScenarioJson {
    private static let snapshotKeys: Set<String> = [
        "airborne", "armed", "x_cm", "y_cm", "alt_cm", "battery_pct", "battery_at_ms", "mode", "commanded",
        "mission_item", "lat_e7", "lon_e7",
    ]

    struct Bad: Error { let text: String }

    private static func int(_ o: [String: Any], _ key: String) -> Int? {
        guard let value = o[key], !(value is NSNull) else { return nil }
        return (value as! NSNumber).intValue
    }

    private static func int64(_ o: [String: Any], _ key: String) -> Int64? {
        guard let value = o[key], !(value is NSNull) else { return nil }
        return (value as! NSNumber).int64Value
    }

    static func planInput(_ o: [String: Any]) throws -> PlanInput {
        let drones = try (o["drones"] as! [[String: Any]]).map { d -> PlanInputDrone in
            guard let kind = LinkKind.named(d["kind"] as! String) else { throw Bad(text: "kind") }
            return PlanInputDrone(
                id: d["id"] as! String, kind: kind, slotCm: int(d, "slot_cm")!, ceilingCm: int(d, "ceiling_cm")!,
                homeXCm: int(d, "home_x_cm")!, homeYCm: int(d, "home_y_cm")!, geofenceCm: int(d, "geofence_cm")!,
                fenceMarginCm: int(d, "fence_margin_cm")!, floorPct: int(d, "floor_pct")!,
                criticalPct: int(d, "critical_pct")!, batteryStaleMs: int64(d, "battery_stale_ms"),
                laneItems: (d["lane_items"] as! [NSNumber]).map(\.intValue), rtlItem: int(d, "rtl_item"))
        }
        return PlanInput(
            mission: o["mission"] as! String, takeoffStaggerMs: int64(o, "takeoff_stagger_ms")!,
            capAck: o["cap_ack"] as! Bool, drones: drones)
    }

    private static func patch<T: Equatable & Sendable>(_ o: [String: Any], _ key: String, _ read: (Any) -> T?) -> SnapshotPatch<T> {
        guard let value = o[key] else { return .keep }
        return .set(value is NSNull ? nil : read(value))
    }

    static func update(_ o: [String: Any]) throws -> TelemetryUpdate {
        let unknown = Set(o.keys).subtracting(snapshotKeys)
        if !unknown.isEmpty { throw Bad(text: "Unknown snapshot keys: \(unknown)") }
        var u = TelemetryUpdate()
        u.airborne = patch(o, "airborne") { ($0 as? NSNumber)?.boolValue }
        u.armed = patch(o, "armed") { ($0 as? NSNumber)?.boolValue }
        u.xCm = patch(o, "x_cm") { ($0 as? NSNumber)?.intValue }
        u.yCm = patch(o, "y_cm") { ($0 as? NSNumber)?.intValue }
        u.altCm = patch(o, "alt_cm") { ($0 as? NSNumber)?.intValue }
        u.batteryPct = patch(o, "battery_pct") { ($0 as? NSNumber)?.intValue }
        u.batteryAtMs = patch(o, "battery_at_ms") { ($0 as? NSNumber)?.int64Value }
        u.mode = patch(o, "mode") { $0 as? String }
        u.commanded = patch(o, "commanded") { ($0 as? NSNumber)?.boolValue }
        u.missionItem = patch(o, "mission_item") { ($0 as? NSNumber)?.intValue }
        u.latE7 = patch(o, "lat_e7") { ($0 as? NSNumber)?.intValue }
        u.lonE7 = patch(o, "lon_e7") { ($0 as? NSNumber)?.intValue }
        return u
    }

    static func event(_ o: [String: Any]) throws -> Event {
        let type = o["type"] as! String
        let id = o["id"] as? String ?? ""
        switch type {
        case "LinkUp":
            guard let kind = LinkKind.named(o["kind"] as! String) else { throw Bad(text: "kind") }
            return .linkUp(id: id, kind: kind)
        case "LinkDown": return .linkDown(id: id)
        case "Plan":
            if let name = o["plan"] as? String {
                return .plan(try planInput(MissionScenariosTests.plans[name] as! [String: Any]))
            }
            return .plan(try planInput(o["input"] as! [String: Any]))
        case "Check": return .check
        case "PreflightResult": return .preflightResult(id: id, problems: o["problems"] as! [String])
        case "Fly": return .fly(targetSet: o["target_set"] as! Bool)
        case "EndAll": return .endAll
        case "LandAll": return .landAll
        case "LandOne": return .landOne(id: id)
        case "Resume": return .resume(id: id)
        case "MatchAlert":
            return .matchAlert(id: id, scorePm: int(o, "score_pm")!, latE7: int(o, "lat_e7"), lonE7: int(o, "lon_e7"))
        case "NotThem": return .notThem(id: id)
        case "Found": return .found(id: id, latE7: int(o, "lat_e7"), lonE7: int(o, "lon_e7"))
        case "Telemetry": return .telemetry(id: id, update: try update(o["snapshot"] as! [String: Any]))
        case "CommandResult":
            guard let cmd = ResultCommand(rawValue: o["cmd"] as! String),
                  let outcome = CommandOutcome(rawValue: o["outcome"] as! String) else { throw Bad(text: "result") }
            return .commandResult(id: id, cmd: cmd, outcome: outcome)
        case "Tick": return .tick
        case "AppStop": return .appStop
        default: throw Bad(text: "Unknown event type \(type)")
        }
    }

    /// A drone command in the case form; Upload and Lanes are compared by id.
    static func commandJson(_ command: Command) -> [String: Any]? {
        switch command {
        case .runPreflight(let id): return ["cmd": "RunPreflight", "id": id]
        case .upload(let id, _): return ["cmd": "Upload", "id": id]
        case .lanes(let id, _): return ["cmd": "Lanes", "id": id]
        case .takeoff(let id, let slot): return ["cmd": "Takeoff", "id": id, "slot_cm": slot]
        case .startLanes(let id): return ["cmd": "StartLanes", "id": id]
        case .hold(let id): return ["cmd": "Hold", "id": id]
        case .resume(let id): return ["cmd": "Resume", "id": id]
        case .returnHome(let id, let cause): return ["cmd": "ReturnHome", "id": id, "cause": cause.rawValue]
        case .land(let id, let cause): return ["cmd": "Land", "id": id, "cause": cause.rawValue]
        case .log: return nil
        }
    }

    static func foundation(_ value: MissionLogValue) -> Any {
        switch value {
        case .null: return NSNull()
        case .bool(let flag): return flag
        case .int(let number): return number
        case .double(let number): return number
        case .string(let text): return text
        case .list(let items): return items.map(foundation)
        }
    }

    static func logJson(_ entry: MissionLogEntry) -> [String: Any] {
        [
            "kind": entry.kind,
            "drone": entry.drone.map { $0 as Any } ?? NSNull(),
            "data": entry.data.mapValues(foundation),
        ]
    }

    private static func canonical(_ value: Any) -> String {
        let data = try! JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .fragmentsAllowed])
        return String(decoding: data, as: UTF8.self)
    }

    static func check(_ place: String, _ expected: [String: Any], _ result: Step) {
        let commands = result.commands.compactMap(commandJson)
        var logs: [[String: Any]] = []
        for case .log(let entry) in result.commands { logs.append(logJson(entry)) }
        XCTAssertEqual(commands.count + logs.count, result.commands.count, place)
        XCTAssertEqual(canonical(commands), canonical(expected["commands"] ?? [Any]()), "\(place): commands")
        if let wanted = expected["logs"] {
            XCTAssertEqual(canonical(logs), canonical(wanted), "\(place): logs")
        }
        if let mission = expected["mission"] as? String {
            XCTAssertEqual(result.state.phase.rawValue, mission, "\(place): mission state")
        }
        if let drones = expected["drones"] as? [String: String] {
            for (id, label) in drones {
                guard let drone = result.state.drone(id) else {
                    XCTFail("\(place): drone \(id) is not registered")
                    continue
                }
                XCTAssertEqual(drone.state.label, label, "\(place): drone \(id)")
            }
        }
        if let enabled = expected["land_all_enabled"] as? Bool {
            XCTAssertEqual(landAllEnabled(result.state), enabled, "\(place): land_all_enabled")
        }
        if let capAck = expected["cap_ack"] as? Bool {
            XCTAssertEqual(result.state.capAck, capAck, "\(place): cap_ack")
        }
    }
}

/// Reducer properties beyond the case file.
final class MissionReducerTests: XCTestCase {
    private func plan(_ name: String) throws -> PlanInput {
        try ScenarioJson.planInput(MissionScenariosTests.plans[name] as! [String: Any])
    }

    private func registered(_ plan: PlanInput) -> MissionState {
        var state = initialState()
        for d in plan.drones { state = step(state, .linkUp(id: d.id, kind: d.kind), nowMs: 0).state }
        return step(state, .plan(plan), nowMs: 0).state
    }

    /// Spec 4.7 `M-QUIET`: telemetry, ticks and alerts alone never command a drone on the ground before Fly.
    func testNeverCommandsWithoutATrigger() throws {
        let plan = try plan("mav2")
        var state = registered(plan)
        var noisy = TelemetryUpdate()
        noisy.batteryPct = .set(1)
        noisy.batteryAtMs = .set(0)
        noisy.altCm = .set(99999)
        noisy.xCm = .set(99999)
        noisy.yCm = .set(-99999)
        noisy.commanded = .set(false)
        noisy.airborne = .set(true)
        noisy.armed = .set(true)
        noisy.missionItem = .set(3)
        for (index, d) in plan.drones.enumerated() {
            let t = Int64(index + 1) * 10_000
            let events: [Event] = [
                .telemetry(id: d.id, update: noisy), .tick, .matchAlert(id: d.id, scorePm: 990, latE7: 1, lonE7: 2),
                .notThem(id: d.id), .found(id: d.id, latE7: 1, lonE7: 2), .endAll, .fly(targetSet: true),
            ]
            for event in events {
                let result = step(state, event, nowMs: t)
                state = result.state
                let sent = result.commands.filter { $0.droneId != nil }
                XCTAssertTrue(sent.isEmpty, "\(event)")
            }
        }
    }

    /// Upload carries the planner's route unchanged.
    func testUploadCarriesTheRouteUnchanged() throws {
        let base = try plan("mav1")
        let route = PlanRoute(["a", "b"])
        let drones = base.drones.map { d in
            PlanInputDrone(
                id: d.id, kind: d.kind, slotCm: d.slotCm, ceilingCm: d.ceilingCm, homeXCm: d.homeXCm,
                homeYCm: d.homeYCm, geofenceCm: d.geofenceCm, fenceMarginCm: d.fenceMarginCm, floorPct: d.floorPct,
                criticalPct: d.criticalPct, batteryStaleMs: d.batteryStaleMs, laneItems: d.laneItems,
                rtlItem: d.rtlItem, route: route)
        }
        var state = registered(PlanInput(mission: base.mission, takeoffStaggerMs: base.takeoffStaggerMs, capAck: false, drones: drones))
        state = step(state, .check, nowMs: 1).state
        state = step(state, .preflightResult(id: "d1", problems: []), nowMs: 2).state
        let fly = step(state, .fly(targetSet: true), nowMs: 3)
        guard case .upload(_, let sent)? = fly.commands.first else { return XCTFail("no upload") }
        XCTAssertEqual(sent, route)
    }

    /// The planner's `DronePlan` is a route (S1 and S2 left the protocol for S3).
    func testDronePlanIsADroneRoute() {
        let route: any DroneRoute.Type = DronePlan.self
        XCTAssertNotNil(route)
    }

    /// Land all is enabled whenever the phone has a control link to any drone, whatever the search or mission state.
    func testLandAllNeedsOnlyAControlLink() {
        XCTAssertFalse(landAllEnabled(initialState()))
        let state = step(initialState(), .linkUp(id: "t1", kind: .tello), nowMs: 0).state
        XCTAssertTrue(landAllEnabled(state))
        let down = step(state, .linkDown(id: "t1"), nowMs: 1).state
        XCTAssertTrue(landAllEnabled(down))
    }
}
