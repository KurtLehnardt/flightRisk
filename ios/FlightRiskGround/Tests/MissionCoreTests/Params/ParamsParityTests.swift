import Foundation
import XCTest
@testable import MissionCore

final class ParamsParityTests: XCTestCase {
    private func doc() throws -> [String: Any] {
        let data = try MissionFixturesMissionCore.data("params.json")
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func value(_ any: Any) -> ParamValue {
        if any is NSNull { return .absent }
        if let s = any as? String { return .text(s) }
        if let list = any as? [Any] { return .nums(list.map { ($0 as! NSNumber).doubleValue }) }
        let n = any as! NSNumber
        if CFGetTypeID(n) == CFBooleanGetTypeID() { return .flag(n.boolValue) }
        return .num(n.doubleValue)
    }

    func testRowListMatchesFixture() throws {
        let rows = try XCTUnwrap(try doc()["rows"] as? [[String: Any]])
        XCTAssertEqual(rows.map { $0["id"] as! String }, PhoneParams.rows.map(\.id))
    }

    func testEveryRowMatchesFixture() throws {
        let d = try doc()
        let profiles = try XCTUnwrap(d["profiles"] as? [String])
        for row in try XCTUnwrap(d["rows"] as? [[String: Any]]) {
            let id = row["id"] as! String
            let gen = try XCTUnwrap(PhoneParams.rowsById[id], id)
            XCTAssertEqual(row["unit"] as? String, gen.unit, id)
            XCTAssertEqual(row["kind"] as? String, gen.kind, id)
            XCTAssertEqual(row["safer"] as? String, gen.safer, id)
            XCTAssertEqual(row["confirm"] as? String, gen.confirm, id)
            XCTAssertEqual(row["choices"] as? [String], gen.choices, id)
            let defaults = row["defaults"] as! [String: Any]
            let edit = row["edit"] as! [String: String]
            let bounds = row["bounds"] as! [String: Any]
            for p in profiles {
                XCTAssertEqual(value(defaults[p]!), gen.defaults[p], "\(id) \(p) default")
                XCTAssertEqual(edit[p], gen.edit[p], "\(id) \(p) edit")
                let generated = try XCTUnwrap(gen.bounds[p], "\(id) \(p) bounds present")
                if bounds[p] is NSNull {
                    XCTAssertNil(generated, "\(id) \(p) bounds")
                } else {
                    let b = bounds[p] as! [NSNumber]
                    XCTAssertEqual(generated, ParamBound(lo: b[0].doubleValue, hi: b[1].doubleValue), "\(id) \(p) bounds")
                }
            }
        }
    }

    func testPhoneOnlyMatchesFixture() throws {
        let items = try XCTUnwrap(try doc()["phone_only"] as? [[String: Any]])
        XCTAssertEqual(items.map { $0["id"] as! String }, PhoneParams.phoneOnly.map(\.id))
        for (item, gen) in zip(items, PhoneParams.phoneOnly) {
            XCTAssertEqual((item["value"] as! NSNumber).doubleValue, gen.value, gen.id)
            XCTAssertEqual(item["source"] as? String, gen.source, gen.id)
        }
        XCTAssertEqual(PhoneParams.gcsSystemId, 255)
        XCTAssertEqual(PhoneParams.maxTelloDrones, 1)
        XCTAssertEqual(PhoneParams.maxMavlinkDrones, 4)
    }
}
