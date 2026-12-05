import XCTest
@testable import MissionCore

/// Every case of altitude_vectors.json: the limit and the acknowledgement problem equal Python's.
final class AltitudeVectorsTests: XCTestCase {
    private let doc = try! CheckFixtures.load("altitude_vectors.json")

    func testEveryLimitCaseMatchesPython() throws {
        let cases = try XCTUnwrap(doc["limit_cases"] as? [CheckFixtures.JSON])
        XCTAssertGreaterThanOrEqual(cases.count, 20)
        var failures: [String] = []
        for c in cases {
            let input = c["input"] as! CheckFixtures.JSON
            let values = (input["values"] as! CheckFixtures.JSON).mapValues { CheckFixtures.value($0) }
            let expect = c["expect"] as! CheckFixtures.JSON
            let actual: String
            do { actual = String(try AltitudeLimit.limitCm(values)) } catch let e as AltitudeLimitError {
                actual = "error: \(e.message)"
            }
            let expected = expect["error"].map { "error: \($0)" } ?? String(CheckFixtures.int(expect["limit_cm"])!)
            if actual != expected { failures.append("\(c["id"]!): expected \(expected), actual \(actual)") }
        }
        XCTAssertEqual(failures, [])
    }

    func testEveryAcknowledgementCaseMatchesPython() throws {
        let cases = try XCTUnwrap(doc["ack_cases"] as? [CheckFixtures.JSON])
        XCTAssertGreaterThanOrEqual(cases.count, 30)
        var failures: [String] = []
        for c in cases {
            let input = c["input"] as! CheckFixtures.JSON
            let now = CheckFixtures.date(input["now"] as! String)
            let record = CheckFixtures.value(input["record"])
            let actual = AltitudeLimit.acknowledgementProblem(record, now: now)
            let expected = (c["expect"] as! CheckFixtures.JSON)["problem"] as? String
            if actual != expected { failures.append("\(c["id"]!): expected \(String(describing: expected)), actual \(String(describing: actual))") }
        }
        XCTAssertEqual(failures, [])
    }

    func testThePhoneRecordIsAccepted() {
        let now = CheckFixtures.date(doc["now"] as! String)
        let record = AltitudeLimit.capOffRecord(textVersion: "v1", at: now.addingTimeInterval(-60 + 0.25))
        XCTAssertNil(AltitudeLimit.acknowledgementProblem(record, now: now))
        guard case .object(let fields) = record, case .object(let ack)? = fields["ack"] else { return XCTFail() }
        XCTAssertEqual(ack["by"], .string("phone"))
        XCTAssertEqual(ack["at"], .string("2026-11-04T11:59:00Z"))
    }

    func testTypedLimitMatchesTheResolvedValuesForm() throws {
        XCTAssertEqual(try AltitudeLimit.limitCm(capOn: true, capCm: 12000, airframeMaxCm: 600), 600)
        XCTAssertEqual(try AltitudeLimit.limitCm(capOn: true, capCm: 12000, airframeMaxCm: nil), 12000)
        XCTAssertEqual(try AltitudeLimit.limitCm(capOn: false, capCm: 12000, airframeMaxCm: 15000), 15000)
        XCTAssertThrowsError(try AltitudeLimit.limitCm(capOn: false, capCm: 12000, airframeMaxCm: nil))
        XCTAssertEqual(AltitudeLimit.fenceBoundM(capOn: true, limitCm: 600), 120.0)
        XCTAssertEqual(AltitudeLimit.fenceBoundM(capOn: false, limitCm: 15000), 150.0)
    }

    func testImpossibleTimesAreRejected() {
        let now = CheckFixtures.date("2026-11-04T12:00:00Z")
        for at in ["2026-02-30T10:00:00Z", "2026-11-04T24:00:00Z", "2026-11-04T10:00:60Z", "2026-13-04T10:00:00Z"] {
            let record: CheckValue = .object([
                "value": .bool(false),
                "ack": .object(["id": .string("outside_faa_jurisdiction"), "text_version": .string("v1"),
                                "at": .string(at), "by": .string("phone")]),
            ])
            XCTAssertNotNil(AltitudeLimit.acknowledgementProblem(record, now: now), at)
        }
    }
}
