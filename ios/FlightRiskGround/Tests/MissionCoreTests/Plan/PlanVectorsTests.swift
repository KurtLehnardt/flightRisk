import Foundation
import XCTest
@testable import MissionCore

/// Every case of `plan_vectors.json` and the `frame` cases of `plan_geometry_vectors.json`, from the Python reference.
final class PlanVectorsTests: XCTestCase {
    private typealias JSON = [String: Any]

    private func load(_ url: URL) throws -> JSON {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? JSON)
    }

    private func vectors() throws -> JSON { try load(MissionFixturesMissionCore.directory.appendingPathComponent("plan_vectors.json")) }

    private func d(_ any: Any?) -> Double? {
        guard let n = any as? NSNumber else { return nil }
        return n.doubleValue
    }

    private func nums(_ any: Any?) -> [Double] { (any as? [Any] ?? []).map { ($0 as! NSNumber).doubleValue } }

    private func near(_ label: String, _ expected: Any?, _ actual: Double?, _ tol: Double, file: StaticString = #filePath, line: UInt = #line) {
        if expected == nil || expected is NSNull {
            XCTAssertNil(actual, label, file: file, line: line)
        } else if let e = d(expected), let a = actual {
            XCTAssertLessThanOrEqual(abs(e - a), tol, "\(label): expected \(e), got \(a)", file: file, line: line)
        } else {
            XCTFail("\(label): expected \(String(describing: expected)), got \(String(describing: actual))", file: file, line: line)
        }
    }

    private func tolerances() throws -> (cm: Double, latlon: Double, frame: Double) {
        let t = try XCTUnwrap(try vectors()["tolerances"] as? JSON)
        return (d(t["cm"])!, d(t["latlon_deg"])!, d(t["frame_cm"])!)
    }

    private func optionsOf(_ input: JSON) -> (CameraValues?, FieldOptions) {
        let camera = (input["camera"] as? JSON).map {
            CameraValues(hfovDeg: d($0["hfov_deg"]), widthPx: d($0["width_px"]).map { Int($0) }, heightPx: d($0["height_px"]).map { Int($0) })
        }
        let isField = input["environment"] as? String == "field"
        // The reference defaults a field area to 60 x 60 m; the phone planner requires one, so the vectors supply it.
        let area = input["area_m"].map { nums($0) }.map { AreaM(widthM: $0[0], depthM: $0[1]) }
            ?? (isField ? AreaM(widthM: 60, depthM: 60) : nil)
        // The reference's own default slots are 15 and 20 m; the phone follows the registry instead, so a vector that
        // leaves the slots out gets the reference's pair here.
        let slots = input["alt_slots_m"].map { nums($0) } ?? (isField ? [15.0, 20.0] : nil)
        return (camera, FieldOptions(
            areaM: area, altSlotsM: slots, overlap: d(input["overlap"]), zoneGapM: d(input["zone_gap_m"]),
            geofenceM: d(input["geofence_m"])
        ))
    }

    private func refusalId(_ body: () throws -> Void) -> String? {
        do { try body() } catch let r as PlanRefusal { return r.id } catch { return "other: \(error)" }
        return nil
    }

    func testRefusalIdsAreKnown() throws {
        let v = try vectors()
        let ids = Set(v["refusal_ids"] as! [String])
        for c in (v["scale_cases"] as! [JSON]) + (v["frame_cases"] as! [JSON]) {
            guard let r = (c["expect"] as! JSON)["refusal"] as? JSON else { continue }
            XCTAssertTrue(ids.contains(r["id"] as! String), c["id"] as! String)
        }
    }

    func testScaleCases() throws {
        let tol = try tolerances()
        let cases = try XCTUnwrap(try vectors()["scale_cases"] as? [JSON])
        XCTAssertGreaterThanOrEqual(cases.count, 50)
        for c in cases {
            let id = c["id"] as! String
            let input = c["input"] as! JSON
            let expect = c["expect"] as! JSON
            let n = Int(d(input["n_drones"])!)
            let (camera, options) = optionsOf(input)
            let environment = input["environment"] as! String
            let ids = n >= 1 ? (1...n).map { "d\($0)" } : []
            if let refusal = expect["refusal"] as? JSON {
                let got = refusalId {
                    let scale = try scaleFor(environment, nDrones: n, camera: camera, options: options)
                    _ = try ZonePlanner.plan(scale, droneIds: ids)
                }
                XCTAssertEqual(refusal["id"] as? String, got, id)
                continue
            }
            let scale: FleetScale
            do { scale = try scaleFor(environment, nDrones: n, camera: camera, options: options) } catch {
                XCTFail("\(id): \(error)")
                continue
            }
            checkScale(id, expect["scale"] as! JSON, scale, tol.cm)
            let edges = scale.edgeSettings(n)
            let wantEdges = expect["edge_settings"] as! [JSON]
            XCTAssertEqual(wantEdges.count, edges.count, id)
            for (i, e) in wantEdges.enumerated() {
                near("\(id) edge \(i) slot", e["alt_slot_m"], edges[i].altSlotM, tol.cm)
                near("\(id) edge \(i) fence", e["geofence_m"], edges[i].geofenceM, tol.cm)
                near("\(id) edge \(i) zone x", e["zone_x_m"], edges[i].zoneXM, tol.cm)
            }
            let coordinator = expect["coordinator"] as! JSON
            if let cr = coordinator["refusal"] as? JSON {
                let got = refusalId { _ = try ZonePlanner.plan(scale, droneIds: ids) }
                XCTAssertEqual(cr["id"] as? String, got, id)
            } else {
                do { checkCoordinator(id, coordinator, try ZonePlanner.plan(scale, droneIds: ids)) } catch { XCTFail("\(id): \(error)") }
            }
        }
    }

    private func checkScale(_ id: String, _ want: JSON, _ got: FleetScale, _ tol: Double) {
        XCTAssertEqual(want["profile"] as? String, got.environment, id)
        let area = nums(want["area_cm"])
        XCTAssertEqual(Int(area[0]), got.widthCm, "\(id) width")
        XCTAssertEqual(Int(area[1]), got.depthCm, "\(id) depth")
        XCTAssertEqual(Int(d(want["strip_cm"])!), got.stripCm, "\(id) strip")
        XCTAssertEqual(nums(want["alt_slots_cm"]).map { Int($0) }, got.altSlotsCm, "\(id) slots")
        near("\(id) geofence", want["geofence_cm"], got.geofenceCm, tol)
        XCTAssertEqual(Int(d(want["zone_gap_cm"])!), got.zoneGapCm, "\(id) gap")
        if want["takeoff_x_cm"] == nil || want["takeoff_x_cm"] is NSNull {
            XCTAssertNil(got.takeoffXCm, "\(id) takeoff")
        } else {
            let w = nums(want["takeoff_x_cm"])
            guard let g = got.takeoffXCm else { return XCTFail("\(id): no takeoff x") }
            XCTAssertEqual(w.count, g.count, id)
            for i in w.indices where i < g.count { near("\(id) takeoff \(i)", w[i], g[i], tol) }
        }
        near("\(id) swath", want["swath_cm"], got.swathCm, tol)
        near("\(id) coverage", want["coverage_fraction"], got.coverageFraction, tol)
        XCTAssertEqual(want["coverage_note"] as? String, got.coverageNote, "\(id) note")
    }

    private func checkCoordinator(_ id: String, _ want: JSON, _ got: ZonePlan) {
        let plan = want["plan"] as! JSON
        XCTAssertEqual(Int(d(plan["gap_cm"])!), got.gapCm, "\(id) gap")
        XCTAssertEqual(Int(d(plan["strip_cm"])!), got.stripCm, "\(id) strip")
        let zones = plan["zones"] as! [JSON]
        XCTAssertEqual(zones.count, got.zones.count, id)
        for (i, z) in zones.enumerated() where i < got.zones.count {
            let g = got.zones[i]
            XCTAssertEqual(z["drone_id"] as? String, g.droneId, id)
            XCTAssertEqual(Int(d(z["x_cm"])!), g.xCm, "\(id) zone \(i) x")
            XCTAssertEqual(Int(d(z["y_cm"])!), g.yCm, "\(id) zone \(i) y")
            XCTAssertEqual(Int(d(z["w_cm"])!), g.wCm, "\(id) zone \(i) w")
            XCTAssertEqual(Int(d(z["h_cm"])!), g.hCm, "\(id) zone \(i) h")
            XCTAssertEqual(Int(d(z["alt_cm"])!), g.altCm, "\(id) zone \(i) alt")
            let lanes = (z["lanes"] as! [JSON]).map { "\($0["direction"] as! String):\(Int(d($0["distance_cm"])!))" }
            XCTAssertEqual(lanes, g.lanes.map { "\($0.direction.wire):\($0.distanceCm)" }, "\(id) zone \(i) lanes")
            let msgs = (want["assign_messages"] as! JSON)[g.droneId] as! [JSON]
            XCTAssertEqual(g.altCm, Int(d(msgs[0]["alt_cm"])!), id)
        }
    }

    private func anchorOf(_ a: JSON) throws -> PlanAnchor {
        let heading: Double
        if let h = a["heading_deg"] {
            heading = h is NSNull ? Double.nan : d(h)!
        } else {
            heading = 0
        }
        return try PlanAnchor(lat: d(a["lat"])!, lon: d(a["lon"])!, headingDeg: heading)
    }

    func testFrameCases() throws {
        let tol = try tolerances()
        let cases = try XCTUnwrap(try vectors()["frame_cases"] as? [JSON])
        XCTAssertGreaterThanOrEqual(cases.count, 100)
        for c in cases {
            let id = c["id"] as! String
            let input = c["input"] as! JSON
            let expect = c["expect"] as! JSON
            let refusal = expect["refusal"] as? JSON
            if let lat = d(input["lat"]) {
                do {
                    let p = latLonToFrame(try anchorOf(input["anchor"] as! JSON), lat: lat, lon: d(input["lon"])!)
                    near("\(id) x", expect["x_cm"], p.x, tol.frame)
                    near("\(id) y", expect["y_cm"], p.y, tol.frame)
                } catch { XCTFail("\(id): \(error)") }
                continue
            }
            let x = d(input["x_cm"])!
            let y = d(input["y_cm"])!
            if let refusal {
                let got = refusalId { _ = frameToLatLon(try anchorOf(input["anchor"] as! JSON), xCm: x, yCm: y) }
                XCTAssertEqual(refusal["id"] as? String, got, id)
                continue
            }
            do {
                let anchor = try anchorOf(input["anchor"] as! JSON)
                let ll = frameToLatLon(anchor, xCm: x, yCm: y)
                near("\(id) lat", expect["lat"], ll.lat, tol.latlon)
                near("\(id) lon", expect["lon"], ll.lon, tol.latlon)
                let back = latLonToFrame(anchor, lat: ll.lat, lon: ll.lon)
                near("\(id) back x", expect["back_x_cm"], back.x, tol.frame)
                near("\(id) back y", expect["back_y_cm"], back.y, tol.frame)
            } catch { XCTFail("\(id): \(error)") }
        }
    }

    func testGeometryFileFrameCases() throws {
        let tol = try tolerances()
        let file = MissionFixturesMissionCore.directory.deletingLastPathComponent().appendingPathComponent("plan_geometry_vectors.json")
        let cases = try XCTUnwrap(try load(file)["frame"] as? [JSON])
        XCTAssertGreaterThanOrEqual(cases.count, 20)
        for o in cases {
            let anchor = try anchorOf(o["anchor"] as! JSON)
            let ll = frameToLatLon(anchor, xCm: d(o["x_cm"])!, yCm: d(o["y_cm"])!)
            near("\(o) lat", o["lat"], ll.lat, tol.latlon)
            near("\(o) lon", o["lon"], ll.lon, tol.latlon)
        }
    }

    func testPlannedDronesCarryLaneAndReturnIndices() throws {
        let anchor = try PlanAnchor(lat: 40.6894, lon: -111.731, headingDeg: 90.0)
        let plan = try MissionPlanner.plan(MissionPlanRequest(
            profile: PhoneParams.profileGeneric, droneIds: ["d1", "d2"], altitudeLimitCm: 12_000,
            anchor: anchor, areaM: AreaM(widthM: 80, depthM: 50)
        ))
        XCTAssertEqual(plan.drones.count, 2)
        for d in plan.drones {
            XCTAssertFalse(d.laneItems.isEmpty)
            XCTAssertEqual(d.rtlItem, d.items.count - 1)
            XCTAssertEqual(d.items.last?.command, .navReturnToLaunch)
            XCTAssertEqual(d.items.first?.command, .navTakeoff)
            XCTAssertTrue(d.laneItems.allSatisfy { d.items[$0].command == .navWaypoint })
        }
        XCTAssertLessThan(plan.drones[0].slotCm, plan.drones[1].slotCm)
    }

    func testRoomPlanHasMovesAndNoReturnItem() throws {
        let plan = try MissionPlanner.plan(MissionPlanRequest(profile: PhoneParams.profileTello, droneIds: ["d1"], altitudeLimitCm: 1000))
        let d = try XCTUnwrap(plan.drones.first)
        XCTAssertTrue(d.items.isEmpty)
        XCTAssertNil(d.rtlItem)
        XCTAssertFalse(d.laneItems.isEmpty)
        XCTAssertGreaterThan(d.moves.count, d.laneItems.count)
    }

    func testPlannerRefusals() throws {
        let anchor = try PlanAnchor(lat: 40.0, lon: -111.0)
        func id(_ r: MissionPlanRequest) -> String? { refusalId { _ = try MissionPlanner.plan(r) } }
        let field = PhoneParams.profileGeneric
        XCTAssertEqual(id(MissionPlanRequest(profile: "nope", droneIds: ["d1"], altitudeLimitCm: 12_000)), "profile_unknown")
        XCTAssertEqual(id(MissionPlanRequest(profile: field, droneIds: ["d1"], altitudeLimitCm: 12_000, anchor: anchor)), "area_missing")
        XCTAssertEqual(id(MissionPlanRequest(profile: field, droneIds: ["d1"], altitudeLimitCm: 12_000, areaM: AreaM(widthM: 60, depthM: 60))), "anchor_missing")
        XCTAssertEqual(id(MissionPlanRequest(profile: PhoneParams.profileTello, droneIds: ["a", "b"], altitudeLimitCm: 1000)), "too_many_drones")
        XCTAssertEqual(id(MissionPlanRequest(profile: field, droneIds: ["d1"], altitudeLimitCm: 500, anchor: anchor, areaM: AreaM(widthM: 60, depthM: 60))), "ceiling_above_altitude_limit")
    }

    func testAnchorRejectsBadValues() {
        XCTAssertEqual(refusalId { _ = try PlanAnchor(lat: 86, lon: 0) }, "anchor_invalid")
        XCTAssertEqual(refusalId { _ = try PlanAnchor(lat: 0, lon: 181) }, "anchor_invalid")
        XCTAssertEqual(refusalId { _ = try PlanAnchor(lat: 0, lon: 0, headingDeg: .nan) }, "anchor_invalid")
        XCTAssertEqual(try PlanAnchor(lat: 0, lon: 0, headingDeg: -90).headingDeg, 270)
    }
}
