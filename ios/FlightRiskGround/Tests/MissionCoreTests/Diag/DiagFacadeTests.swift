import Foundation
import XCTest
@testable import MissionCore

private final class FakeClock: DiagClock, @unchecked Sendable {
    private let lock = NSLock()
    private var _now: Int64 = 1_764_000_000_000
    private var _mono: UInt64 = 0

    func nowMs() -> Int64 { lock.lock(); defer { lock.unlock() }; return _now }
    func monoNanos() -> UInt64 { lock.lock(); defer { lock.unlock() }; return _mono }
    func advance(ms: Int64 = 0, monoMs: UInt64 = 0) {
        lock.lock()
        _now += ms
        _mono += monoMs * 1_000_000
        lock.unlock()
    }
}

private struct ConnectError: Error {}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var n: UInt64 = 0
    func next() -> UInt64 { lock.lock(); defer { lock.unlock() }; n += 1; return n }
}

final class DiagFacadeTests: XCTestCase {
    private var sink = InMemoryDiagPipeline()
    private let clock = FakeClock()

    /// tests/fixtures/diag, found relative to this file (Tests/MissionCoreTests/Diag/).
    private static let diagFixtures: URL = {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<6 { url.deleteLastPathComponent() }
        return url.appendingPathComponent("tests/fixtures/diag", isDirectory: true)
    }()

    private func install(_ threshold: DiagLevel) {
        sink = InMemoryDiagPipeline()
        let counter = Counter()
        Diag.install(
            pipeline: sink,
            config: DiagConfig(app: "1.4.0", plat: "ios", session: "a1b2c3d4e5f60718"),
            threshold: threshold,
            clock: clock,
            random: { counter.next() }
        )
    }

    override func setUp() {
        super.setUp()
        install(.debug)
    }

    override func tearDown() {
        Diag.uninstall()
        super.tearDown()
    }

