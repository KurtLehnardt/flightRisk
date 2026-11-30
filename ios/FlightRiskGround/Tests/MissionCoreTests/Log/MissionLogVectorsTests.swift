import Foundation
import XCTest
@testable import MissionCore

/// Runs `log_vectors.json` (spec.md section 7) on the writer, the retention rule and the file store.
final class MissionLogVectorsTests: XCTestCase {
    private let doc: [String: Any] = {
        let data = try! MissionFixturesMissionCore.data("log_vectors.json")
        return try! JSONSerialization.jsonObject(with: data) as! [String: Any]
    }()

    private func value(_ any: Any) -> MissionLogValue {
        switch any {
        case is NSNull: return .null
        case let number as NSNumber:
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return .bool(number.boolValue) }
            if CFNumberIsFloatType(number) { return .double(number.doubleValue) }
            return .int(number.intValue)
        case let text as String: return .string(text)
        case let list as [Any]: return .list(list.map(value))
        default: fatalError("unexpected value \(any)")
        }
    }

    func testLimitsMatchTheFixture() {
        let limits = doc["limits"] as! [String: Int]
        XCTAssertEqual(limits["max_string"], MissionLogKinds.maxString)
        XCTAssertEqual(limits["max_list"], MissionLogKinds.maxList)
    }

    func testKindsMatchTheFixture() {
        let expected = doc["kinds"] as! [String: [String: String]]
        let actual = MissionLogKinds.fields.mapValues { $0.mapValues(\.rawValue) }
        XCTAssertEqual(expected, actual)
    }

    func testEveryLineCaseMatches() {
        let cases = doc["lines"] as! [[String: Any]]
        XCTAssertFalse(cases.isEmpty)
        for kase in cases {
            let id = kase["id"] as! String
            var writer = MissionLogWriter(mission: kase["mission"] as! String)
            let entries = kase["entries"] as! [[String: Any]]
            let lines = kase["lines"] as! [Any]
            XCTAssertEqual(entries.count, lines.count, id)
            for (index, (entry, line)) in zip(entries, lines).enumerated() {
                let data = (entry["data"] as! [String: Any]).mapValues(value)
                let drone = entry["drone"] as? String
                let actual = writer.line(
                    t: (entry["t"] as! NSNumber).int64Value, kind: entry["kind"] as! String, drone: drone, data: data)
                XCTAssertEqual(actual, line as? String, "\(id) entry \(index)")
                if let actual { XCTAssertNoThrow(try JSONSerialization.jsonObject(with: Data(actual.utf8))) }
            }
        }
    }

    func testEveryRetentionCaseMatches() {
        let cases = doc["retention"] as! [[String: Any]]
        XCTAssertFalse(cases.isEmpty)
        for kase in cases {
            let files = (kase["files"] as! [[String: Any]]).map {
                MissionLogFileInfo(name: $0["name"] as! String, firstT: ($0["first_t"] as! NSNumber).int64Value)
            }
            XCTAssertEqual(
                MissionLogRetention.filesToDelete(files, keep: kase["keep"] as! Int), kase["delete"] as! [String],
                kase["id"] as! String)
        }
    }

    func testCutCountsCodePointsNotUtf16Units() {
        let text = String(repeating: "\u{1F681}", count: 70)
        let cut = MissionLogText.cut(text)
        XCTAssertEqual(cut.unicodeScalars.count, 64)
        XCTAssertEqual(cut.utf16.count, 128)
    }
}

/// The file store: one JSON Lines file per mission, retention on creation, erase.
final class MissionLogStoreTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("mission-log-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func uuid(_ n: Int) -> String { String(format: "00000000-0000-4000-8000-%012d", n) }

    private func link(_ up: Bool) -> MissionLogEntry {
        MissionLogEntry(kind: "link", drone: "d1", data: ["up": .bool(up)])
    }

    func testWritesLinesToTheMissionFile() throws {
        let store = MissionLogStore(root: root)
        let log = try store.log(mission: uuid(1))
        try log.append(MissionLogEntry(kind: "plan", drone: nil, data: ["drones": .int(1), "cap_ack": .bool(false)]), t: 1_795_000_000_000)
        try log.append(link(true), t: 1_795_000_000_001)
        let text = try String(contentsOf: store.fileURL(mission: uuid(1)), encoding: .utf8)
        XCTAssertEqual(
            text,
            "{\"v\":1,\"t\":1795000000000,\"mission\":\"\(uuid(1))\",\"seq\":0,\"kind\":\"plan\",\"drone\":null,"
                + "\"data\":{\"cap_ack\":false,\"drones\":1}}\n"
                + "{\"v\":1,\"t\":1795000000001,\"mission\":\"\(uuid(1))\",\"seq\":1,\"kind\":\"link\",\"drone\":\"d1\","
                + "\"data\":{\"up\":true}}\n")
    }

    func testAnUnknownKindWritesNothingAndCreatesNoFile() throws {
        let store = MissionLogStore(root: root)
        let log = try store.log(mission: uuid(2))
        XCTAssertNil(try log.append(MissionLogEntry(kind: "photo", drone: "d1", data: ["data": .string("AAAA")]), t: 1))
        XCTAssertFalse(FileManager.default.fileExists(atPath: log.url.path))
    }

    func testReopeningContinuesTheSequence() throws {
        let store = MissionLogStore(root: root)
        try store.log(mission: uuid(3)).append(link(true), t: 5)
        try store.log(mission: uuid(3)).append(link(false), t: 5)
        let lines = try String(contentsOf: store.fileURL(mission: uuid(3)), encoding: .utf8)
            .split(separator: "\n")
        XCTAssertEqual(lines.count, 2)
        XCTAssertTrue(lines[1].contains("\"seq\":1,"))
    }

    func testATwentyFirstMissionDeletesTheOldest() throws {
        let store = MissionLogStore(root: root)
        for n in 0..<21 { try store.log(mission: uuid(n)).append(link(true), t: 1_000 + Int64(n)) }
        let names = store.files().map(\.info.name)
        XCTAssertEqual(names.count, 20)
        XCTAssertFalse(names.contains("\(uuid(0)).jsonl"))
        XCTAssertEqual(names.first, "\(uuid(20)).jsonl")
        try store.log(mission: uuid(20)).append(link(false), t: 2_000)
        XCTAssertEqual(store.files().count, 20)
    }

    func testADamagedFileIsTheOldest() throws {
        let store = MissionLogStore(root: root, keep: 2)
        try FileManager.default.createDirectory(at: store.directory, withIntermediateDirectories: true)
        try "not a log line\n".write(to: store.fileURL(mission: uuid(9)), atomically: true, encoding: .utf8)
        try store.log(mission: uuid(1)).append(link(true), t: 10)
        try store.log(mission: uuid(2)).append(link(true), t: 10)
        XCTAssertEqual(store.files().map(\.info.name), ["\(uuid(2)).jsonl", "\(uuid(1)).jsonl"])
    }

    func testAMissionIdThatIsNotAUuidIsRefused() {
        let store = MissionLogStore(root: root)
        for bad in ["../escape", "", "6f1c2a4e-0000-4000-8000-00000000000/", String(repeating: "x", count: 36)] {
            XCTAssertThrowsError(try store.log(mission: bad), bad)
        }
    }

    func testEraseAllDeletesEveryLog() throws {
        let store = MissionLogStore(root: root)
        try store.log(mission: uuid(1)).append(link(true), t: 1)
        try store.log(mission: uuid(2)).append(link(true), t: 1)
        try store.eraseAll()
        XCTAssertTrue(store.files().isEmpty)
    }
}