    private func fixture(_ name: String) throws -> [String: Any] {
        let data = try Data(contentsOf: Self.diagFixtures.appendingPathComponent(name))
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    func testDisabledLevelNeverEvaluatesTheFields() {
        install(.info)
        var evaluated = false
        func fields() -> DiagFields {
            evaluated = true
            return ["drone": "d1"]
        }
        Diag.d(DiagEvent.droneTx, fields())
        XCTAssertFalse(evaluated)
        XCTAssertTrue(sink.records.isEmpty)
    }

    func testNothingIsLoggedBeforeInstall() {
        Diag.uninstall()
        Diag.e(DiagEvent.refusal)
        XCTAssertFalse(Diag.isOn(.error))
        XCTAssertNil(Diag.threshold)
    }

    func testThresholdsFilterLevels() {
        for (threshold, expected) in [(DiagLevel.debug, ["d", "i", "e"]), (.info, ["i", "e"]), (.error, ["e"])] {
            install(threshold)
            Diag.d(DiagEvent.retry)
            Diag.i(DiagEvent.missionState)
            Diag.e(DiagEvent.refusal)
            XCTAssertEqual(sink.records.map(\.lvl.code), expected)
        }
    }

    func testLevelGateMatchesTheVectors() throws {
        let gates = try XCTUnwrap(try fixture("level_cases.json")["gate_cases"] as? [[String: Any]])
        XCTAssertEqual(gates.count, 9)
        for g in gates {
            let threshold = try XCTUnwrap(DiagLevel(code: g["threshold"] as! String))
            let level = try XCTUnwrap(DiagLevel(code: g["lvl"] as! String))
            XCTAssertEqual(threshold.allows(level), g["on"] as! Bool)
        }
        XCTAssertEqual(DiagDetail.normal.threshold, .info)
    }

    func testSetThresholdChangesTheGate() {
        install(.info)
        Diag.setThreshold(.error)
        Diag.i(DiagEvent.missionState)
        XCTAssertTrue(sink.records.isEmpty)
        Diag.setThreshold(.debug)
        Diag.d(DiagEvent.retry)
        XCTAssertEqual(sink.records.count, 1)
    }

    func testEnvelopeIsStamped() {
        Diag.i(DiagEvent.missionState, ["from": "READY", "to": "FLYING"])
        clock.advance(ms: 5)
        Diag.e(DiagEvent.refusal, ["drone": "d1"])
        let recs = sink.records
        XCTAssertEqual(recs.map(\.seq), [1, 2])
        XCTAssertEqual(recs[0].ts, 1_764_000_000_000)
        XCTAssertEqual(recs[1].ts - recs[0].ts, 5)
        XCTAssertEqual(recs[0].sess, "a1b2c3d4e5f60718")
        XCTAssertEqual(recs[0].app, "1.4.0")
        XCTAssertEqual(recs[0].plat, "ios")
        XCTAssertEqual(recs[0].v, 1)
        XCTAssertNil(recs[0].cid)
        XCTAssertEqual(recs[0].f, ["from": "READY", "to": "FLYING"])
    }

    func testRecordJsonIsCompactWithSortedKeys() {
        Diag.i(DiagEvent.alert, ["score": 0.5, "lat": 47.1, "lon": .double(.nan), "blob": .bytes(Data([1, 2])), "note": "a/b\n\"q\""])
        XCTAssertEqual(
            sink.records[0].json(),
            "{\"app\":\"1.4.0\",\"cid\":null,\"ev\":\"alert\",\"f\":{\"blob\":\"[redacted:binary]\",\"lat\":47.1,"
                + "\"lon\":null,\"note\":\"a/b\\n\\\"q\\\"\",\"score\":0.5},\"lvl\":\"i\",\"plat\":\"ios\",\"seq\":1,"
                + "\"sess\":\"a1b2c3d4e5f60718\",\"ts\":1764000000000,\"v\":1}"
        )
    }

    func testActionStampsEveryRecordAndLogsStartAndEnd() async {
        let clock = self.clock
        let result = await Diag.action("mission.start") { () async -> String in
            Diag.d(DiagEvent.droneTx, ["drone": "d1"])
            clock.advance(monoMs: 42)
            return "done"
        }
        XCTAssertEqual(result, "done")
        let recs = sink.records
        XCTAssertEqual(recs.map(\.ev), ["ui.action", "drone.tx", "ui.action"])
        let cid = recs[0].cid
        XCTAssertNotNil(cid)
        XCTAssertTrue(DiagIds.isValid(cid ?? ""))
        XCTAssertTrue(recs.allSatisfy { $0.cid == cid })
        XCTAssertEqual(recs[0].f, ["name": "mission.start", "phase": "start"])
        XCTAssertEqual(recs[2].f, ["name": "mission.start", "phase": "end", "dur_ms": 42, "outcome": "ok"])
        Diag.i(DiagEvent.missionState)
        XCTAssertNil(sink.records.last?.cid)
    }

    func testCorrelationIdFollowsChildTasks() async {
        await Diag.action("search.start") {
            async let child: String? = { Diag.i(DiagEvent.missionState); return Diag.currentCid }()
            await withTaskGroup(of: Void.self) { group in
                group.addTask { Diag.i(DiagEvent.linkLost) }
            }
            let unstructured = Task { Diag.currentCid }
            let fromChild = await child
            let fromTask = await unstructured.value
            XCTAssertEqual(fromChild, Diag.currentCid)
            XCTAssertEqual(fromTask, Diag.currentCid)
        }
        let recs = sink.records
        XCTAssertEqual(recs.count, 4)
        XCTAssertEqual(Set(recs.map(\.cid)).count, 1)
        XCTAssertNotNil(recs[0].cid)
    }

    func testNestedActionsCarryTheParent() async {
        await Diag.action("outer") {
            await Diag.action("inner") { Diag.i(DiagEvent.missionState) }
        }
        let recs = sink.records
        let outer = recs[0].cid
        XCTAssertNotEqual(recs[1].cid, outer)
        XCTAssertEqual(recs[1].f["parent_cid"], outer.map { .string($0) })
        XCTAssertEqual(recs[2].cid, recs[1].cid)
        XCTAssertEqual(recs.last?.cid, outer)
    }

    func testActionReportsErrorsAndCancellationAndRethrows() async {
        do {
            try await Diag.action("connect") { () async throws -> Void in throw ConnectError() }
            XCTFail("expected the error")
        } catch {
            XCTAssertTrue(error is ConnectError)
        }
        XCTAssertEqual(sink.records.last?.f["outcome"], "error")
        XCTAssertEqual(sink.records.last?.f["error_type"], .string(String(reflecting: ConnectError.self)))
        do {
            try await Diag.action("connect") { () async throws -> Void in throw CancellationError() }
        } catch {}
        XCTAssertEqual(sink.records.last?.f["outcome"], "cancelled")
    }

    func testSyncActionWorksOutsideTasks() {
        let cid = Diag.actionSync("tap.land_all") { () -> String? in
            Diag.i(DiagEvent.missionLandAll, ["reason": "user"])
            return Diag.currentCid
        }
        XCTAssertEqual(sink.records.count, 3)
        XCTAssertTrue(sink.records.allSatisfy { $0.cid == cid })
        XCTAssertNil(Diag.currentCid)
    }

    func testActionWhileNotInstalledJustRuns() async {
        Diag.uninstall()
        let a = await Diag.action("x") { 7 }
        XCTAssertEqual(a, 7)
        XCTAssertEqual(Diag.actionSync("x") { 8 }, 8)
    }

    func testTraceLogsEnterAndExit() {
        let clock = self.clock
        let r = Diag.trace("onConnectTapped") { () -> Int in
            clock.advance(monoMs: 3)
            return 5
        }
        XCTAssertEqual(r, 5)
        XCTAssertEqual(sink.records.map(\.ev), ["fn.enter", "fn.exit"])
        XCTAssertEqual(sink.records[1].f, ["fn": "onConnectTapped", "dur_ms": 3, "outcome": "ok"])
        install(.info)
        XCTAssertEqual(Diag.trace("quiet") { 6 }, 6)
        XCTAssertTrue(sink.records.isEmpty)
    }

    func testErrorRecordsCarryTypeMessageAndAppFramesOnly() {
        Diag.e(error: ConnectError(), ["where": "link.open"])
        let rec = sink.records[0]
        XCTAssertEqual(rec.ev, "error")
        XCTAssertEqual(rec.f["type"], .string(String(reflecting: ConnectError.self)))
        XCTAssertEqual(rec.f["where"], "link.open")
        guard case let .array(stack)? = rec.f["stack"] else { return XCTFail("no stack") }
        XCTAssertLessThanOrEqual(stack.count, 30)
        XCTAssertFalse(stack.isEmpty)
    }

    func testAppFramesKeepOnlyAppModules() {
        let symbols = ["0   libswiftCore.dylib   0x1 swift_x + 1", "1   MissionCore   0x2 $s11MissionCore4DiagO + 4"]
            + (0..<40).map { "\($0 + 2)   DroneLinks   0x3 f\($0) + 1" }
        let frames = Diag.appFrames(symbols)
        XCTAssertEqual(frames.count, 30)
        XCTAssertEqual(frames[0], "MissionCore 0x2 $s11MissionCore4DiagO + 4")
        XCTAssertEqual(Diag.appFrames(["0 libA 0x1 a", "1 libB 0x2 b", "2 libC 0x3 c", "3 libD 0x4 d"]).count, 3)
    }

    func testEventConstantsMatchTheCatalogue() throws {
        let events = try XCTUnwrap(try fixture("events.json")["events"] as? [String: Any])
        XCTAssertEqual(Set(events.keys), DiagEvent.all)
    }

    func testIdsAre64BitHex() {
        XCTAssertEqual(DiagIds.newId { 42 }, "000000000000002a")
        XCTAssertEqual(DiagIds.newId { .max }, "ffffffffffffffff")
        XCTAssertTrue(DiagIds.isValid(DiagIds.newId()))
        XCTAssertFalse(DiagIds.isValid("ABC"))
    }

    func testSinkAndPosterProtocolsCompose() async throws {
        final class FakePoster: DiagPoster, @unchecked Sendable {
            var sent: [DiagPostRequest] = []
            func post(_ request: DiagPostRequest) async throws -> DiagPostResponse {
                sent.append(request)
                return DiagPostResponse(status: 429, headers: ["Retry-After": "120"])
            }
        }
        final class FakeLoki: LogSink, @unchecked Sendable {
            let name = "grafana"
            let poster: DiagPoster
            var disabledWithPurge = false
            init(poster: DiagPoster) { self.poster = poster }
            func accept(_ batch: DiagBatch) async -> SinkResult {
                let url = URL(string: "https://127.0.0.1/loki/api/v1/push")!
                guard let res = try? await poster.post(DiagPostRequest(url: url, headers: [:], body: Data(batch.jsonLines().utf8))) else {
                    return .retry(status: nil, retryAfter: nil)
                }
                switch res.status {
                case 200...299: return .accepted
                case 429, 503: return .retry(status: res.status, retryAfter: res.header("retry-after"))
                default: return .rejected(status: res.status)
                }
            }
            func flush() async {}
            func disable(purge: Bool) async { disabledWithPurge = purge }
        }
        let poster = FakePoster()
        let loki = FakeLoki(poster: poster)
        Diag.i(DiagEvent.missionState)
        let result = await loki.accept(DiagBatch(id: "b1", records: sink.records, diagnosticsId: "0123456789abcdef"))
        XCTAssertEqual(result, .retry(status: 429, retryAfter: "120"))
        XCTAssertTrue(String(decoding: poster.sent[0].body, as: UTF8.self).hasSuffix("\n"))
        await loki.enable()
        await loki.disable(purge: true)
        XCTAssertTrue(loki.disabledWithPurge)
    }
}
